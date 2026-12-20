import Foundation
import Synchronization

/// Hugging Face byte-level BPE tokenizer (`src/dictation/cleanup/v2/bpe.rs`).
///
/// Encodes each word independently (`is_split_into_words`, `add_prefix_space = false`):
/// NFC normalization, leftmost-longest added-token extraction, GPT-2 regex pre-tokenization,
/// byte-level symbol mapping, and lowest-rank-first BPE merges. Packs words into overlapping
/// whole-word windows with optional ASR/style prefix tokens after `[CLS]`.
nonisolated final class BpeTokenizer: Sendable {
    enum TokenizerError: Error, Equatable, LocalizedError {
        case unreadable(String)
        case unsupported(String)
        case missingByte
        case missingSpecialToken(String)

        var errorDescription: String? {
            switch self {
            case .unreadable(let message):
                "the cleanup tokenizer is unreadable: \(message)"
            case .unsupported(let what):
                "the cleanup tokenizer's \(what) is not supported"
            case .missingByte:
                "the cleanup tokenizer is missing a byte"
            case .missingSpecialToken(let name):
                "cleanup tokenizer lacks special token \(name)"
            }
        }
    }

    /// One model window's worth of whole words (`bpe::Window`).
    struct Window: Equatable, Sendable {
        let wordRange: Range<Int>
        let inputIDs: [Int32]
        let firstTokenPositions: [Int]
    }

    private struct MergeResult: Sendable {
        let rank: UInt32
        let merged: UInt32
    }

    private static let piecesRegex: NSRegularExpression = {
        let pattern = "'s|'t|'re|'ve|'m|'ll|'d| ?\\p{L}+| ?\\p{N}+| ?[^\\s\\p{L}\\p{N}]+|\\s+"
        return try! NSRegularExpression(pattern: pattern, options: [])
    }()

    static let byteChars: [Unicode.Scalar] = {
        var chars = [Unicode.Scalar](repeating: Unicode.Scalar(0), count: 256)
        var next: UInt32 = 256
        for byte in 0..<256 {
            let printable = (byte >= 0x21 && byte <= 0x7E)
                || (byte >= 0xA1 && byte <= 0xAC)
                || (byte >= 0xAE && byte <= 0xFF)
            if printable {
                chars[byte] = Unicode.Scalar(byte)!
            } else {
                chars[byte] = Unicode.Scalar(next)!
                next += 1
            }
        }
        return chars
    }()

    private let vocab: [String: UInt32]
    private let merges: [UInt64: MergeResult]
    private let byteTokenIDs: [UInt32?]
    private let addedTokens: [(content: String, id: UInt32)]
    private let addedTokenFirstBytes: [Bool]
    private let pieceCache = Mutex<[String: [UInt32]]>([:])
    private static let pieceCacheLimit = 4096
    let clsID: UInt32
    let sepID: UInt32

    private init(
        vocab: [String: UInt32],
        merges: [UInt64: MergeResult],
        byteTokenIDs: [UInt32?],
        addedTokens: [(content: String, id: UInt32)],
        clsID: UInt32,
        sepID: UInt32
    ) {
        self.vocab = vocab
        self.merges = merges
        self.byteTokenIDs = byteTokenIDs
        self.addedTokens = addedTokens
        var firstBytes = [Bool](repeating: false, count: 256)
        for (content, _) in addedTokens {
            if let b = content.utf8.first {
                firstBytes[Int(b)] = true
            }
        }
        self.addedTokenFirstBytes = firstBytes
        self.clsID = clsID
        self.sepID = sepID
    }

    static func fromJSON(_ json: String) throws -> BpeTokenizer {
        try fromJSON(Data(json.utf8))
    }

    static func fromJSON(_ data: Data) throws -> BpeTokenizer {
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw TokenizerError.unreadable(error.localizedDescription)
        }
        guard let root = parsed as? [String: Any] else {
            throw TokenizerError.unreadable("expected top-level JSON object")
        }
        guard let model = root["model"] as? [String: Any],
              let modelType = model["type"] as? String else {
            throw TokenizerError.unreadable("missing model.type")
        }
        guard modelType == "BPE" else {
            throw TokenizerError.unsupported("model")
        }
        if let normalizerObj = root["normalizer"], !(normalizerObj is NSNull) {
            guard let normalizer = normalizerObj as? [String: Any],
                  let normalizerType = normalizer["type"] as? String else {
                throw TokenizerError.unreadable("invalid normalizer")
            }
            if normalizerType != "NFC" {
                throw TokenizerError.unsupported("normalizer")
            }
        }
        guard let pre = root["pre_tokenizer"] as? [String: Any],
              let preType = pre["type"] as? String else {
            throw TokenizerError.unreadable("missing pre_tokenizer")
        }
        let addPrefixSpace = (pre["add_prefix_space"] as? Bool) ?? false
        let useRegex = (pre["use_regex"] as? Bool) ?? true
        guard preType == "ByteLevel",
              addPrefixSpace == false,
              useRegex == true else {
            throw TokenizerError.unsupported("pre-tokenizer")
        }
        guard let rawVocab = model["vocab"] as? [String: Any] else {
            throw TokenizerError.unreadable("missing model.vocab")
        }
        var vocab: [String: UInt32] = [:]
        vocab.reserveCapacity(rawVocab.count)
        for (token, value) in rawVocab {
            guard let num = value as? NSNumber,
                  CFGetTypeID(num) != CFBooleanGetTypeID(),
                  let id = UInt32(exactly: num.int64Value),
                  Double(id) == num.doubleValue else {
                throw TokenizerError.unreadable("invalid vocab token ID")
            }
            vocab[token] = id
        }

        guard let rawMerges = model["merges"] as? [Any] else {
            throw TokenizerError.unreadable("missing model.merges")
        }

        var byteTokenIDs = [UInt32?](repeating: nil, count: 256)
        for byte in 0..<256 {
            byteTokenIDs[byte] = vocab[String(byteChars[byte])]
        }
        for byte in 0..<0x80 where byteTokenIDs[byte] == nil {
            throw TokenizerError.missingByte
        }

        var merges: [UInt64: MergeResult] = [:]
        merges.reserveCapacity(rawMerges.count)
        for (rank, entry) in rawMerges.enumerated() {
            let left: String
            let right: String
            if let joined = entry as? String {
                guard let space = joined.firstIndex(of: " ") else { continue }
                left = String(joined[..<space])
                right = String(joined[joined.index(after: space)...])
            } else if let pair = entry as? [String], pair.count == 2 {
                left = pair[0]
                right = pair[1]
            } else {
                throw TokenizerError.unreadable("invalid merge entry")
            }
            let mergedText = left + right
            if let leftID = vocab[left],
               let rightID = vocab[right],
               let mergedID = vocab[mergedText] {
                let key = Self.pairKey(leftID, rightID)
                if merges[key] == nil {
                    merges[key] = MergeResult(rank: UInt32(rank), merged: mergedID)
                }
            }
        }

        var allAdded: [(content: String, id: UInt32)] = []
        if let rawAddedObj = root["added_tokens"], !(rawAddedObj is NSNull) {
            guard let rawAdded = rawAddedObj as? [[String: Any]] else {
                throw TokenizerError.unreadable("invalid added_tokens")
            }
            allAdded.reserveCapacity(rawAdded.count)
            for item in rawAdded {
                guard let content = item["content"] as? String,
                      let num = item["id"] as? NSNumber,
                      CFGetTypeID(num) != CFBooleanGetTypeID(),
                      let id = UInt32(exactly: num.int64Value),
                      Double(id) == num.doubleValue else {
                    throw TokenizerError.unreadable("invalid added token entry")
                }
                allAdded.append((content: content, id: id))
            }
        }

        func special(_ name: String) throws -> UInt32 {
            guard let token = allAdded.first(where: { $0.content == name }) else {
                throw TokenizerError.missingSpecialToken(name)
            }
            return token.id
        }
        let clsID = try special("[CLS]")
        let sepID = try special("[SEP]")

        let addedTokens = allAdded
            .filter { !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.content.utf8.count > $1.content.utf8.count }

        return BpeTokenizer(
            vocab: vocab,
            merges: merges,
            byteTokenIDs: byteTokenIDs,
            addedTokens: addedTokens,
            clsID: clsID,
            sepID: sepID
        )
    }

    func tokenID(for token: String) -> UInt32? {
        vocab[token]
    }

    func prefixID(_ token: String) throws -> Int32 {
        guard let found = addedTokens.first(where: { $0.content == token }),
              let id = Int32(exactly: found.id) else {
            throw TokenizerError.missingSpecialToken(token)
        }
        return id
    }

    func encodeWord(_ word: String) -> [UInt32] {
        // Pure-ASCII strings are already in NFC canonical form.
        var isASCII = true
        var mayContainAdded = false
        for byte in word.utf8 {
            if byte >= 0x80 { isASCII = false }
            if addedTokenFirstBytes[Int(byte)] { mayContainAdded = true }
        }

        if isASCII && !mayContainAdded {
            var ids: [UInt32] = []
            encodeText(word, isASCII: true, into: &ids)
            return ids
        }

        let normalized = isASCII ? word : word.precomposedStringWithCanonicalMapping
        if !isASCII && !mayContainAdded {
            for byte in normalized.utf8 where addedTokenFirstBytes[Int(byte)] {
                mayContainAdded = true
                break
            }
        }
        var ids: [UInt32] = []
        if !mayContainAdded {
            encodeText(normalized, isASCII: isASCII, into: &ids)
            return ids
        }

        var rest = normalized[...]

        while !rest.isEmpty {
            var bestRange: Range<String.Index>?
            var bestTokenID: UInt32 = 0
            var bestLength = 0

            for (content, id) in addedTokens {
                guard let range = rest.range(of: content, options: .literal) else { continue }
                let length = content.utf8.count
                if let current = bestRange {
                    if range.lowerBound < current.lowerBound
                        || (range.lowerBound == current.lowerBound && length > bestLength) {
                        bestRange = range
                        bestTokenID = id
                        bestLength = length
                    }
                } else {
                    bestRange = range
                    bestTokenID = id
                    bestLength = length
                }
            }

            guard let match = bestRange else {
                encodeText(String(rest), isASCII: isASCII, into: &ids)
                break
            }
            if match.lowerBound > rest.startIndex {
                encodeText(String(rest[..<match.lowerBound]), isASCII: isASCII, into: &ids)
            }
            ids.append(bestTokenID)
            rest = rest[match.upperBound...]
        }

        return ids
    }

    /// Overlapping whole-word windows (`bpe.rs::overlapping`).
    func overlapping(
        words: [String],
        maxTokens: Int = 512,
        prefix: [Int32] = [],
        overlap: Int = 16
    ) -> [Window] {
        guard !words.isEmpty else { return [] }
        let room = max(1, max(0, maxTokens - (2 + prefix.count)))
        let encoded: [[UInt32]] = words.map { word in
            var ids = encodeWord(word)
            if ids.count > room {
                ids.removeSubrange(room...)
            }
            return ids
        }

        var windows: [Window] = []
        var start = 0
        while start < words.count {
            var ids: [Int32] = [Int32(clsID)]
            ids.append(contentsOf: prefix)
            var first: [Int] = []
            var end = start
            var used = 0
            while end < words.count && used + encoded[end].count <= room {
                first.append(ids.count)
                ids.append(contentsOf: encoded[end].map { Int32($0) })
                used += encoded[end].count
                end += 1
            }
            ids.append(Int32(sepID))
            windows.append(Window(
                wordRange: start..<end,
                inputIDs: ids,
                firstTokenPositions: first
            ))
            if end == words.count {
                break
            }
            let back = min(overlap, max(0, (end - start) - 1))
            start = max(start + 1, end - back)
        }
        return windows
    }

    private func encodeText(_ text: String, isASCII: Bool, into ids: inout [UInt32]) {
        guard !text.isEmpty else { return }
        // Fast path for pure-ASCII letter/digit words with optional trailing ASCII
        // punctuation (e.g. "hello", "hello,", "2026."), skipping NSString bridging
        // and ICU piecesRegex entirely.
        if isASCII {
            let utf8 = text.utf8
            var idx = utf8.startIndex
            let end = utf8.endIndex
            let first = utf8[idx]
            let isLetterHead = (first >= 0x41 && first <= 0x5A) || (first >= 0x61 && first <= 0x7A)
            let isDigitHead = first >= 0x30 && first <= 0x39
            if isLetterHead || isDigitHead {
                idx = utf8.index(after: idx)
                if isLetterHead {
                    while idx < end {
                        let b = utf8[idx]
                        if (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) {
                            idx = utf8.index(after: idx)
                        } else {
                            break
                        }
                    }
                } else {
                    while idx < end {
                        let b = utf8[idx]
                        if b >= 0x30 && b <= 0x39 {
                            idx = utf8.index(after: idx)
                        } else {
                            break
                        }
                    }
                }
                if idx == end {
                    encodePiece(text[...], into: &ids)
                    return
                }
                // Check if remainder is solely ASCII punctuation (0x21...0x7E excluding alnum).
                let splitIdx = idx
                var allPunct = true
                while idx < end {
                    let b = utf8[idx]
                    let isAsciiPrint = b >= 0x21 && b <= 0x7E
                    let isAlnum = (b >= 0x30 && b <= 0x39)
                        || (b >= 0x41 && b <= 0x5A)
                        || (b >= 0x61 && b <= 0x7A)
                    if !isAsciiPrint || isAlnum {
                        allPunct = false
                        break
                    }
                    idx = utf8.index(after: idx)
                }
                if allPunct {
                    encodePiece(text[..<splitIdx], into: &ids)
                    encodePiece(text[splitIdx...], into: &ids)
                    return
                }
            }
        }
        let nsText = text as NSString
        let matches = Self.piecesRegex.matches(
            in: text,
            options: [],
            range: NSRange(location: 0, length: nsText.length)
        )
        for match in matches {
            guard let range = Range(match.range, in: text) else { continue }
            encodePiece(text[range], into: &ids)
        }
    }

    private struct MergeHeapEntry {
        let rank: UInt32
        let left: Int
        let right: Int
        let leftVer: UInt32
        let rightVer: UInt32
        let merged: UInt32

        @inline(__always)
        static func precedes(_ a: MergeHeapEntry, _ b: MergeHeapEntry) -> Bool {
            a.rank < b.rank || (a.rank == b.rank && a.left < b.left)
        }
    }

    private struct MergeMinHeap {
        private var storage: [MergeHeapEntry] = []

        mutating func reserveCapacity(_ n: Int) { storage.reserveCapacity(n) }

        mutating func push(_ entry: MergeHeapEntry) {
            storage.append(entry)
            var i = storage.count - 1
            while i > 0 {
                let parent = (i - 1) >> 1
                if MergeHeapEntry.precedes(storage[i], storage[parent]) {
                    storage.swapAt(i, parent)
                    i = parent
                } else {
                    break
                }
            }
        }

        mutating func pop() -> MergeHeapEntry? {
            guard !storage.isEmpty else { return nil }
            let top = storage[0]
            let last = storage.removeLast()
            if !storage.isEmpty {
                storage[0] = last
                var i = 0
                let count = storage.count
                while true {
                    let left = (i << 1) + 1
                    let right = left + 1
                    var smallest = i
                    if left < count && MergeHeapEntry.precedes(storage[left], storage[smallest]) {
                        smallest = left
                    }
                    if right < count && MergeHeapEntry.precedes(storage[right], storage[smallest]) {
                        smallest = right
                    }
                    if smallest == i { break }
                    storage.swapAt(i, smallest)
                    i = smallest
                }
            }
            return top
        }
    }

    private func encodePiece(_ piece: Substring, into ids: inout [UInt32]) {
        let key = String(piece)
        if let cached = pieceCache.withLock({ $0[key] }) {
            ids.append(contentsOf: cached)
            return
        }
        var symbols: [UInt32] = []
        symbols.reserveCapacity(piece.utf8.count)
        for byte in piece.utf8 {
            if let id = byteTokenIDs[Int(byte)] {
                symbols.append(id)
            }
        }
        if symbols.count > 32 {
            // Linked-list + min-heap BPE merge: O(L log L), breaking equal-rank
            // ties strictly by leftmost node index.
            let m = symbols.count
            var prev = [Int](repeating: -1, count: m)
            var next = [Int](repeating: -1, count: m)
            var alive = [Bool](repeating: true, count: m)
            var ver = [UInt32](repeating: 0, count: m)
            var heap = MergeMinHeap()
            heap.reserveCapacity(m * 2)
            for i in 0..<m {
                prev[i] = i - 1
                next[i] = (i + 1 < m) ? (i + 1) : -1
                if i + 1 < m, let cand = merges[Self.pairKey(symbols[i], symbols[i + 1])] {
                    heap.push(MergeHeapEntry(
                        rank: cand.rank, left: i, right: i + 1,
                        leftVer: 0, rightVer: 0, merged: cand.merged
                    ))
                }
            }
            while let entry = heap.pop() {
                let l = entry.left
                let r = entry.right
                guard alive[l], alive[r], next[l] == r,
                      ver[l] == entry.leftVer, ver[r] == entry.rightVer else {
                    continue
                }
                symbols[l] = entry.merged
                ver[l] &+= 1
                alive[r] = false
                ver[r] &+= 1
                let after = next[r]
                next[l] = after
                if after != -1 {
                    prev[after] = l
                }
                let before = prev[l]
                if before != -1, let cand = merges[Self.pairKey(symbols[before], symbols[l])] {
                    heap.push(MergeHeapEntry(
                        rank: cand.rank, left: before, right: l,
                        leftVer: ver[before], rightVer: ver[l], merged: cand.merged
                    ))
                }
                if after != -1, let cand = merges[Self.pairKey(symbols[l], symbols[after])] {
                    heap.push(MergeHeapEntry(
                        rank: cand.rank, left: l, right: after,
                        leftVer: ver[l], rightVer: ver[after], merged: cand.merged
                    ))
                }
            }
            var compacted: [UInt32] = []
            compacted.reserveCapacity(m)
            var cur = 0
            while cur != -1 {
                compacted.append(symbols[cur])
                cur = next[cur]
            }
            symbols = compacted
        } else {
            while symbols.count >= 2 {
                var bestRank = UInt32.max
                var bestIndex = -1
                var bestMerged: UInt32 = 0
                for index in 0..<(symbols.count - 1) {
                    if let candidate = merges[Self.pairKey(symbols[index], symbols[index + 1])],
                       candidate.rank < bestRank {
                        bestRank = candidate.rank
                        bestIndex = index
                        bestMerged = candidate.merged
                    }
                }
                guard bestIndex >= 0 else { break }
                symbols[bestIndex] = bestMerged
                symbols.remove(at: bestIndex + 1)
            }
        }
        pieceCache.withLock { cache in
            if cache.count >= Self.pieceCacheLimit {
                cache.removeAll(keepingCapacity: true)
            }
            cache[key] = symbols
        }
        ids.append(contentsOf: symbols)
    }

    @inline(__always)
    private static func pairKey(_ left: UInt32, _ right: UInt32) -> UInt64 {
        (UInt64(left) << 32) | UInt64(right)
    }
}