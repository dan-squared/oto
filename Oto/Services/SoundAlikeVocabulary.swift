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
    private static let leadChars: Set<Character> = ["(", "[", "{", "\"", "'", "“", "‘"]
    private static let trailChars: Set<Character> = [",", ".", "?", "!", ";", ":", ")", "]", "}", "\"", "'", "”", "’"]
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
        let letters: String
        let folded: String
        let soundKey: String
        let soundFirstByte: UInt8

        static func name(_ raw: String) -> Term? {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.count >= 3,
                  text.allSatisfy(\.isLetter),
                  text.first?.isUppercase == true,
                  !(text.count > 1 && text.allSatisfy { !$0.isLowercase })
            else { return nil }
            return make(text, minLetters: 3)
        }

        static func compound(_ raw: String) -> Term? {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text.allSatisfy({ $0.isLetter || $0.isNumber }) else { return nil }
            let hasInnerUpper = text.dropFirst().contains(where: \.isUppercase) && text.contains(where: \.isLowercase)
            guard let built = make(text, minLetters: 4) else { return nil }
            if hasInnerUpper || built.letters.count >= minLowercaseCompoundLetters {
                return built
            }
            return nil
        }

        private static func make(_ text: String, minLetters: Int) -> Term? {
            let clean = asciiLetters(text)
            guard clean.count >= minLetters else { return nil }
            let key = SoundAlikeVocabulary.soundKeyFromASCII(clean)
            return Term(
                written: text,
                letters: clean,
                folded: spellingFold(clean),
                soundKey: key,
                soundFirstByte: key.utf8.first ?? 0
            )
        }
    }

    private struct VocabIndex: Sendable {
        let listed: Set<String>
        let hasNames: Bool
        let hasCompounds: Bool
        let namesByFolded: [String: [Term]]
        let namesBySoundKey: [String: [Term]]
        let compoundsByLetters: [String: [Term]]
        let compoundsBySoundKey: [String: [Term]]
        let compoundsBySoundFirst: [UInt8: [Term]]

        init(terms: [String]) {
            var listed = Set<String>()
            listed.reserveCapacity(terms.count)
            var seenNames = Set<String>()
            var seenCompounds = Set<String>()
            var namesByFolded: [String: [Term]] = [:]
            var namesBySoundKey: [String: [Term]] = [:]
            var compoundsByLetters: [String: [Term]] = [:]
            var compoundsBySoundKey: [String: [Term]] = [:]
            var compoundsBySoundFirst: [UInt8: [Term]] = [:]
            var hasNames = false
            var hasCompounds = false

            for raw in terms {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                listed.insert(trimmed.lowercased())

                if let term = Term.name(trimmed), seenNames.insert(term.written).inserted {
                    hasNames = true
                    namesByFolded[term.folded, default: []].append(term)
                    if term.soundKey.count >= 2 {
                        namesBySoundKey[term.soundKey, default: []].append(term)
                    }
                }
                if let term = Term.compound(trimmed), seenCompounds.insert(term.written).inserted {
                    hasCompounds = true
                    compoundsByLetters[term.letters, default: []].append(term)
                    if term.letters.utf8.count >= SoundAlikeVocabulary.minSoundCompoundLetters {
                        if term.soundKey.count >= 3 {
                            compoundsBySoundKey[term.soundKey, default: []].append(term)
                        }
                        if term.soundFirstByte != 0 {
                            compoundsBySoundFirst[term.soundFirstByte, default: []].append(term)
                        }
                    }
                }
            }

            self.listed = listed
            self.hasNames = hasNames
            self.hasCompounds = hasCompounds
            self.namesByFolded = namesByFolded
            self.namesBySoundKey = namesBySoundKey
            self.compoundsByLetters = compoundsByLetters
            self.compoundsBySoundKey = compoundsBySoundKey
            self.compoundsBySoundFirst = compoundsBySoundFirst
        }
    }

    private struct WordToken {
        let range: Range<String.Index>
        let raw: String
        let core: String
        let possessive: String
        let letters: String
        let isCapitalized: Bool
        let startsSentence: Bool
        let isProtected: Bool
    }

    /// Single-entry index cache keyed by the exact terms array: building
    /// VocabIndex folds + sound-keys every term, so dictations with an
    /// unchanged vocabulary reuse it instead of rebuilding per utterance.
    /// Array equality is the key (cheap vs. the per-term folding work).
    private static let indexCache = Mutex<(terms: [String], index: VocabIndex)?>(nil)

    private static func cachedVocabIndex(terms: [String]) -> VocabIndex {
        if let hit = indexCache.withLock({ $0 }), hit.terms == terms {
            return hit.index
        }
        let built = VocabIndex(terms: terms)
        indexCache.withLock { $0 = (terms, built) }
        return built
    }

    static func apply(
        terms: [String],
        to text: String,
        locale: Locale? = nil
    ) -> String {
        guard !text.isEmpty, !terms.isEmpty else { return text }
        let lang = locale?.language.languageCode?.identifier.lowercased() ?? "en"
        let isEnglish = lang.isEmpty || lang == "en"

        let vocab = cachedVocabIndex(terms: terms)
        guard vocab.hasNames || vocab.hasCompounds else { return text }

        let words = tokenize(text)
        guard !words.isEmpty else { return text }

        var output = ""
        output.reserveCapacity(text.count)
        var cursor = text.startIndex
        var index = 0

        while index < words.count {
            let match = matchCompound(
                words: words,
                at: index,
                vocab: vocab,
                isEnglish: isEnglish
            ) ?? matchName(
                words: words,
                at: index,
                vocab: vocab,
                isEnglish: isEnglish
            ).map { ($0, 1) }

            guard let (replacement, span) = match else {
                index += 1
                continue
            }

            let first = words[index]
            let last = words[index + span - 1]
            let existing = String(text[first.range.lowerBound..<last.range.upperBound])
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
        isEnglish: Bool
    ) -> String? {
        guard vocab.hasNames else { return nil }
        let word = words[index]
        guard !word.isProtected,
              word.isCapitalized,
              !word.startsSentence,
              word.letters.count >= 3,
              !vocab.listed.contains(word.core.lowercased())
        else { return nil }

        // Avoid rewriting titles like "A Study in Scarlet" where adjacent words are capitalized.
        if index > 0, words[index - 1].isCapitalized, !words[index - 1].startsSentence {
            return nil
        }

        let wordFolded = spellingFold(word.letters)
        if let exactFoldMatches = vocab.namesByFolded[wordFolded] {
            if exactFoldMatches.count == 1 {
                return exactFoldMatches[0].written
            }
            if exactFoldMatches.count > 1 {
                return nil
            }
        }

        guard isEnglish else { return nil }
        let key = soundKeyFromASCII(word.letters)
        guard key.count >= 2, let candidates = vocab.namesBySoundKey[key] else { return nil }

        var bestTerm: String?
        var bestDist = Int.max
        var tie = false

        for term in candidates {
            let dist = damerauLevenshtein(word.letters, term.letters)
            // dist == 0 with different raw letters means the FOLDED forms
            // match (spelling variants like Stacy/Stacey): exact-fold was
            // already handled above, so only accept it here when the raw
            // letters actually differ.
            guard dist <= maxEdits, dist > 0 || word.letters != term.letters else { continue }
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
        isEnglish: Bool
    ) -> (String, Int)? {
        guard vocab.hasCompounds else { return nil }
        let maxTry = min(maxSpan, words.count - index)
        guard maxTry >= 2 else { return nil }

        for span in stride(from: maxTry, through: 2, by: -1) {
            let slice = words[index..<(index + span)]
            if slice.contains(where: { $0.isProtected || $0.letters.isEmpty }) { continue }
            // Don't cross sentence boundaries inside a compound.
            if slice.dropFirst().contains(where: \.startsSentence) { continue }
            // Don't join if an interior word already has possessive "'s".
            if slice.dropLast().contains(where: { !$0.possessive.isEmpty }) { continue }

            var joined = ""
            for token in slice { joined.append(token.letters) }
            guard joined.utf8.count >= 4 else { continue }

            if let exact = vocab.compoundsByLetters[joined] {
                if exact.count == 1 {
                    return (exact[0].written, span)
                }
                if exact.count > 1 {
                    continue
                }
            }

            guard isEnglish, joined.utf8.count >= minSoundCompoundLetters else { continue }
            let joinedKey = soundKeyFromASCII(joined)
            guard joinedKey.utf8.count >= 3, let firstByte = joinedKey.utf8.first else { continue }
            let allowedEdits = joinedKey.utf8.count >= 4 ? (maxEdits + 1) : maxEdits

            let soundCandidates = vocab.compoundsBySoundKey[joinedKey]
            let firstCandidates = joined.utf8.count >= 7 ? vocab.compoundsBySoundFirst[firstByte] : nil
            guard soundCandidates != nil || firstCandidates != nil else { continue }

            let foldedJoined = spellingFold(joined)
            var bestTerm: String?
            var bestDist = Int.max
            var tie = false

            @inline(__always)
            func consider(_ term: Term, soundMatches: Bool) {
                let cap = soundMatches ? allowedEdits : maxEdits
                // Fast length-difference bound before DP (triangle inequality).
                let rawLenDiff = abs(joined.utf8.count - term.letters.utf8.count)
                let foldedLenDiff = abs(foldedJoined.utf8.count - term.folded.utf8.count)
                if !soundMatches && rawLenDiff > maxEdits { return }
                if min(rawLenDiff, foldedLenDiff) > cap { return }

                let rawDist = damerauLevenshtein(joined, term.letters)
                if !soundMatches && rawDist > maxEdits { return }
                let foldedDist = damerauLevenshtein(foldedJoined, term.folded)
                let dist = min(rawDist, foldedDist)
                // dist == 0 via folded equality with DIFFERENT raw letters
                // is a genuine spelling-variant compound match (the old
                // blanket `dist > 0` rejected exactly those); raw-identical
                // was already handled by compoundsByLetters above.
                guard dist <= cap, dist > 0 || joined != term.letters else { return }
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
            if let firstCandidates {
                for term in firstCandidates where term.soundKey != joinedKey {
                    consider(term, soundMatches: false)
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
        soundKeyFromASCII(asciiLetters(raw))
    }

    private static let leadingClusterReplacements: [(String, String)] = [
        ("kn", "n"), ("gn", "n"), ("pn", "n"), ("wr", "r"), ("ps", "s"), ("wh", "w"),
    ]

    private static let phoneticReplacements: [(String, String)] = [
        ("tch", "ch"), ("dge", "j"), ("ph", "f"), ("ck", "k"),
        ("qu", "kw"), ("sch", "sk"), ("sh", "x"), ("ch", "x"),
        ("gh", ""), ("ce", "se"), ("ci", "si"), ("cy", "sy"),
        ("ge", "je"), ("gi", "ji"), ("gy", "jy"),
        ("c", "k"), ("q", "k"), ("z", "s"), ("v", "f"),
    ]

    private static func soundKeyFromASCII(_ clean: String) -> String {
        var bytes = Array(clean.utf8)
        guard !bytes.isEmpty else { return "" }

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
        // exact ordering of `phoneticReplacements` without allocations.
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

        // Exact same sequence as the original `phoneticReplacements`:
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
        for idx in 0..<bytes.count where idx + 1 < bytes.count {
            let next = bytes[idx + 1]
            if next == 0x65 || next == 0x69 || next == 0x79 {
                if bytes[idx] == 0x63 { bytes[idx] = 0x73 }      // c -> s
                else if bytes[idx] == 0x67 { bytes[idx] = 0x6A } // g -> j
            }
        }
        // Single-byte folds + vowel drop + dedupe in ONE final pass!
        var outBytes: [UInt8] = []
        outBytes.reserveCapacity(bytes.count)
        var prev: UInt8 = 0
        for (idx, rawByte) in bytes.enumerated() {
            var byte = rawByte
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
        return String(decoding: outBytes, as: UTF8.self)
    }

    /// Accent-folded + interchangeable English spelling normalization
    /// ("Stacy"/"Stacey", "Katherine"/"Catherine", "Geoff"/"Jeff", "Zofie"/"Žofie").
    private static func spellingFold(_ letters: String) -> String {
        var bytes = Array(letters.utf8)
        let n = bytes.count
        if n > 3 {
            let last = bytes[n - 1], prev = bytes[n - 2]
            if (prev == 0x65 && last == 0x79) || (prev == 0x69 && last == 0x65) { // ey, ie -> y
                bytes.removeLast()
                bytes[n - 2] = 0x79
            }
        }
        // Fold ph -> f, ck -> k, leading k -> c, and collapse doubled letters in one pass.
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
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
        return String(decoding: out, as: UTF8.self)
    }

    static func asciiLetters(_ text: String) -> String {
        // Fast pure-ASCII path (avoids ICU folding + Locale overhead on 99%+ of words).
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
            return String(decoding: out, as: UTF8.self)
        }
        let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: posixLocale)
        return folded.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.lowercased()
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
            let m = aUTF8.count
            let n = bUTF8.count
            if m == 0 { return n }
            if n == 0 { return m }
            if abs(m - n) > maxEdits + 1 { return abs(m - n) }

            // Banded DP: callers only distinguish distances up to
            // maxEdits+1 (3), so compute a diagonal band of half-width
            // maxEdits+2 (the +1 covers the transposition reach into
            // prev2). Cells outside the band stay at INF; a result at INF
            // means "greater than any cap callers probe", reported as the
            // length difference like the far-apart fast path above.
            // Distances ≤ maxEdits+1 are exact (pinned by unit test
            // against a naive full-matrix reference).
            let s = Array(aUTF8)
            let t = Array(bUTF8)
            let band = maxEdits + 2
            let inf = m + n + 5
            var prev2 = [Int](repeating: inf, count: n + 1)
            var prev1 = [Int](repeating: inf, count: n + 1)
            var curr = [Int](repeating: inf, count: n + 1)
            for j in 0...min(n, band) { prev1[j] = j }

            for i in 1...m {
                let jLow = max(1, i - band)
                let jHigh = min(n, i + band)
                if jLow > 1 { curr[jLow - 1] = inf }
                curr[0] = i
                let si = s[i - 1]
                let siPrev: UInt8 = i > 1 ? s[i - 2] : 0
                for j in jLow...jHigh {
                    let tj = t[j - 1]
                    let cost = si == tj ? 0 : 1
                    var best = min(prev1[j] + 1, curr[j - 1] + 1, prev1[j - 1] + cost)
                    if i > 1 && j > 1 && si == t[j - 2] && siPrev == tj {
                        let trans = prev2[j - 2] + 1
                        if trans < best { best = trans }
                    }
                    curr[j] = best
                }
                swap(&prev2, &prev1)
                swap(&prev1, &curr)
            }
            let result = prev1[n]
            return result >= inf / 2 ? maxEdits + 2 : result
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

    private static func deduplicate(_ terms: [Term]) -> [Term] {
        var seen = Set<String>()
        var result: [Term] = []
        for term in terms {
            if seen.insert(term.written).inserted {
                result.append(term)
            }
        }
        return result
    }

    private static func tokenize(_ text: String) -> [WordToken] {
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
            let raw = String(text[rawRange])

            let tickCount = raw.filter { $0 == "`" }.count
            let tokenInBacktick = inBacktick || tickCount > 0
            if tickCount % 2 == 1 {
                inBacktick.toggle()
            }

            let isProtected = tokenInBacktick
                || raw.contains("://")
                || raw.contains("@")
                || raw.contains("/")
                || raw.hasPrefix("--")
                || raw.contains("_")

            let (coreRange, core, poss, endsSentence) = parseWordBounds(in: text, rawRange: rawRange)
            let cleanLetters = asciiLetters(core)
            let isCap = core.first?.isUppercase == true

            tokens.append(WordToken(
                range: coreRange,
                raw: raw,
                core: core,
                possessive: poss,
                letters: cleanLetters,
                isCapitalized: isCap,
                startsSentence: nextStartsSentence,
                isProtected: isProtected
            ))
            nextStartsSentence = endsSentence
        }
        return tokens
    }

    private static func parseWordBounds(
        in text: String,
        rawRange: Range<String.Index>
    ) -> (Range<String.Index>, String, String, Bool) {
        var start = rawRange.lowerBound
        var end = rawRange.upperBound
        while start < end, leadChars.contains(text[start]) {
            start = text.index(after: start)
        }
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

        let coreWithPoss = String(text[start..<end])
        for suffix in ["'s", "’s"] where coreWithPoss.count > 2 && coreWithPoss.hasSuffix(suffix) {
            return (start..<end, String(coreWithPoss.dropLast(2)), suffix, endsSentence)
        }
        return (start..<end, coreWithPoss, "", endsSentence)
    }
}
