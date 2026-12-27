import Foundation

public struct TokenizationResult: Equatable, Sendable {
    public let ids: [Int64]
    public let truncated: Bool
    public let overflow: Bool

    public init(ids: [Int64], truncated: Bool, overflow: Bool) {
        self.ids = ids
        self.truncated = truncated
        self.overflow = overflow
    }
}

/// Exact pure-Swift byte-fallback BPE tokenizer with Metaspace (`U+2581`) matching the pinned
/// 256k Bekko vocabulary (`bekko.bpe`, magic `0x31455042`).
///
/// Uses an O(N log N) binary min-heap + doubly-linked neighbor arrays with strict single-piece
/// length and input-scalar bounds so adversarial base64 or minified blobs complete in < 1 ms
/// instead of triggering quadratic BPE stalls (A9).
public final class BekkoTokenizer: Sendable {
    public static let magic: UInt32 = 0x3145_5042
    public static let bosTokenID: Int64 = 2
    public static let eosTokenID: Int64 = 1
    public static let defaultMaxPieceScalars = 1024
    public static let defaultMaxInputScalars = 16_384

    private struct AddedToken: Decodable, Sendable {
        let id: UInt32
        let scalars: [UInt32]
        let left: Bool
    }

    private struct MergeCandidate {
        let rank: UInt32
        let leftIndex: Int32
        let rightIndex: Int32
        let leftVersion: UInt32
        let rightVersion: UInt32
        let mergedToken: UInt32
    }

    private let mapped: ReadOnlyMappedFile
    private let vocabSize: Int
    private let mergeCount: Int
    private let pageCount: Int
    private let metaspaceToken: UInt32
    private let byteBase: UInt32
    private let edgeWordOffset: Int
    private let entryWordOffset: Int
    private let totalWords: Int
    private let addedByFirst: [UInt32: [AddedToken]]

    public var receipt: FileIdentityReceipt { mapped.receipt }

    public convenience init(
        url: URL,
        expectedByteCount: Int? = nil,
        expectedReceipt: FileIdentityReceipt? = nil,
        expectedSHA256: String? = nil,
        validateAllTableEntries: Bool = true
    ) throws(EmbedError) {
        let file = try ReadOnlyMappedFile(
            path: url.path,
            expectedByteCount: expectedByteCount,
            expectedReceipt: expectedReceipt,
            expectedSHA256: expectedSHA256)
        try self.init(mapped: file, validateAllTableEntries: validateAllTableEntries)
    }

    public init(mapped: ReadOnlyMappedFile, validateAllTableEntries: Bool = true) throws(EmbedError) {
        guard mapped.byteCount >= 32 else { throw .invalidHeader }
        let h0 = try mapped.readUInt32(at: 0)
        let h1 = try mapped.readUInt32(at: 4)
        let h2 = try mapped.readUInt32(at: 8)
        let h3 = try mapped.readUInt32(at: 12)
        let h4 = try mapped.readUInt32(at: 16)
        let h5 = try mapped.readUInt32(at: 20)
        let h6 = try mapped.readUInt32(at: 24)
        let h7 = try mapped.readUInt32(at: 28)

        guard h0 == Self.magic, h1 > 0, h1 <= 1_000_000, h3 > 0, h3 <= 0x1100, h7 == 0 else {
            throw .invalidHeader
        }
        guard Int(h5) < Int(h1), Int(h6) + 256 <= Int(h1) else {
            throw .invalidHeader
        }

        let vocab = Int(h1)
        let merges = Int(h2)
        let pages = Int(h3)
        let addedBytes = Int(h4)
        let edgeOffset = 8 + 0x1100 + pages * 256
        let entryOffset = edgeOffset + vocab + 1
        let wordsTotal = entryOffset + merges * 3
        let (tableBytes, overflow) = wordsTotal.multipliedReportingOverflow(by: 4)
        guard !overflow, addedBytes >= 2, tableBytes <= mapped.byteCount,
            tableBytes + addedBytes == mapped.byteCount
        else {
            throw .invalidHeader
        }

        // Validate every page index and edge table offset upfront at install/direct-open time.
        // Fast receipt-verified launches skip the 910k-entry scan while retaining O(1) bounds guards in encode().
        if validateAllTableEntries {
            do {
                try unsafe mapped.withTypedBuffer(at: 0, count: wordsTotal, as: UInt32.self) { words in
                    for plane in 0..<0x1100 {
                        let page = Int(unsafe words[8 + plane])
                        guard page < pages else { throw EmbedError.invalidHeader }
                    }
                    let pageStart = 8 + 0x1100
                    for idx in 0..<(pages * 256) {
                        let v = Int(unsafe words[pageStart + idx])
                        guard v <= vocab else { throw EmbedError.invalidHeader }
                    }
                    var prevEdge: UInt32 = 0
                    for i in 0...vocab {
                        let cur = unsafe words[edgeOffset + i]
                        guard cur >= prevEdge, Int(cur) <= merges else { throw EmbedError.invalidHeader }
                        prevEdge = cur
                    }
                    guard Int(prevEdge) == merges else { throw EmbedError.invalidHeader }
                    for m in 0..<merges {
                        let r = unsafe words[entryOffset + m * 3]
                        let merged = unsafe words[entryOffset + m * 3 + 2]
                        guard Int(r) < vocab, Int(merged) < vocab else { throw EmbedError.invalidHeader }
                    }
                }
            } catch let err as EmbedError {
                throw err
            } catch {
                throw .invalidHeader
            }
        }

        let addedData = try mapped.copyData(at: tableBytes, count: addedBytes)
        let decodedAdded: [AddedToken]
        do {
            decodedAdded = try JSONDecoder().decode([AddedToken].self, from: addedData)
        } catch {
            throw .invalidHeader
        }
        guard decodedAdded.allSatisfy({ !$0.scalars.isEmpty && Int($0.id) < vocab }) else {
            throw .invalidHeader
        }

        self.mapped = mapped
        self.vocabSize = vocab
        self.mergeCount = merges
        self.pageCount = pages
        self.metaspaceToken = h5
        self.byteBase = h6
        self.edgeWordOffset = edgeOffset
        self.entryWordOffset = entryOffset
        self.totalWords = wordsTotal
        self.addedByFirst = Dictionary(
            grouping: decodedAdded.sorted { $0.scalars.count > $1.scalars.count },
            by: { $0.scalars[0] })
    }

    /// Encodes `text` into `[BOS, ..., EOS]` bounded to `limit` tokens.
    /// Signals `overflow = true` instead of hanging or silently distorting tokens if any unbroken
    /// run exceeds `maxPieceScalars` or input exceeds `maxInputScalars`.
    public func encode(
        _ text: String,
        limit: Int = 128,
        maxPieceScalars: Int = defaultMaxPieceScalars,
        maxInputScalars: Int = defaultMaxInputScalars
    ) throws(EmbedError) -> TokenizationResult {
        guard limit >= 2, maxPieceScalars >= 4, maxInputScalars >= 1 else {
            throw .invalidTokenSequence
        }
        var input: [Unicode.Scalar] = []
        input.reserveCapacity(min(text.unicodeScalars.count, maxInputScalars + 1))
        var overflowed = false
        for scalar in text.unicodeScalars {
            if input.count >= maxInputScalars {
                overflowed = true
                break
            }
            input.append(scalar)
        }
        if overflowed {
            return TokenizationResult(ids: [Self.bosTokenID, Self.eosTokenID], truncated: true, overflow: true)
        }

        let maxContent = limit - 2
        var ids: [Int64] = []
        ids.reserveCapacity(limit)
        ids.append(Self.bosTokenID)
        var truncated = false

        let tableWords = totalWords
        let edgeOff = edgeWordOffset
        let entryOff = entryWordOffset
        let metaTok = metaspaceToken
        let bBase = byteBase

        do {
            try unsafe mapped.withTypedBuffer(at: 0, count: tableWords, as: UInt32.self) { words in
                var piece: [UInt32] = []
                piece.reserveCapacity(64)

                @inline(__always)
                func lookupMerge(_ left: UInt32, _ right: UInt32) -> (rank: UInt32, merged: UInt32)? {
                    let leftInt = Int(left)
                    guard leftInt < vocabSize else { return nil }
                    var lo = Int(unsafe words[edgeOff + leftInt])
                    let end = Int(unsafe words[edgeOff + leftInt + 1])
                    guard lo >= 0, lo <= end, end <= mergeCount else { return nil }
                    var hi = end
                    while lo < hi {
                        let mid = (lo + hi) >> 1
                        let candidateRight = unsafe words[entryOff + 3 * mid]
                        if candidateRight < right {
                            lo = mid + 1
                        } else {
                            hi = mid
                        }
                    }
                    if lo < end, unsafe words[entryOff + 3 * lo] == right {
                        let merged = unsafe words[entryOff + 3 * lo + 2]
                        guard Int(merged) < vocabSize else { return nil }
                        return (unsafe words[entryOff + 3 * lo + 1], merged)
                    }
                    return nil
                }

                func flushPiece() {
                    let count = piece.count
                    guard count > 0 else { return }
                    defer { piece.removeAll(keepingCapacity: true) }
                    if count == 1 {
                        if ids.count - 1 < maxContent {
                            ids.append(Int64(piece[0]))
                        } else {
                            truncated = true
                        }
                        return
                    }

                    // Doubly-linked list + binary min-heap keyed on (rank, leftmost position).
                    var tok = piece
                    var prev = [Int32](repeating: -1, count: count)
                    var next = [Int32](repeating: -1, count: count)
                    var version = [UInt32](repeating: 0, count: count)
                    var alive = [Bool](repeating: true, count: count)
                    for idx in 0..<count {
                        prev[idx] = Int32(idx - 1)
                        next[idx] = idx + 1 < count ? Int32(idx + 1) : -1
                    }

                    var heap: [MergeCandidate] = []
                    heap.reserveCapacity(count * 2)

                    @inline(__always)
                    func isHigherPriority(_ a: MergeCandidate, _ b: MergeCandidate) -> Bool {
                        if a.rank != b.rank { return a.rank < b.rank }
                        return a.leftIndex < b.leftIndex
                    }

                    func heapPush(_ item: MergeCandidate) {
                        heap.append(item)
                        var child = heap.count - 1
                        while child > 0 {
                            let parent = (child - 1) >> 1
                            if isHigherPriority(heap[child], heap[parent]) {
                                heap.swapAt(child, parent)
                                child = parent
                            } else {
                                break
                            }
                        }
                    }

                    func heapPop() -> MergeCandidate? {
                        guard !heap.isEmpty else { return nil }
                        if heap.count == 1 { return heap.removeLast() }
                        let top = heap[0]
                        heap[0] = heap.removeLast()
                        var parent = 0
                        let n = heap.count
                        while true {
                            let left = (parent << 1) + 1
                            if left >= n { break }
                            let right = left + 1
                            var smallest = left
                            if right < n && isHigherPriority(heap[right], heap[left]) {
                                smallest = right
                            }
                            if isHigherPriority(heap[smallest], heap[parent]) {
                                heap.swapAt(parent, smallest)
                                parent = smallest
                            } else {
                                break
                            }
                        }
                        return top
                    }

                    for idx in 0..<(count - 1) {
                        if let m = lookupMerge(tok[idx], tok[idx + 1]) {
                            heapPush(
                                MergeCandidate(
                                    rank: m.rank, leftIndex: Int32(idx), rightIndex: Int32(idx + 1),
                                    leftVersion: 0, rightVersion: 0, mergedToken: m.merged))
                        }
                    }

                    while let best = heapPop() {
                        let li = Int(best.leftIndex)
                        let ri = Int(best.rightIndex)
                        guard alive[li], alive[ri], next[li] == best.rightIndex,
                            version[li] == best.leftVersion, version[ri] == best.rightVersion
                        else { continue }

                        tok[li] = best.mergedToken
                        version[li] &+= 1
                        alive[ri] = false
                        let afterRight = next[ri]
                        next[li] = afterRight
                        if afterRight >= 0 {
                            prev[Int(afterRight)] = best.leftIndex
                        }

                        let beforeLeft = prev[li]
                        if beforeLeft >= 0 {
                            let bi = Int(beforeLeft)
                            if let m = lookupMerge(tok[bi], tok[li]) {
                                heapPush(
                                    MergeCandidate(
                                        rank: m.rank, leftIndex: beforeLeft, rightIndex: best.leftIndex,
                                        leftVersion: version[bi], rightVersion: version[li], mergedToken: m.merged))
                            }
                        }
                        if afterRight >= 0 {
                            let ai = Int(afterRight)
                            if let m = lookupMerge(tok[li], tok[ai]) {
                                heapPush(
                                    MergeCandidate(
                                        rank: m.rank, leftIndex: best.leftIndex, rightIndex: afterRight,
                                        leftVersion: version[li], rightVersion: version[ai], mergedToken: m.merged))
                            }
                        }
                    }

                    var cursor: Int32 = 0
                    while cursor >= 0 {
                        let ci = Int(cursor)
                        if ids.count - 1 < maxContent {
                            ids.append(Int64(tok[ci]))
                        } else {
                            truncated = true
                            break
                        }
                        cursor = next[ci]
                    }
                }

                func encodePlain(_ from: Int, _ to: Int) {
                    guard from < to, !overflowed else { return }
                    var pieceScalars = 0
                    for idx in from..<to {
                        if ids.count - 1 >= maxContent {
                            truncated = true
                            break
                        }
                        let scalar = input[idx]
                        let cp = Int(scalar.value)
                        if cp == 32 || cp == 0x2581 {
                            flushPiece()
                            pieceScalars = 0
                            if ids.count - 1 >= maxContent {
                                truncated = true
                                break
                            }
                            piece.append(metaTok)
                            continue
                        }
                        if idx == from {
                            piece.append(metaTok)
                        }
                        pieceScalars += 1
                        if pieceScalars > maxPieceScalars {
                            overflowed = true
                            piece.removeAll(keepingCapacity: true)
                            return
                        }
                        let plane = cp >> 8
                        let page = plane < 0x1100 ? Int(unsafe words[8 + plane]) : pageCount
                        let id: UInt32 =
                            page < pageCount
                            ? unsafe words[8 + 0x1100 + page * 256 + (cp & 255)]
                            : 0
                        if id != 0 && Int(id) <= vocabSize {
                            piece.append(id - 1)
                        } else {
                            for byte in scalar.utf8 {
                                piece.append(bBase + UInt32(byte))
                            }
                        }
                    }
                    if !overflowed {
                        flushPiece()
                    }
                }

                var start = 0
                var i = 0
                while i < input.count && !overflowed {
                    if ids.count - 1 >= maxContent {
                        truncated = true
                        break
                    }
                    if let options = addedByFirst[input[i].value],
                        let sym = options.first(where: { s in
                            guard s.scalars.count <= input.count - i else { return false }
                            for j in s.scalars.indices where input[i + j].value != s.scalars[j] { return false }
                            return true
                        })
                    {
                        var end = i
                        if sym.left {
                            while end > start && input[end - 1].properties.isWhitespace { end -= 1 }
                        }
                        encodePlain(start, end)
                        if overflowed { break }
                        if ids.count - 1 < maxContent {
                            ids.append(Int64(sym.id))
                        } else {
                            truncated = true
                            break
                        }
                        i += sym.scalars.count
                        start = i
                    } else {
                        i += 1
                    }
                }
                if !overflowed && start < input.count && ids.count - 1 < maxContent {
                    encodePlain(start, input.count)
                } else if !overflowed && start < input.count {
                    truncated = true
                }
            }
        } catch let err as EmbedError {
            throw err
        } catch {
            throw .invalidHeader
        }

        if overflowed {
            return TokenizationResult(ids: [Self.bosTokenID, Self.eosTokenID], truncated: true, overflow: true)
        }
        ids.append(Self.eosTokenID)
        return TokenizationResult(ids: ids, truncated: truncated, overflow: false)
    }
}
