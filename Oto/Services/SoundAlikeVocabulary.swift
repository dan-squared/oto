//
//  SoundAlikeVocabulary.swift
//  Oto
//
//  Deterministic phonetic & spelling-similarity matcher against user Dictionary
//  and active-window vocabulary, ported from anomalyco/hex
//  `src/dictation/sound_alike.rs` (MIT License).
//
//  Fixes what exact string matching misses across every ASR engine:
//  - Mid-sentence names: "Zofie" -> "Žofie", "Stacy" -> "Stacey",
//    "Jeff" -> "Geoff", "Versal" -> "Vercel" (English SoundKey + ≤2 edits).
//  - Split/misheard compounds: "super base" -> "Supabase",
//    "hive mind" -> "HiveMind", "cube cuttle" -> "kubectl".
//
//  Safety invariants:
//  - Never touches URLs, emails, paths, code, backticks, sentence starts,
//    adjacent capitalized titles, already-listed words, or ambiguous ties.
//

import Foundation
import Synchronization

nonisolated enum SoundAlikeVocabulary: Sendable {
    private static let maxEdits = 2
    private static let minSoundCompoundLetters = 6
    private static let minLowercaseCompoundLetters = 6
    private static let maxSpan = 3

    private static let posixLocale = Locale(identifier: "en_US_POSIX")
    private static let maxScreenTerms = 24
    private static let userIndexCacheLimit = 4
    private static let leadChars: Set<Character> = ["(", "[", "{", "\"", "'", "“", "‘"]
    private static let trailChars: Set<Character> = [",", ".", "?", "!", ";", ":", ")", "]", "}", "\"", "'", "”", "’", "…"]
    private static let sentenceEnders: Set<Character> = [".", "?", "!", ":"]
    private static let vowelBytes: [Bool] = {
        var table = [Bool](repeating: false, count: 128)
        for byte in [UInt8(ascii: "a"), UInt8(ascii: "e"), UInt8(ascii: "i"), UInt8(ascii: "o"), UInt8(ascii: "u"), UInt8(ascii: "y")] {
            table[Int(byte)] = true
        }
        return table
    }()

    private struct Term: Sendable {
        let written: String
        let lowerWritten: String
        let lettersBytes: [UInt8]
        let foldedBytes: [UInt8]
        let soundKeyBytes: [UInt8]
        let soundFirstByte: UInt8
        let lettersMask: UInt32
        let foldedMask: UInt32
        let isName: Bool
        let isCompound: Bool

        static func make(_ raw: String) -> Term? {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.count >= 3 else { return nil }

            let allLetter = text.allSatisfy(\.isLetter)
            let isName = allLetter
                && text.first?.isUppercase == true
                && !(text.count > 1 && text.allSatisfy { !$0.isLowercase })

            let allAlphaNum = allLetter || text.allSatisfy { $0.isLetter || $0.isNumber }
            let hasInnerUpper = allAlphaNum
                && text.dropFirst().contains(where: \.isUppercase)
                && text.contains(where: \.isLowercase)

            guard isName || allAlphaNum else { return nil }

            let cleanBytes = asciiLettersBytes(text)
            let minNeeded = isName ? 3 : 4
            guard cleanBytes.count >= minNeeded else { return nil }

            let isCompound = allAlphaNum
                && cleanBytes.count >= 4
                && (hasInnerUpper || cleanBytes.count >= minLowercaseCompoundLetters)
            guard isName || isCompound else { return nil }

            let foldedBytes = spellingFoldBytes(cleanBytes)
            let soundKeyBytes = soundKeyBytesFromASCII(cleanBytes)

            return Term(
                written: text,
                lowerWritten: text.lowercased(),
                lettersBytes: cleanBytes,
                foldedBytes: foldedBytes,
                soundKeyBytes: soundKeyBytes,
                soundFirstByte: soundKeyBytes.first ?? 0,
                lettersMask: letterBitmask(cleanBytes),
                foldedMask: letterBitmask(foldedBytes),
                isName: isName,
                isCompound: isCompound
            )
        }
    }

    private struct DPRows {
        var prev2: [Int] = []
        var prev1: [Int] = []
        var curr: [Int] = []

        mutating func ensure(count: Int) {
            if prev2.count < count {
                prev2 = [Int](repeating: 0, count: count)
                prev1 = [Int](repeating: 0, count: count)
                curr = [Int](repeating: 0, count: count)
            }
        }
    }

    private struct Scratch {
        var dp = DPRows()
        var joinedBytes: [UInt8] = []
        var foldedBytes: [UInt8] = []
        var soundBytes: [UInt8] = []
        var workBytes: [UInt8] = []
    }

    private struct VocabIndex: Sendable {
        let listed: Set<String>
        let seenNamesLower: Set<String>
        let seenCompoundsLower: Set<String>
        let hasNames: Bool
        let hasCompounds: Bool
        let hasHyphenatedTerm: Bool
        let minCompoundLen: Int
        let maxCompoundLen: Int
        let namesByFolded: [[UInt8]: [Term]]
        let namesBySoundKey: [[UInt8]: [Term]]
        let compoundsByLetters: [[UInt8]: [Term]]
        let compoundsBySoundKey: [[UInt8]: [Term]]
        let compoundsBySoundFirst: [UInt8: [Int: [Term]]]

        init(terms: [String]) {
            var listed = Set<String>()
            listed.reserveCapacity(terms.count)
            var seenNamesLower = Set<String>()
            var seenCompoundsLower = Set<String>()
            var namesByFolded: [[UInt8]: [Term]] = [:]
            var namesBySoundKey: [[UInt8]: [Term]] = [:]
            var compoundsByLetters: [[UInt8]: [Term]] = [:]
            var compoundsBySoundKey: [[UInt8]: [Term]] = [:]
            var compoundsBySoundFirst: [UInt8: [Int: [Term]]] = [:]
            var hasNames = false
            var hasCompounds = false
            var hasHyphenatedTerm = false
            var minCompoundLen = Int.max
            var maxCompoundLen = 0

            for raw in terms {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let lower = trimmed.lowercased()
                listed.insert(lower)
                if trimmed.utf8.contains(0x2D) {
                    hasHyphenatedTerm = true
                }

                guard let term = Term.make(trimmed) else { continue }
                if term.isName, seenNamesLower.insert(term.lowerWritten).inserted {
                    hasNames = true
                    namesByFolded[term.foldedBytes, default: []].append(term)
                    if term.soundKeyBytes.count >= 2 {
                        namesBySoundKey[term.soundKeyBytes, default: []].append(term)
                    }
                }
                if term.isCompound, seenCompoundsLower.insert(term.lowerWritten).inserted {
                    hasCompounds = true
                    let len = term.lettersBytes.count
                    if len < minCompoundLen { minCompoundLen = len }
                    if len > maxCompoundLen { maxCompoundLen = len }
                    compoundsByLetters[term.lettersBytes, default: []].append(term)
                    if len >= SoundAlikeVocabulary.minSoundCompoundLetters {
                        if term.soundKeyBytes.count >= 3 {
                            compoundsBySoundKey[term.soundKeyBytes, default: []].append(term)
                        }
                        if term.soundFirstByte != 0 {
                            compoundsBySoundFirst[term.soundFirstByte, default: [:]][len, default: []].append(term)
                        }
                    }
                }
            }

            self.listed = listed
            self.seenNamesLower = seenNamesLower
            self.seenCompoundsLower = seenCompoundsLower
            self.hasNames = hasNames
            self.hasCompounds = hasCompounds
            self.hasHyphenatedTerm = hasHyphenatedTerm
            self.minCompoundLen = minCompoundLen
            self.maxCompoundLen = maxCompoundLen
            self.namesByFolded = namesByFolded
            self.namesBySoundKey = namesBySoundKey
            self.compoundsByLetters = compoundsByLetters
            self.compoundsBySoundKey = compoundsBySoundKey
            self.compoundsBySoundFirst = compoundsBySoundFirst
        }

        func overlaying(screenTerms: [String]) -> VocabIndex {
            let capped = screenTerms.prefix(SoundAlikeVocabulary.maxScreenTerms)
            guard !capped.isEmpty else { return self }

            var listed = self.listed
            var seenNamesLower = self.seenNamesLower
            var seenCompoundsLower = self.seenCompoundsLower
            var namesByFolded = self.namesByFolded
            var namesBySoundKey = self.namesBySoundKey
            var compoundsByLetters = self.compoundsByLetters
            var compoundsBySoundKey = self.compoundsBySoundKey
            var compoundsBySoundFirst = self.compoundsBySoundFirst
            var hasNames = self.hasNames
            var hasCompounds = self.hasCompounds
            var hasHyphenatedTerm = self.hasHyphenatedTerm
            var minCompoundLen = self.minCompoundLen
            var maxCompoundLen = self.maxCompoundLen
            var changed = false

            for raw in capped {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let lower = trimmed.lowercased()
                if listed.insert(lower).inserted {
                    changed = true
                }
                if !hasHyphenatedTerm, trimmed.utf8.contains(0x2D) {
                    hasHyphenatedTerm = true
                    changed = true
                }
                guard let term = Term.make(trimmed) else { continue }
                // User dictionary terms already in seenNamesLower / seenCompoundsLower
                // always win over screen terms (even with differing case).
                if term.isName, seenNamesLower.insert(term.lowerWritten).inserted {
                    hasNames = true
                    changed = true
                    namesByFolded[term.foldedBytes, default: []].append(term)
                    if term.soundKeyBytes.count >= 2 {
                        namesBySoundKey[term.soundKeyBytes, default: []].append(term)
                    }
                }
                if term.isCompound, seenCompoundsLower.insert(term.lowerWritten).inserted {
                    hasCompounds = true
                    changed = true
                    let len = term.lettersBytes.count
                    if len < minCompoundLen { minCompoundLen = len }
                    if len > maxCompoundLen { maxCompoundLen = len }
                    compoundsByLetters[term.lettersBytes, default: []].append(term)
                    if len >= SoundAlikeVocabulary.minSoundCompoundLetters {
                        if term.soundKeyBytes.count >= 3 {
                            compoundsBySoundKey[term.soundKeyBytes, default: []].append(term)
                        }
                        if term.soundFirstByte != 0 {
                            compoundsBySoundFirst[term.soundFirstByte, default: [:]][len, default: []].append(term)
                        }
                    }
                }
            }

            guard changed else { return self }
            return VocabIndex(
                listed: listed,
                seenNamesLower: seenNamesLower,
                seenCompoundsLower: seenCompoundsLower,
                hasNames: hasNames,
                hasCompounds: hasCompounds,
                hasHyphenatedTerm: hasHyphenatedTerm,
                minCompoundLen: minCompoundLen,
                maxCompoundLen: maxCompoundLen,
                namesByFolded: namesByFolded,
                namesBySoundKey: namesBySoundKey,
                compoundsByLetters: compoundsByLetters,
                compoundsBySoundKey: compoundsBySoundKey,
                compoundsBySoundFirst: compoundsBySoundFirst
            )
        }

        private init(
            listed: Set<String>,
            seenNamesLower: Set<String>,
            seenCompoundsLower: Set<String>,
            hasNames: Bool,
            hasCompounds: Bool,
            hasHyphenatedTerm: Bool,
            minCompoundLen: Int,
            maxCompoundLen: Int,
            namesByFolded: [[UInt8]: [Term]],
            namesBySoundKey: [[UInt8]: [Term]],
            compoundsByLetters: [[UInt8]: [Term]],
            compoundsBySoundKey: [[UInt8]: [Term]],
            compoundsBySoundFirst: [UInt8: [Int: [Term]]]
        ) {
            self.listed = listed
            self.seenNamesLower = seenNamesLower
            self.seenCompoundsLower = seenCompoundsLower
            self.hasNames = hasNames
            self.hasCompounds = hasCompounds
            self.hasHyphenatedTerm = hasHyphenatedTerm
            self.minCompoundLen = minCompoundLen
            self.maxCompoundLen = maxCompoundLen
            self.namesByFolded = namesByFolded
            self.namesBySoundKey = namesBySoundKey
            self.compoundsByLetters = compoundsByLetters
            self.compoundsBySoundKey = compoundsBySoundKey
            self.compoundsBySoundFirst = compoundsBySoundFirst
        }
    }

    private struct WordToken {
        let range: Range<String.Index>
        let core: String
        let possessive: String
        let lettersBytes: [UInt8]
        let isCapitalized: Bool
        let startsSentence: Bool
        let hasLeadingPunct: Bool
        let hasTrailingPunct: Bool
        let isProtected: Bool
    }

    /// Small LRU cache keyed by the exact user terms array: building
    /// VocabIndex folds + sound-keys every term, so dictations with an
    /// unchanged user dictionary reuse it and overlay ephemeral screenTerms.
    private static let userIndexCache = Mutex<[(terms: [String], index: VocabIndex)]>([])

    private static func cachedVocabIndex(terms: [String]) -> VocabIndex {
        if let hit = userIndexCache.withLock({ entries -> VocabIndex? in
            guard let idx = entries.firstIndex(where: { $0.terms == terms }) else { return nil }
            let entry = entries.remove(at: idx)
            entries.append(entry)
            return entry.index
        }) {
            return hit
        }
        let built = VocabIndex(terms: terms)
        userIndexCache.withLock { entries in
            entries.removeAll { $0.terms == terms }
            if entries.count >= userIndexCacheLimit {
                entries.removeFirst()
            }
            entries.append((terms, built))
        }
        return built
    }

    static func apply(
        terms: [String],
        to text: String,
        locale: Locale? = nil
    ) -> String {
        guard !text.isEmpty, !terms.isEmpty else { return text }
        let vocab = cachedVocabIndex(terms: terms)
        return apply(vocab: vocab, to: text, locale: locale)
    }

    static func apply(
        userTerms: [String],
        screenTerms: [String],
        in text: String,
        locale: Locale? = nil
    ) -> String {
        guard !text.isEmpty else { return text }
        guard !userTerms.isEmpty || !screenTerms.isEmpty else { return text }
        let base = cachedVocabIndex(terms: userTerms)
        let vocab = screenTerms.isEmpty ? base : base.overlaying(screenTerms: screenTerms)
        return apply(vocab: vocab, to: text, locale: locale)
    }

    private static func apply(
        vocab: VocabIndex,
        to text: String,
        locale: Locale?
    ) -> String {
        guard vocab.hasNames || vocab.hasCompounds else { return text }
        let lang = locale?.language.languageCode?.identifier.lowercased() ?? "en"
        let isEnglish = lang.isEmpty || lang == "en"

        let words = tokenize(text, hasHyphenatedTerm: vocab.hasHyphenatedTerm)
        guard !words.isEmpty else { return text }

        var output = ""
        output.reserveCapacity(text.count)
        var cursor = text.startIndex
        var index = 0
        var scratch = Scratch()

        while index < words.count {
            let match = matchCompound(
                words: words,
                at: index,
                vocab: vocab,
                isEnglish: isEnglish,
                scratch: &scratch
            ) ?? matchName(
                words: words,
                at: index,
                vocab: vocab,
                isEnglish: isEnglish,
                scratch: &scratch
            ).map { ($0, 1) }

            guard let (replacement, span) = match else {
                index += 1
                continue
            }

            let first = words[index]
            let last = words[index + span - 1]
            let existing = text[first.range.lowerBound..<last.range.upperBound]
            let target = replacement + last.possessive
            if existing != target {
                output.append(contentsOf: text[cursor..<first.range.lowerBound])
                output.append(target)
                cursor = last.range.upperBound
            }
            index += span
        }

        if cursor == text.startIndex {
            return text
        }
        output.append(contentsOf: text[cursor..<text.endIndex])
        return output
    }

    // MARK: - Name & Compound matching

    private static func matchName(
        words: [WordToken],
        at index: Int,
        vocab: VocabIndex,
        isEnglish: Bool,
        scratch: inout Scratch
    ) -> String? {
        guard vocab.hasNames else { return nil }
        let word = words[index]
        guard !word.isProtected,
              word.isCapitalized,
              !word.startsSentence,
              word.lettersBytes.count >= 3,
              !vocab.listed.contains(word.core.lowercased())
        else { return nil }

        // Avoid rewriting titles like "A Study in Scarlet" where adjacent words are capitalized.
        if index > 0, words[index - 1].isCapitalized, !words[index - 1].startsSentence {
            return nil
        }

        spellingFoldBytes(word.lettersBytes, into: &scratch.foldedBytes, work: &scratch.workBytes)
        if let exactFoldMatches = vocab.namesByFolded[scratch.foldedBytes] {
            if exactFoldMatches.count == 1 {
                return exactFoldMatches[0].written
            }
            if exactFoldMatches.count > 1 {
                return nil
            }
        }

        guard isEnglish else { return nil }
        soundKeyBytesFromASCII(word.lettersBytes, into: &scratch.soundBytes, work: &scratch.workBytes)
        guard scratch.soundBytes.count >= 2,
              let candidates = vocab.namesBySoundKey[scratch.soundBytes]
        else { return nil }

        let wordMask = letterBitmask(word.lettersBytes)
        var bestTerm: String?
        var bestDist = Int.max
        var tie = false

        for term in candidates {
            if abs(word.lettersBytes.count - term.lettersBytes.count) > maxEdits { continue }
            if max((wordMask & ~term.lettersMask).nonzeroBitCount, (term.lettersMask & ~wordMask).nonzeroBitCount) > maxEdits {
                continue
            }
            let dist = damerauLevenshteinBytes(
                word.lettersBytes,
                term.lettersBytes,
                maxAllowed: maxEdits,
                rows: &scratch.dp
            )
            // dist == 0 with different raw letters means the FOLDED forms
            // match (spelling variants like Stacy/Stacey): exact-fold was
            // already handled above, so only accept it here when the raw
            // letters actually differ.
            guard dist <= maxEdits, dist > 0 || word.lettersBytes != term.lettersBytes else { continue }
            if dist < bestDist {
                bestDist = dist
                bestTerm = term.written
                tie = false
            } else if dist == bestDist, bestTerm != term.written {
                tie = true
            }
        }
        return tie ? nil : bestTerm
    }

    private static func matchCompound(
        words: [WordToken],
        at index: Int,
        vocab: VocabIndex,
        isEnglish: Bool,
        scratch: inout Scratch
    ) -> (String, Int)? {
        guard vocab.hasCompounds else { return nil }
        let maxTry = min(maxSpan, words.count - index)
        guard maxTry >= 2 else { return nil }

        for span in stride(from: maxTry, through: 2, by: -1) {
            let slice = words[index..<(index + span)]
            if slice.contains(where: { $0.isProtected || $0.lettersBytes.isEmpty }) { continue }
            // Don't cross sentence boundaries inside a compound.
            if slice.dropFirst().contains(where: \.startsSentence) { continue }
            // Don't join across interior punctuation (e.g. "super, base" or "super (base)").
            if slice.dropLast().contains(where: { $0.hasTrailingPunct || !$0.possessive.isEmpty }) { continue }
            if slice.dropFirst().contains(where: \.hasLeadingPunct) { continue }

            scratch.joinedBytes.removeAll(keepingCapacity: true)
            for token in slice {
                scratch.joinedBytes.append(contentsOf: token.lettersBytes)
            }
            let joinedLen = scratch.joinedBytes.count
            guard joinedLen >= 4 else { continue }

            if let exact = vocab.compoundsByLetters[scratch.joinedBytes] {
                if exact.count == 1 {
                    return (exact[0].written, span)
                }
                if exact.count > 1 {
                    continue
                }
            }

            guard isEnglish, joinedLen >= minSoundCompoundLetters else { continue }
            soundKeyBytesFromASCII(scratch.joinedBytes, into: &scratch.soundBytes, work: &scratch.workBytes)
            guard scratch.soundBytes.count >= 3, let firstByte = scratch.soundBytes.first else { continue }
            let allowedEdits = scratch.soundBytes.count >= 4 ? (maxEdits + 1) : maxEdits

            let soundCandidates = vocab.compoundsBySoundKey[scratch.soundBytes]
            let canSearchFirstBucket = joinedLen >= 7
                && joinedLen >= vocab.minCompoundLen - maxEdits
                && joinedLen <= vocab.maxCompoundLen + maxEdits
            let firstBucket = canSearchFirstBucket ? vocab.compoundsBySoundFirst[firstByte] : nil
            guard soundCandidates != nil || firstBucket != nil else { continue }

            spellingFoldBytes(scratch.joinedBytes, into: &scratch.foldedBytes, work: &scratch.workBytes)
            let joinedMask = letterBitmask(scratch.joinedBytes)
            let foldedMask = letterBitmask(scratch.foldedBytes)
            let foldedLen = scratch.foldedBytes.count
            var bestTerm: String?
            var bestDist = Int.max
            var tie = false

            func consider(_ term: Term, soundMatches: Bool) {
                let cap = soundMatches ? allowedEdits : maxEdits
                // Fast length-difference bound before DP (triangle inequality).
                let rawLenDiff = abs(joinedLen - term.lettersBytes.count)
                let foldedLenDiff = abs(foldedLen - term.foldedBytes.count)
                if !soundMatches && rawLenDiff > maxEdits { return }
                if min(rawLenDiff, foldedLenDiff) > cap { return }

                // Exact O(1) bitmask lower bound before DP.
                let rawMaskLB = max(
                    (joinedMask & ~term.lettersMask).nonzeroBitCount,
                    (term.lettersMask & ~joinedMask).nonzeroBitCount
                )
                let foldedMaskLB = max(
                    (foldedMask & ~term.foldedMask).nonzeroBitCount,
                    (term.foldedMask & ~foldedMask).nonzeroBitCount
                )
                if !soundMatches && rawMaskLB > maxEdits { return }
                if min(rawMaskLB, foldedMaskLB) > cap { return }

                let rawDist: Int
                if rawLenDiff <= cap && rawMaskLB <= cap {
                    rawDist = damerauLevenshteinBytes(
                        scratch.joinedBytes,
                        term.lettersBytes,
                        maxAllowed: soundMatches ? cap : maxEdits,
                        rows: &scratch.dp
                    )
                } else {
                    rawDist = cap + 1
                }
                if !soundMatches && rawDist > maxEdits { return }

                let foldedDist: Int
                if foldedLenDiff <= cap && foldedMaskLB <= cap {
                    foldedDist = damerauLevenshteinBytes(
                        scratch.foldedBytes,
                        term.foldedBytes,
                        maxAllowed: cap,
                        rows: &scratch.dp
                    )
                } else {
                    foldedDist = cap + 1
                }
                let dist = min(rawDist, foldedDist)
                // dist == 0 via folded equality with DIFFERENT raw letters
                // is a genuine spelling-variant compound match (the old
                // blanket `dist > 0` rejected exactly those); raw-identical
                // was already handled by compoundsByLetters above.
                guard dist <= cap, dist > 0 || scratch.joinedBytes != term.lettersBytes else { return }
                if dist < bestDist {
                    bestDist = dist
                    bestTerm = term.written
                    tie = false
                } else if dist == bestDist, bestTerm != term.written {
                    tie = true
                }
            }

            if let soundCandidates {
                for term in soundCandidates {
                    consider(term, soundMatches: true)
                }
            }
            if let firstBucket {
                let lowLen = max(vocab.minCompoundLen, joinedLen - maxEdits)
                let highLen = min(vocab.maxCompoundLen, joinedLen + maxEdits)
                if lowLen <= highLen {
                    for len in lowLen...highLen {
                        guard let bucket = firstBucket[len] else { continue }
                        for term in bucket where term.soundKeyBytes != scratch.soundBytes {
                            consider(term, soundMatches: false)
                        }
                    }
                }
            }
            if !tie, let bestTerm {
                return (bestTerm, span)
            }
        }
        return nil
    }

    // MARK: - Phonetic key & edit distance

    /// Lightweight English phonetic key (inspired by Hex `SoundKey` / Metaphone):
    /// folds common English homophone spellings while keeping consonant skeleton
    /// sharp enough to avoid false positives.
    static func soundKey(_ raw: String) -> String {
        let clean = asciiLettersBytes(raw)
        return String(decoding: soundKeyBytesFromASCII(clean), as: UTF8.self)
    }

    @inline(__always)
    private static func letterBitmask(_ bytes: [UInt8]) -> UInt32 {
        var mask: UInt32 = 0
        for b in bytes where b >= 0x61 && b <= 0x7A {
            mask |= 1 << (b - 0x61)
        }
        return mask
    }

    private static func soundKeyBytesFromASCII(_ clean: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        var work: [UInt8] = []
        soundKeyBytesFromASCII(clean, into: &out, work: &work)
        return out
    }

    private static func soundKeyBytesFromASCII(_ clean: [UInt8], into outBytes: inout [UInt8], work bytes: inout [UInt8]) {
        outBytes.removeAll(keepingCapacity: true)
        guard !clean.isEmpty else { return }
        bytes.removeAll(keepingCapacity: true)
        bytes.append(contentsOf: clean)

        // 1. Leading silent consonant clusters (pure byte check, zero String allocs).
        if bytes.count >= 2 {
            let b0 = bytes[0], b1 = bytes[1]
            if (b0 == 0x6B && b1 == 0x6E) || (b0 == 0x67 && b1 == 0x6E) || (b0 == 0x70 && b1 == 0x6E) { // kn, gn, pn -> n
                bytes.removeFirst()
            } else if (b0 == 0x77 && b1 == 0x72) || (b0 == 0x70 && b1 == 0x73) { // wr -> r, ps -> s
                bytes.removeFirst()
            } else if b0 == 0x77 && b1 == 0x68 { // wh -> w
                bytes.remove(at: 1)
            }
        }

        // Helper: exact in-place byte-sequence replacement preserving the
        // exact ordering of phonetic replacements without allocations.
        // Every replacement here is no longer than its pattern, so a
        // read/write two-cursor compaction in the same buffer is exact
        // (writes never overtake the read cursor).
        @inline(__always)
        func replace2(_ a: UInt8, _ b: UInt8, with r0: UInt8, _ r1: UInt8 = 0) {
            let n = bytes.count
            guard n >= 2 else { return }
            var read = 0
            var write = 0
            var found = false
            while read < n {
                if read + 1 < n && bytes[read] == a && bytes[read + 1] == b {
                    found = true
                    if r0 != 0 { bytes[write] = r0; write += 1 }
                    if r1 != 0 { bytes[write] = r1; write += 1 }
                    read += 2
                } else {
                    bytes[write] = bytes[read]
                    write += 1
                    read += 1
                }
            }
            if found && write < n {
                bytes.removeLast(n - write)
            }
        }

        @inline(__always)
        func replace3(_ a: UInt8, _ b: UInt8, _ c: UInt8, with r0: UInt8, _ r1: UInt8 = 0) {
            let n = bytes.count
            guard n >= 3 else { return }
            var read = 0
            var write = 0
            var found = false
            while read < n {
                if read + 2 < n && bytes[read] == a && bytes[read + 1] == b && bytes[read + 2] == c {
                    found = true
                    if r0 != 0 { bytes[write] = r0; write += 1 }
                    if r1 != 0 { bytes[write] = r1; write += 1 }
                    read += 3
                } else {
                    bytes[write] = bytes[read]
                    write += 1
                    read += 1
                }
            }
            if found && write < n {
                bytes.removeLast(n - write)
            }
        }

        // Exact phonetic replacement sequence:
        // ("tch","ch"), ("dge","j"), ("ph","f"), ("ck","k"), ("qu","kw"), ("sch","sk"),
        // ("sh","x"), ("ch","x"), ("gh",""), ("ce","se"), ("ci","si"), ("cy","sy"),
        // ("ge","je"), ("gi","ji"), ("gy","jy"), ("c","k"), ("q","k"), ("z","s"), ("v","f")
        replace3(0x74, 0x63, 0x68, with: 0x63, 0x68) // tch -> ch
        replace3(0x64, 0x67, 0x65, with: 0x6A)       // dge -> j
        replace2(0x70, 0x68, with: 0x66)             // ph -> f
        replace2(0x63, 0x6B, with: 0x6B)             // ck -> k
        replace2(0x71, 0x75, with: 0x6B, 0x77)       // qu -> kw
        replace3(0x73, 0x63, 0x68, with: 0x73, 0x6B) // sch -> sk
        replace2(0x73, 0x68, with: 0x78)             // sh -> x
        replace2(0x63, 0x68, with: 0x78)             // ch -> x
        replace2(0x67, 0x68, with: 0)                // gh -> ""
        // ce/ci/cy -> se/si/sy and ge/gi/gy -> je/ji/jy (same length, in-place!)
        if bytes.count >= 2 {
            for idx in 0..<(bytes.count - 1) {
                let next = bytes[idx + 1]
                if next == 0x65 || next == 0x69 || next == 0x79 {
                    if bytes[idx] == 0x63 { bytes[idx] = 0x73 }      // c -> s
                    else if bytes[idx] == 0x67 { bytes[idx] = 0x6A } // g -> j
                }
            }
        }
        // Single-byte folds + vowel drop + dedupe in ONE final pass!
        var prev: UInt8 = 0
        for idx in 0..<bytes.count {
            var byte = bytes[idx]
            if byte == 0x63 || byte == 0x71 { byte = 0x6B }      // c, q -> k
            else if byte == 0x7A { byte = 0x73 }                 // z -> s
            else if byte == 0x76 { byte = 0x66 }                 // v -> f

            let mapped: UInt8
            if byte < 128 && vowelBytes[Int(byte)] {
                if idx == 0 {
                    mapped = 0x61 // 'a'
                } else {
                    continue
                }
            } else {
                mapped = byte
            }
            if mapped != prev {
                outBytes.append(mapped)
                prev = mapped
            }
        }
    }

    /// Accent-folded + interchangeable English spelling normalization
    /// ("Stacy"/"Stacey", "Katherine"/"Catherine", "Geoff"/"Jeff", "Zofie"/"Žofie").
    private static func spellingFoldBytes(_ letters: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        var work: [UInt8] = []
        spellingFoldBytes(letters, into: &out, work: &work)
        return out
    }

    private static func spellingFoldBytes(_ letters: [UInt8], into out: inout [UInt8], work bytes: inout [UInt8]) {
        out.removeAll(keepingCapacity: true)
        guard !letters.isEmpty else { return }
        bytes.removeAll(keepingCapacity: true)
        bytes.append(contentsOf: letters)

        let n = bytes.count
        if n > 3 {
            let last = bytes[n - 1], prev = bytes[n - 2]
            if (prev == 0x65 && last == 0x79) || (prev == 0x69 && last == 0x65) { // ey, ie -> y
                bytes.removeLast()
                bytes[n - 2] = 0x79
            }
        }
        // Fold ph -> f, ck -> k, leading k -> c, and collapse doubled letters in one pass.
        var prevOut: UInt8 = 0
        var i = 0
        let count = bytes.count
        while i < count {
            var b: UInt8
            if i + 1 < count && bytes[i] == 0x70 && bytes[i + 1] == 0x68 {
                b = 0x66; i += 2
            } else if i + 1 < count && bytes[i] == 0x63 && bytes[i + 1] == 0x6B {
                b = 0x6B; i += 2
            } else {
                b = bytes[i]; i += 1
            }
            if out.isEmpty && b == 0x6B { b = 0x63 }
            if b != prevOut {
                out.append(b)
                prevOut = b
            }
        }
    }

    private static func asciiLettersBytes(_ text: String) -> [UInt8] {
        var allASCII = true
        for b in text.utf8 where b >= 0x80 {
            allASCII = false
            break
        }
        if allASCII {
            var out: [UInt8] = []
            out.reserveCapacity(text.utf8.count)
            for b in text.utf8 {
                if b >= 0x41 && b <= 0x5A {
                    out.append(b + 32)
                } else if (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) {
                    out.append(b)
                }
            }
            return out
        }
        let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: posixLocale)
        var out: [UInt8] = []
        out.reserveCapacity(folded.utf8.count)
        for b in folded.utf8 {
            if b >= 0x41 && b <= 0x5A {
                out.append(b + 32)
            } else if (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) {
                out.append(b)
            }
        }
        return out
    }

    static func asciiLetters(_ text: String) -> String {
        String(decoding: asciiLettersBytes(text), as: UTF8.self)
    }

    private static func damerauLevenshteinBytes(
        _ s: [UInt8],
        _ t: [UInt8],
        maxAllowed: Int,
        rows: inout DPRows
    ) -> Int {
        let m = s.count
        let n = t.count
        if m == 0 { return n }
        if n == 0 { return m }
        if abs(m - n) > maxAllowed { return abs(m - n) }

        // Banded DP: callers only distinguish distances up to maxAllowed,
        // so compute a diagonal band of half-width maxAllowed + 1 (covers
        // the transposition reach into prev2). Zero heap allocations once
        // rows are sized.
        let band = maxAllowed + 1
        let inf = m + n + 5
        rows.ensure(count: n + 1)

        for j in 0...n {
            rows.prev2[j] = inf
            rows.prev1[j] = j <= band ? j : inf
            rows.curr[j] = inf
        }

        for i in 1...m {
            let jLow = max(1, i - band)
            let jHigh = min(n, i + band)
            if jLow > 1 { rows.curr[jLow - 1] = inf }
            rows.curr[0] = i
            let si = s[i - 1]
            let siPrev: UInt8 = i > 1 ? s[i - 2] : 0
            for j in jLow...jHigh {
                let tj = t[j - 1]
                let cost = si == tj ? 0 : 1
                var best = min(rows.prev1[j] + 1, rows.curr[j - 1] + 1, rows.prev1[j - 1] + cost)
                if i > 1 && j > 1 && si == t[j - 2] && siPrev == tj {
                    let trans = rows.prev2[j - 2] + 1
                    if trans < best { best = trans }
                }
                rows.curr[j] = best
            }
            swap(&rows.prev2, &rows.prev1)
            swap(&rows.prev1, &rows.curr)
        }
        let result = rows.prev1[n]
        return result >= inf / 2 ? maxAllowed + 1 : result
    }

    static func damerauLevenshtein(_ a: String, _ b: String) -> Int {
        // Fast pure-ASCII UTF-8 byte path (3 flat rows, zero nested [[Int]] allocations).
        let aUTF8 = a.utf8
        let bUTF8 = b.utf8
        var asciiOnly = true
        for byte in aUTF8 where byte >= 0x80 { asciiOnly = false; break }
        if asciiOnly {
            for byte in bUTF8 where byte >= 0x80 { asciiOnly = false; break }
        }
        if asciiOnly {
            var rows = DPRows()
            return damerauLevenshteinBytes(
                Array(aUTF8),
                Array(bUTF8),
                maxAllowed: maxEdits + 1,
                rows: &rows
            )
        }

        let s = Array(a)
        let t = Array(b)
        let m = s.count
        let n = t.count
        if m == 0 { return n }
        if n == 0 { return m }
        if abs(m - n) > maxEdits + 1 { return abs(m - n) }

        var prev2 = [Int](repeating: 0, count: n + 1)
        var prev1 = [Int](repeating: 0, count: n + 1)
        var curr = [Int](repeating: 0, count: n + 1)
        for j in 0...n { prev1[j] = j }

        for i in 1...m {
            curr[0] = i
            for j in 1...n {
                let cost = s[i - 1] == t[j - 1] ? 0 : 1
                var best = min(prev1[j] + 1, curr[j - 1] + 1, prev1[j - 1] + cost)
                if i > 1 && j > 1 && s[i - 1] == t[j - 2] && s[i - 2] == t[j - 1] {
                    let trans = prev2[j - 2] + 1
                    if trans < best { best = trans }
                }
                curr[j] = best
            }
            swap(&prev2, &prev1)
            swap(&prev1, &curr)
        }
        return prev1[n]
    }

    // MARK: - Tokenization

    @inline(__always)
    private static func isASCIIAlpha(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
    }

    @inline(__always)
    private static func isASCIIAlphaNum(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || isASCIIAlpha(b)
    }

    private static func startsWithWWW(_ raw: Substring) -> Bool {
        let bytes = raw.utf8
        guard bytes.count >= 5 else { return false }
        var it = bytes.makeIterator()
        guard let b0 = it.next(), (b0 == 0x77 || b0 == 0x57),
              let b1 = it.next(), (b1 == 0x77 || b1 == 0x57),
              let b2 = it.next(), (b2 == 0x77 || b2 == 0x57),
              let b3 = it.next(), b3 == 0x2E
        else { return false }
        return true
    }

    private static func hasDottedDomainOrFilename(_ core: String) -> Bool {
        let bytes = Array(core.utf8)
        guard bytes.count >= 3 else { return false }
        for i in 1..<(bytes.count - 1) where bytes[i] == 0x2E {
            if isASCIIAlphaNum(bytes[i - 1]) && isASCIIAlpha(bytes[i + 1]) {
                return true
            }
        }
        return false
    }

    private static func tokenize(_ text: String, hasHyphenatedTerm: Bool) -> [WordToken] {
        var remainingTicks = 0
        for b in text.utf8 where b == 0x60 {
            remainingTicks += 1
        }

        var tokens: [WordToken] = []
        var idx = text.startIndex
        var nextStartsSentence = true
        var inBacktick = false

        while idx < text.endIndex {
            while idx < text.endIndex, text[idx].isWhitespace {
                if text[idx] == "\n" || text[idx] == "\r" {
                    nextStartsSentence = true
                }
                idx = text.index(after: idx)
            }
            guard idx < text.endIndex else { break }

            let start = idx
            while idx < text.endIndex, !text[idx].isWhitespace {
                idx = text.index(after: idx)
            }
            let rawRange = start..<idx
            let raw = text[rawRange]

            var tickCount = 0
            if remainingTicks > 0 {
                for b in raw.utf8 where b == 0x60 {
                    tickCount += 1
                }
            }
            let tokenInBacktick: Bool
            if inBacktick {
                tokenInBacktick = true
                if tickCount % 2 == 1 {
                    inBacktick = false
                }
            } else if tickCount >= 2 {
                tokenInBacktick = true
                if tickCount % 2 == 1 && remainingTicks > tickCount {
                    inBacktick = true
                }
            } else if tickCount == 1 && remainingTicks >= 2 {
                // Only enter backtick protection when a closing partner exists later.
                tokenInBacktick = true
                inBacktick = true
            } else {
                tokenInBacktick = false
            }
            remainingTicks -= tickCount

            let (coreRange, core, poss, hasLeadingPunct, hasTrailingPunct, endsSentence) = parseWordBounds(in: text, rawRange: rawRange)
            let isProtected = tokenInBacktick
                || raw.contains("://")
                || startsWithWWW(raw)
                || raw.contains("@")
                || raw.contains("/")
                || raw.hasPrefix("--")
                || raw.contains("_")
                || hasDottedDomainOrFilename(core)
                || (!hasHyphenatedTerm && core.utf8.contains(0x2D))

            let cleanBytes = asciiLettersBytes(core)
            let isCap = core.first?.isUppercase == true

            tokens.append(WordToken(
                range: coreRange,
                core: core,
                possessive: poss,
                lettersBytes: cleanBytes,
                isCapitalized: isCap,
                startsSentence: nextStartsSentence,
                hasLeadingPunct: hasLeadingPunct,
                hasTrailingPunct: hasTrailingPunct,
                isProtected: isProtected
            ))
            nextStartsSentence = endsSentence
        }
        return tokens
    }

    private static func parseWordBounds(
        in text: String,
        rawRange: Range<String.Index>
    ) -> (Range<String.Index>, String, String, Bool, Bool, Bool) {
        var start = rawRange.lowerBound
        var end = rawRange.upperBound
        while start < end, leadChars.contains(text[start]) {
            start = text.index(after: start)
        }
        let hasLeadingPunct = start > rawRange.lowerBound
        var endsSentence = false
        while end > start {
            let prev = text.index(before: end)
            let ch = text[prev]
            if trailChars.contains(ch) {
                if sentenceEnders.contains(ch) { endsSentence = true }
                end = prev
            } else {
                break
            }
        }
        let hasTrailingPunct = end < rawRange.upperBound

        let coreWithPoss = String(text[start..<end])
        for suffix in ["'s", "’s"] where coreWithPoss.count > 2 && coreWithPoss.hasSuffix(suffix) {
            return (start..<end, String(coreWithPoss.dropLast(2)), suffix, hasLeadingPunct, hasTrailingPunct, endsSentence)
        }
        return (start..<end, coreWithPoss, "", hasLeadingPunct, hasTrailingPunct, endsSentence)
    }
}
