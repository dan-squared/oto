//
//  CohereStreamingStabilizer.swift
//  Oto
//
//  Pure LocalAgreement-2 word-prefix stabilizer and chunk-seam stitcher for
//  incremental Cohere Transcribe 2 Nano streaming. Keeps committed words rock-
//  steady while allowing trailing unconfirmed words to render softly blurred
//  until confirmed by the next pass.
//

import Foundation

nonisolated struct CohereStreamingStabilizer: Sendable {
    /// Text already locked from earlier pause-committed windows (>24 s sessions).
    private(set) var lockedPrefix: String = ""
    /// Committed word count inside the active uncommitted audio window.
    private(set) var committedWordCount: Int = 0
    /// Previous decode hypothesis words for LocalAgreement-2 comparison.
    private var previousWords: [String] = []

    nonisolated init() {}

    /// Feeds the latest decoded text for the active uncommitted audio window
    /// and returns a `SpeechPartialUpdate` splitting confirmed committed text
    /// from the in-flight volatile tail.
    nonisolated mutating func ingest(windowText: String) -> SpeechPartialUpdate {
        let trimmed = windowText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return SpeechPartialUpdate(committedText: lockedPrefix, volatileText: "")
        }

        let words = Self.tokenize(trimmed)
        guard !words.isEmpty else {
            return SpeechPartialUpdate(committedText: lockedPrefix, volatileText: "")
        }

        // LocalAgreement-2: longest prefix of normalized words agreeing between
        // consecutive passes. Keep at least 1 trailing word volatile while still
        // speaking unless the hypothesis is identical and long enough to stabilize.
        let agreed = Self.longestAgreedPrefixCount(previous: previousWords, current: words)
        let maxAutoCommit = max(0, words.count - 1)
        let candidateCommit = min(agreed, maxAutoCommit)

        // Advance committed count monotonically unless the recognizer revised
        // earlier words (shrunk below committedWordCount).
        if candidateCommit > committedWordCount {
            committedWordCount = candidateCommit
        } else if words.count < committedWordCount {
            committedWordCount = max(0, min(agreed, maxAutoCommit))
        }

        previousWords = words

        let windowCommitted = Self.joinTokens(words.prefix(committedWordCount))
        let windowVolatile = Self.joinTokens(words.dropFirst(committedWordCount))
        let fullCommitted = Self.joinSegments(lockedPrefix, windowCommitted)
        return SpeechPartialUpdate(committedText: fullCommitted, volatileText: windowVolatile)
    }

    /// Locks the current window's decoded text into `lockedPrefix` when the
    /// streaming collector advances past a pause boundary in a long dictation.
    nonisolated mutating func commitWindow(text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            lockedPrefix = Self.joinSegments(lockedPrefix, trimmed)
        }
        committedWordCount = 0
        previousWords = []
    }

    /// Combines any pause-committed prefix with the authoritative final tail
    /// decoded on release, deduplicating overlapping words at the seam if any.
    nonisolated func finalize(tailText: String) -> String {
        Self.stitch(prefix: lockedPrefix, suffix: tailText)
    }

    nonisolated mutating func reset() {
        lockedPrefix = ""
        committedWordCount = 0
        previousWords = []
    }

    // MARK: - Pure helpers

    nonisolated static func longestAgreedPrefixCount(
        previous: [String],
        current: [String]
    ) -> Int {
        let limit = min(previous.count, current.count)
        var count = 0
        while count < limit {
            if normalizeWord(previous[count]) == normalizeWord(current[count]) {
                count += 1
            } else {
                break
            }
        }
        return count
    }

    nonisolated static func normalizeWord(_ word: String) -> String {
        let lower = word.lowercased()
        let trimmed = lower.trimmingCharacters(in: .punctuationCharacters)
        return trimmed.isEmpty ? lower : trimmed
    }

    /// True for characters whose scripts write without spaces (Han,
    /// Hiragana, Katakana, halfwidth Katakana, Thai, Lao, Khmer, Myanmar,
    /// CJK symbols/punctuation, fullwidth forms). Korean uses spaces and is excluded.
    nonisolated static func isSpaceless(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first else { return false }
        let v = scalar.value
        return (0x0E00...0x0E7F).contains(v)    // Thai
            || (0x0E80...0x0EFF).contains(v)    // Lao
            || (0x1000...0x109F).contains(v)    // Myanmar
            || (0x1780...0x17FF).contains(v)    // Khmer
            || (0x3000...0x303F).contains(v)    // CJK Symbols & Punctuation (、。「」 etc.)
            || (0x3040...0x30FF).contains(v)    // Hiragana + Katakana
            || (0x3400...0x4DBF).contains(v)    // Han extension A
            || (0x4E00...0x9FFF).contains(v)    // Han
            || (0xF900...0xFAFF).contains(v)    // Han compatibility
            || (0xFF01...0xFF60).contains(v)    // Fullwidth ASCII & punctuation (！？， etc.)
            || (0xFF61...0xFF9F).contains(v)    // Halfwidth Katakana
            || (0x20000...0x323AF).contains(v)  // Han Extensions B–I
    }

    /// Whitespace-split for spaced scripts; each spaceless character is
    /// its own token so LocalAgreement can advance per character instead
    /// of treating a whole CJK utterance as one uncommittable "word".
    nonisolated static func tokenize(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        for ch in text {
            if ch.isWhitespace {
                if !current.isEmpty { tokens.append(current); current = "" }
            } else if isSpaceless(ch) {
                if !current.isEmpty { tokens.append(current); current = "" }
                tokens.append(String(ch))
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    /// Joins tokens, inserting a space only between two spaced tokens
    /// (never around spaceless characters — that corrupts CJK text).
    nonisolated static func joinTokens<S: Sequence>(_ tokens: S) -> String where S.Element == String {
        var out = ""
        var previousSpaceless = true
        for token in tokens {
            let spaceless = token.first.map(isSpaceless) ?? true
            if !out.isEmpty, !previousSpaceless, !spaceless {
                out += " "
            }
            out += token
            previousSpaceless = spaceless
        }
        return out
    }

    nonisolated static func joinSegments(_ a: String, _ b: String) -> String {
        let lhs = a.trimmingCharacters(in: .whitespacesAndNewlines)
        let rhs = b.trimmingCharacters(in: .whitespacesAndNewlines)
        if lhs.isEmpty { return rhs }
        if rhs.isEmpty { return lhs }
        let needsSpace = !(lhs.last.map(isSpaceless) ?? false || rhs.first.map(isSpaceless) ?? false)
        return needsSpace ? lhs + " " + rhs : lhs + rhs
    }

    /// Joins a pause-committed prefix with a final tail, removing a 1–6 word
    /// exact normalized overlap at the seam if one occurs.
    nonisolated static func stitch(prefix: String, suffix: String) -> String {
        let lhs = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        let rhs = suffix.trimmingCharacters(in: .whitespacesAndNewlines)
        if lhs.isEmpty { return rhs }
        if rhs.isEmpty { return lhs }

        let pWords = tokenize(lhs)
        let sWords = tokenize(rhs)
        let maxOverlap = min(6, min(pWords.count, sWords.count))
        var overlap = 0
        if maxOverlap > 0 {
            for k in stride(from: maxOverlap, through: 1, by: -1) {
                if k == 1,
                   let token = sWords.first,
                   token.count == 1,
                   let ch = token.first,
                   isSpaceless(ch)
                {
                    // Never strip a 1-character spaceless overlap across a pause
                    // seam (e.g. "食べた" + "たのしかった"); require >=2 chars.
                    continue
                }
                let pSlice = pWords.suffix(k).map(normalizeWord)
                let sSlice = sWords.prefix(k).map(normalizeWord)
                if pSlice == sSlice {
                    overlap = k
                    break
                }
            }
        }
        if overlap > 0 {
            let tail = joinTokens(sWords.dropFirst(overlap))
            return tail.isEmpty ? lhs : joinSegments(lhs, tail)
        }
        return joinSegments(lhs, rhs)
    }
}
