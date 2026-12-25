import Foundation

public struct LineBox: Equatable, Sendable, Codable {
    public let start: UInt32
    public let length: UInt32
    public let minX, minY, maxX, maxY: UInt16

    public init(start: UInt32, length: UInt32, minX: Double, minY: Double, maxX: Double, maxY: Double) {
        func quantize(_ v: Double) -> UInt16 {
            UInt16((min(1, max(0, v)) * 65535).rounded())
        }
        self.start = start
        self.length = length
        self.minX = quantize(minX)
        self.minY = quantize(minY)
        self.maxX = quantize(maxX)
        self.maxY = quantize(maxY)
    }

    public func rect(width: Double, height: Double) -> [Double] {
        [
            Double(minX) * width, Double(minY) * height, (Double(maxX) - Double(minX)) * width,
            (Double(maxY) - Double(minY)) * height,
        ].map { $0 / 65535 }
    }
}

public enum RCL1Codec {
    public static func encode(_ lines: [LineBox]) throws -> Data {
        guard let count = UInt32(exactly: lines.count) else { throw ArchiveError.invalid }
        var blob = Data("RCL1".utf8)
        func append<T: FixedWidthInteger>(_ v: T) {
            for offset in stride(from: 0, to: T.bitWidth, by: 8) {
                blob.append(UInt8(truncatingIfNeeded: v >> offset))
            }
        }
        append(count)
        var end: UInt32 = 0
        for line in lines {
            guard line.minX <= line.maxX, line.minY <= line.maxY, line.start >= end,
                line.length <= UInt32.max - line.start
            else { throw ArchiveError.invalid }
            end = line.start + line.length
            append(line.start)
            append(line.length)
            for v in [line.minX, line.minY, line.maxX, line.maxY] { append(v) }
        }
        return blob
    }

    public static func decode(_ blob: Data) throws -> [LineBox] {
        guard blob.count >= 8, blob.prefix(4) == Data("RCL1".utf8) else { throw ArchiveError.damaged }
        // SAFETY: The header check covers the count. Exact record size is checked before any record load.
        return try unsafe blob.withUnsafeBytes { bytes in
            func read(_ i: Int) -> UInt32 {
                unsafe UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: i, as: UInt32.self))
            }
            func coord(_ i: Int) -> Double {
                unsafe Double(UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: i, as: UInt16.self))) / 65535
            }
            guard blob.count == 8 + 16 * Int(read(4)) else { throw ArchiveError.damaged }
            var lines = [LineBox]()
            var end: UInt32 = 0
            for i in stride(from: 8, to: blob.count, by: 16) {
                let line = LineBox(
                    start: read(i), length: read(i + 4), minX: coord(i + 8),
                    minY: coord(i + 10), maxX: coord(i + 12), maxY: coord(i + 14))
                guard line.start >= end, line.minX <= line.maxX, line.minY <= line.maxY,
                    line.length <= UInt32.max - line.start
                else { throw ArchiveError.damaged }
                end = line.start + line.length
                lines.append(line)
            }
            return lines
        }
    }

    public static func highlights(_ lines: [LineBox], matching bytes: Range<Int>) -> [LineBox] {
        lines.filter { (Int($0.start)..<(Int($0.start) + Int($0.length))).overlaps(bytes) }
    }
}
