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

nonisolated enum SoundAlikeVocabulary: Sendable {
    private static let maxEdits = 2
    private static let minSoundCompoundLetters = 6
    private static let minLowercaseCompoundLetters = 6
    private static let maxSpan = 3

    private struct Term: Sendable {
        let written: String
        let letters: String
        let folded: String
        let soundKey: String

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
            return Term(
                written: text,
                letters: clean,
                folded: spellingFold(clean),
                soundKey: SoundAlikeVocabulary.soundKey(clean)
            )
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

    static func apply(
        terms: [String],
        to text: String,
        locale: Locale? = nil
    ) -> String {
        guard !text.isEmpty, !terms.isEmpty else { return text }
        let lang = locale?.language.languageCode?.identifier.lowercased() ?? "en"
        let isEnglish = lang.isEmpty || lang == "en"

        let listed = Set(terms.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
        let names = deduplicate(terms.compactMap(Term.name))
        let compounds = deduplicate(terms.compactMap(Term.compound))
        guard !names.isEmpty || !compounds.isEmpty else { return text }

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
                compounds: compounds,
                listed: listed,
                isEnglish: isEnglish
            ) ?? matchName(
                words: words,
                at: index,
                names: names,
                listed: listed,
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
        names: [Term],
        listed: Set<String>,
        isEnglish: Bool
    ) -> String? {
        let word = words[index]
        guard !word.isProtected,
              word.isCapitalized,
              !word.startsSentence,
              word.letters.count >= 3,
              !listed.contains(word.core.lowercased())
        else { return nil }

        // Avoid rewriting titles like "A Study in Scarlet" where adjacent words are capitalized.
        if index > 0, words[index - 1].isCapitalized, !words[index - 1].startsSentence {
            return nil
        }

        let wordFolded = spellingFold(word.letters)
        let exactFoldMatches = names.filter { $0.folded == wordFolded }
        if exactFoldMatches.count == 1 {
            return exactFoldMatches[0].written
        }
        if exactFoldMatches.count > 1 {
            return nil
        }

        guard isEnglish else { return nil }
        let key = soundKey(word.letters)
        guard key.count >= 2 else { return nil }

        var bestTerm: String?
        var bestDist = Int.max
        var tie = false

        for term in names {
            guard term.soundKey == key else { continue }
            let dist = damerauLevenshtein(word.letters, term.letters)
            guard dist > 0, dist <= maxEdits else { continue }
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
        compounds: [Term],
        listed: Set<String>,
        isEnglish: Bool
    ) -> (String, Int)? {
        guard !compounds.isEmpty else { return nil }
        let maxTry = min(maxSpan, words.count - index)
        guard maxTry >= 2 else { return nil }

        for span in stride(from: maxTry, through: 2, by: -1) {
            let slice = words[index..<(index + span)]
            if slice.contains(where: { $0.isProtected || $0.letters.isEmpty }) { continue }
            // Don't cross sentence boundaries inside a compound.
            if slice.dropFirst().contains(where: \.startsSentence) { continue }
            // Don't join if an interior word already has possessive "'s".
            if slice.dropLast().contains(where: { !$0.possessive.isEmpty }) { continue }

            let joined = slice.map(\.letters).joined()
            guard joined.count >= 4 else { continue }

            let exact = compounds.filter { $0.letters == joined }
            if exact.count == 1 {
                return (exact[0].written, span)
            }
            if exact.count > 1 {
                continue
            }

            guard isEnglish, joined.count >= minSoundCompoundLetters else { continue }
            let joinedKey = soundKey(joined)
            guard joinedKey.count >= 3 else { continue }
            let foldedJoined = spellingFold(joined)
            let allowedEdits = joinedKey.count >= 4 ? (maxEdits + 1) : maxEdits

            var bestTerm: String?
            var bestDist = Int.max
            var tie = false
            for term in compounds where term.letters.count >= minSoundCompoundLetters {
                let rawDist = damerauLevenshtein(joined, term.letters)
                let foldedDist = damerauLevenshtein(foldedJoined, term.folded)
                let dist = min(rawDist, foldedDist)
                let soundMatches = term.soundKey == joinedKey
                let tightEditMatch = term.soundKey.first == joinedKey.first
                    && joined.count >= 7
                    && rawDist <= maxEdits
                guard soundMatches || tightEditMatch else { continue }
                let cap = soundMatches ? allowedEdits : maxEdits
                guard dist > 0, dist <= cap else { continue }
                if dist < bestDist {
                    bestDist = dist
                    bestTerm = term.written
                    tie = false
                } else if dist == bestDist, bestTerm != term.written {
                    tie = true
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
        var s = asciiLetters(raw)
        guard !s.isEmpty else { return "" }

        // Leading silent consonant clusters.
        for (prefix, replacement) in [
            ("kn", "n"), ("gn", "n"), ("pn", "n"), ("wr", "r"), ("ps", "s"), ("wh", "w"),
        ] where s.hasPrefix(prefix) {
            s = replacement + s.dropFirst(prefix.count)
            break
        }

        // Common English phonetic equivalents.
        let replacements: [(String, String)] = [
            ("tch", "ch"), ("dge", "j"), ("ph", "f"), ("ck", "k"),
            ("qu", "kw"), ("sch", "sk"), ("sh", "x"), ("ch", "x"),
            ("gh", ""), ("ce", "se"), ("ci", "si"), ("cy", "sy"),
            ("ge", "je"), ("gi", "ji"), ("gy", "jy"),
            ("c", "k"), ("q", "k"), ("z", "s"), ("v", "f"),
        ]
        for (from, to) in replacements {
            s = s.replacingOccurrences(of: from, with: to)
        }

        // Keep initial vowel marker, drop interior vowels, collapse doubled consonants.
        let chars = Array(s)
        let vowels: Set<Character> = ["a", "e", "i", "o", "u", "y"]
        var out = ""
        var prev: Character?
        for (idx, ch) in chars.enumerated() {
            let mapped: Character
            if vowels.contains(ch) {
                if idx == 0 {
                    mapped = "a"
                } else {
                    continue
                }
            } else {
                mapped = ch
            }
            if mapped != prev {
                out.append(mapped)
                prev = mapped
            }
        }
        return out
    }

    /// Accent-folded + interchangeable English spelling normalization
    /// ("Stacy"/"Stacey", "Katherine"/"Catherine", "Geoff"/"Jeff", "Zofie"/"Žofie").
    private static func spellingFold(_ letters: String) -> String {
        var s = letters
        if s.hasSuffix("ey") && s.count > 3 {
            s = String(s.dropLast(2)) + "y"
        } else if s.hasSuffix("ie") && s.count > 3 {
            s = String(s.dropLast(2)) + "y"
        }
        s = s.replacingOccurrences(of: "ph", with: "f")
        s = s.replacingOccurrences(of: "ck", with: "k")
        if s.hasPrefix("k") { s = "c" + s.dropFirst() }
        // Collapse doubled letters ("stacey" / "jeff" / "matt").
        var collapsed = ""
        var prev: Character?
        for ch in s {
            if ch != prev {
                collapsed.append(ch)
                prev = ch
            }
        }
        return collapsed
    }

    static func asciiLetters(_ text: String) -> String {
        let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        return folded.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.lowercased()
    }

    static func damerauLevenshtein(_ a: String, _ b: String) -> Int {
        let s = Array(a)
        let t = Array(b)
        let m = s.count
        let n = t.count
        if m == 0 { return n }
        if n == 0 { return m }
        if abs(m - n) > maxEdits + 1 { return abs(m - n) }

        var dp = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)
        for i in 0...m { dp[i][0] = i }
        for j in 0...n { dp[0][j] = j }

        for i in 1...m {
            for j in 1...n {
                let cost = s[i - 1] == t[j - 1] ? 0 : 1
                var best = min(dp[i - 1][j] + 1, dp[i][j - 1] + 1, dp[i - 1][j - 1] + cost)
                if i > 1 && j > 1 && s[i - 1] == t[j - 2] && s[i - 2] == t[j - 1] {
                    best = min(best, dp[i - 2][j - 2] + 1)
                }
                dp[i][j] = best
            }
        }
        return dp[m][n]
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
        let leadChars = Set<Character>(["(", "[", "{", "\"", "'", "“", "‘"])
        let trailChars = Set<Character>([",", ".", "?", "!", ";", ":", ")", "]", "}", "\"", "'", "”", "’"])
        let sentenceEnders = Set<Character>([".", "?", "!", ":"])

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
