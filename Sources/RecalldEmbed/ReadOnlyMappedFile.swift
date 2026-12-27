import CryptoKit
import Darwin
import Foundation

/// Immutable POSIX file identity captured via `fstat` on an already-opened descriptor.
/// Used for fast launch validation (A11) after install-time full SHA-256 verification.
public struct FileIdentityReceipt: Codable, Equatable, Sendable {
    public let device: UInt64
    public let inode: UInt64
    public let ctimeSec: Int64
    public let ctimeNsec: Int64
    public let byteCount: Int64

    public init(device: UInt64, inode: UInt64, ctimeSec: Int64, ctimeNsec: Int64, byteCount: Int64) {
        self.device = device
        self.inode = inode
        self.ctimeSec = ctimeSec
        self.ctimeNsec = ctimeNsec
        self.byteCount = byteCount
    }

    init(stat st: stat) {
        self.device = UInt64(bitPattern: Int64(st.st_dev))
        self.inode = st.st_ino
        self.ctimeSec = Int64(st.st_ctimespec.tv_sec)
        self.ctimeNsec = Int64(st.st_ctimespec.tv_nsec)
        self.byteCount = Int64(st.st_size)
    }
}

public enum EmbedError: Error, Equatable, Sendable {
    case openFailed(Int32)
    case notRegularFile
    case sizeMismatch(expected: Int, actual: Int)
    case receiptMismatch
    case digestMismatch
    case mapFailed(Int32)
    case invalidHeader
    case invalidGeometry
    case boundsViolation
    case unalignedAccess
    case invalidTokenSequence
    case tokenOverflow
    case nonFiniteOutput
    case missingPack
    case manifestMismatch
}

/// Safe read-only `mmap` wrapper opened with `O_RDONLY | O_NOFOLLOW` and verified on the
/// exact opened file descriptor before mapping (eliminating TOCTOU symlink swaps and
/// preventing `Data.alwaysMapped` silent copies).
// SAFETY: `baseAddress` points to an immutable PROT_READ|MAP_PRIVATE mapping released only in `deinit`.
@safe public final class ReadOnlyMappedFile: @unchecked Sendable {
    public let byteCount: Int
    public let receipt: FileIdentityReceipt
    private let baseAddress: UnsafeRawPointer

    public init(
        path: String,
        expectedByteCount: Int? = nil,
        expectedReceipt: FileIdentityReceipt? = nil,
        expectedSHA256: String? = nil
    ) throws(EmbedError) {
        let fd = unsafe open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw .openFailed(errno) }
        defer { _ = Darwin.close(fd) }

        var st = stat()
        guard unsafe fstat(fd, &st) == 0 else { throw .openFailed(errno) }
        guard (st.st_mode & S_IFMT) == S_IFREG else { throw .notRegularFile }
        guard st.st_size > 0, st.st_size <= Int64(Int.max) else {
            throw .sizeMismatch(expected: expectedByteCount ?? 1, actual: Int(clamping: st.st_size))
        }
        let size = Int(st.st_size)
        if let expectedByteCount, size != expectedByteCount {
            throw .sizeMismatch(expected: expectedByteCount, actual: size)
        }
        let actualReceipt = FileIdentityReceipt(stat: st)
        if let expectedReceipt, actualReceipt != expectedReceipt {
            throw .receiptMismatch
        }

        let mapped = unsafe mmap(nil, size, PROT_READ, MAP_PRIVATE, fd, 0)
        guard unsafe mapped != MAP_FAILED, let ptr = unsafe mapped else {
            throw .mapFailed(errno)
        }

        if let expectedSHA256 {
            let digest = unsafe Self.sha256Hex(base: ptr, count: size)
            guard digest.caseInsensitiveCompare(expectedSHA256) == .orderedSame else {
                _ = unsafe munmap(ptr, size)
                throw .digestMismatch
            }
        }

        self.byteCount = size
        self.receipt = actualReceipt
        unsafe self.baseAddress = UnsafeRawPointer(ptr)
    }

    deinit {
        _ = unsafe munmap(UnsafeMutableRawPointer(mutating: baseAddress), byteCount)
    }

    public func sha256Hex() -> String {
        unsafe Self.sha256Hex(base: baseAddress, count: byteCount)
    }

    private static func sha256Hex(base: UnsafeRawPointer, count: Int) -> String {
        var hasher = SHA256()
        let chunk = 1 << 20
        var offset = 0
        while offset < count {
            let len = min(chunk, count - offset)
            let buf = unsafe UnsafeRawBufferPointer(start: base.advanced(by: offset), count: len)
            unsafe hasher.update(bufferPointer: buf)
            offset += len
        }
        let hex = Array("0123456789abcdef".utf8)
        var out: [UInt8] = []
        out.reserveCapacity(64)
        for byte in hasher.finalize() {
            out.append(hex[Int(byte >> 4)])
            out.append(hex[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Reads an unaligned little-endian `UInt32` at `byteOffset` after strict bounds validation.
    public func readUInt32(at byteOffset: Int) throws(EmbedError) -> UInt32 {
        guard byteOffset >= 0, byteOffset <= byteCount - MemoryLayout<UInt32>.size else {
            throw .boundsViolation
        }
        return UInt32(littleEndian: unsafe baseAddress.loadUnaligned(fromByteOffset: byteOffset, as: UInt32.self))
    }

    /// Copies a checked byte slice into an owned `Data` buffer.
    public func copyData(at byteOffset: Int, count: Int) throws(EmbedError) -> Data {
        guard byteOffset >= 0, count >= 0, byteOffset <= byteCount - count else {
            throw .boundsViolation
        }
        return unsafe Data(bytes: baseAddress.advanced(by: byteOffset), count: count)
    }

    /// Provides a bounds- and alignment-verified typed read-only buffer over the mapped file.
    public func withTypedBuffer<T, R>(
        at byteOffset: Int,
        count: Int,
        as type: T.Type,
        _ body: (UnsafeBufferPointer<T>) throws -> R
    ) throws -> R {
        let stride = MemoryLayout<T>.stride
        let alignment = MemoryLayout<T>.alignment
        guard byteOffset >= 0, count >= 0 else { throw EmbedError.boundsViolation }
        let (byteLen, overflow) = count.multipliedReportingOverflow(by: stride)
        guard !overflow, byteOffset <= byteCount - byteLen else { throw EmbedError.boundsViolation }
        let ptr = unsafe baseAddress.advanced(by: byteOffset)
        guard Int(bitPattern: ptr) % alignment == 0 else { throw EmbedError.unalignedAccess }
        let typed = unsafe ptr.assumingMemoryBound(to: T.self)
        return try unsafe body(UnsafeBufferPointer(start: typed, count: count))
    }

    /// Direct raw-buffer view for internal Accelerate/vDSP kernels after explicit bounds checks.
    func withRawBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        try unsafe body(UnsafeRawBufferPointer(start: baseAddress, count: byteCount))
    }
}
