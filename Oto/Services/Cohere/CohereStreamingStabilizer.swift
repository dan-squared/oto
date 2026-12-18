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
    /// Most recent hypothesis words.
    private var latestWords: [String] = []

    nonisolated init() {}

    /// Feeds the latest decoded text for the active uncommitted audio window
    /// and returns a `SpeechPartialUpdate` splitting confirmed committed text
    /// from the in-flight volatile tail.
    nonisolated mutating func ingest(windowText: String) -> SpeechPartialUpdate {
        let trimmed = windowText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return SpeechPartialUpdate(committedText: lockedPrefix, volatileText: "")
        }

        let words = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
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
        latestWords = words

        let windowCommitted = words.prefix(committedWordCount).joined(separator: " ")
        let windowVolatile = words.dropFirst(committedWordCount).joined(separator: " ")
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
        latestWords = []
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
        latestWords = []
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
        word.lowercased()
            .trimmingCharacters(in: .punctuationCharacters)
    }

    nonisolated static func joinSegments(_ a: String, _ b: String) -> String {
        let lhs = a.trimmingCharacters(in: .whitespacesAndNewlines)
        let rhs = b.trimmingCharacters(in: .whitespacesAndNewlines)
        if lhs.isEmpty { return rhs }
        if rhs.isEmpty { return lhs }
        return lhs + " " + rhs
    }

    /// Joins a pause-committed prefix with a final tail, removing a 1–6 word
    /// exact normalized overlap at the seam if one occurs.
    nonisolated static func stitch(prefix: String, suffix: String) -> String {
        let lhs = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        let rhs = suffix.trimmingCharacters(in: .whitespacesAndNewlines)
        if lhs.isEmpty { return rhs }
        if rhs.isEmpty { return lhs }

        let pWords = lhs.split(whereSeparator: \.isWhitespace).map(String.init)
        let sWords = rhs.split(whereSeparator: \.isWhitespace).map(String.init)
        let maxOverlap = min(6, min(pWords.count, sWords.count))
        var overlap = 0
        if maxOverlap > 0 {
            for k in stride(from: maxOverlap, through: 1, by: -1) {
                let pSlice = pWords.suffix(k).map(normalizeWord)
                let sSlice = sWords.prefix(k).map(normalizeWord)
                if pSlice == sSlice {
                    overlap = k
                    break
                }
            }
        }
        if overlap > 0 {
            let tail = sWords.dropFirst(overlap).joined(separator: " ")
            return tail.isEmpty ? lhs : lhs + " " + tail
        }
        return lhs + " " + rhs
    }
}
