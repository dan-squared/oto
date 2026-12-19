//
//  StreamingTranscript.swift
//  Oto
//
//  Value types and settings for real-time streaming transcription.
//  `SpeechPartialUpdate` crosses the SpeechServing -> DictationCoordinator seam;
//  `LiveTranscriptSnapshot` crosses DictationCoordinator -> FlowBarController.
//  Partials are display-only and never reach HistoryStore or recovery.
//

import Foundation

/// Raw incremental update emitted by a speech engine while recording.
nonisolated struct SpeechPartialUpdate: Equatable, Sendable {
    let committedText: String
    let volatileText: String

    nonisolated init(committedText: String, volatileText: String) {
        self.committedText = committedText
        self.volatileText = volatileText
    }

    nonisolated static func == (lhs: SpeechPartialUpdate, rhs: SpeechPartialUpdate) -> Bool {
        lhs.committedText == rhs.committedText && lhs.volatileText == rhs.volatileText
    }

    nonisolated var isEmpty: Bool {
        committedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && volatileText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// Cleaned, session-scoped live transcript published by `DictationCoordinator`
/// to the Flow Bar while recording.
nonisolated struct LiveTranscriptSnapshot: Equatable, Sendable {
    let sessionID: UUID
    let committedText: String
    let volatileText: String
    let sequence: UInt64

    nonisolated init(
        sessionID: UUID,
        committedText: String,
        volatileText: String,
        sequence: UInt64
    ) {
        self.sessionID = sessionID
        self.committedText = committedText
        self.volatileText = volatileText
        self.sequence = sequence
    }

    nonisolated static func == (lhs: LiveTranscriptSnapshot, rhs: LiveTranscriptSnapshot) -> Bool {
        lhs.sessionID == rhs.sessionID
            && lhs.committedText == rhs.committedText
            && lhs.volatileText == rhs.volatileText
            && lhs.sequence == rhs.sequence
    }

    nonisolated var isEmpty: Bool {
        committedText.isEmpty && volatileText.isEmpty
    }

    /// Combined display string with single-space separation between committed
    /// and volatile spans when both are non-empty.
    nonisolated var combinedText: String {
        if committedText.isEmpty { return volatileText }
        if volatileText.isEmpty { return committedText }
        if committedText.hasSuffix("\n") || volatileText.hasPrefix("\n")
            || volatileText.first.map({ ",.;:!?".contains($0) }) == true
            || committedText.last.map(CohereStreamingStabilizer.isSpaceless) == true
            || volatileText.first.map(CohereStreamingStabilizer.isSpaceless) == true
        {
            return committedText + volatileText
        }
        return committedText + " " + volatileText
    }
}

/// User preference for real-time streaming in the Flow Bar.
nonisolated enum LiveStreamingSettings: Sendable {
    nonisolated static let enabledKey = "app.Oto.liveStreamingEnabled"

    nonisolated static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: enabledKey) != nil else { return true }
        return defaults.bool(forKey: enabledKey)
    }

    nonisolated static func setEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: enabledKey)
    }
}

/// Display-only monotonic frontier stabilizer for live preview captions.
///
/// Suppresses speculative single-frame ASR guesses (e.g. `"WordPress"` -> `"words"`
/// and bare trailing hesitation fillers) while guaranteeing strict display
/// monotonicity so words NEVER blink in and out:
/// - `committedText` always displays immediately.
/// - New volatile words enter once locally confirmed (agreed across 2 partials
///   at that word position, or 2+ words behind the live frontier, or after a
///   300 ms quiet pause).
/// - Once shown, an earlier in-place word edit NEVER erases subsequent words.
/// - Genuine multi-word shrinks (e.g. self-correction reversals) require 2
///   consecutive shorter partials or quiet settle so 1-frame ASR dips never
///   wipe the caption.
/// - Pure display filter: never alters final transcription delivered on `finish()`.
nonisolated struct LiveTranscriptStabilizer: Sendable {
    /// Quiet settle window before revealing the unconfirmed trailing frontier
    /// word (or committing a pending reversal shrink) during a pause in speech.
    nonisolated static let settleDelay: Duration = .milliseconds(300)

    private static let trailingFillers: Set<String> = [
        "um", "uh", "er", "ah", "hmm", "hm", "uhm", "umm", "erm",
    ]

    private var sessionID: UUID?
    private var previousCandidateWords: [String] = []
    private var latestCommitted: String = ""
    private var latestCommittedWordCount: Int = 0
    private var latestCleanVolatileWords: [String] = []
    private var latestRawVolatile: String = ""
    private var latestRawVolatileWasUnstripped: Bool = false
    /// Monotonic high-water count of displayed words (`committed + volatile`).
    private var displayedTotalCount: Int = 0
    /// Count of consecutive partials shorter than `displayedTotalCount`.
    private var consecutiveShorterCount: Int = 0
    /// Cached visible pair held steady during a 1-frame transient dip.
    private var lastDisplayedPair: (committed: String, volatile: String) = ("", "")

    nonisolated init() {}

    nonisolated mutating func reset() {
        sessionID = nil
        previousCandidateWords = []
        latestCommitted = ""
        latestCommittedWordCount = 0
        latestCleanVolatileWords = []
        latestRawVolatile = ""
        latestRawVolatileWasUnstripped = false
        displayedTotalCount = 0
        consecutiveShorterCount = 0
        lastDisplayedPair = ("", "")
    }

    /// True when the latest snapshot has unconfirmed trailing words waiting to
    /// settle on pause, or a 1-frame shorter revision waiting for confirmation.
    nonisolated var hasPendingUpdate: Bool {
        let total = latestCommittedWordCount + latestCleanVolatileWords.count
        return displayedTotalCount < total || consecutiveShorterCount > 0
    }

    /// Ingests a cleaned `LiveTranscriptSnapshot` and returns the display-safe
    /// `(committed, volatile)` pair with speculative frontier guesses held back
    /// and zero disappearing words on earlier in-place edits.
    nonisolated mutating func ingest(_ snapshot: LiveTranscriptSnapshot) -> (committed: String, volatile: String) {
        if sessionID != snapshot.sessionID {
            reset()
            sessionID = snapshot.sessionID
        }

        let committed = snapshot.committedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let volatile = snapshot.volatileText.trimmingCharacters(in: .whitespacesAndNewlines)
        let committedWords = Self.splitWords(committed)
        let rawVolatileWords = Self.splitWords(volatile)
        let cleanVolatileWords = Self.stripTrailingFillers(rawVolatileWords)

        latestCommitted = committed
        latestCommittedWordCount = committedWords.count
        latestCleanVolatileWords = cleanVolatileWords
        latestRawVolatile = volatile
        latestRawVolatileWasUnstripped = (cleanVolatileWords.count == rawVolatileWords.count)

        var candidateWords = committedWords
        candidateWords.reserveCapacity(committedWords.count + cleanVolatileWords.count)
        candidateWords.append(contentsOf: cleanVolatileWords)
        let totalCount = candidateWords.count

        defer { previousCandidateWords = candidateWords }

        // Transient shorter-hypothesis guard: never wipe displayed words on a
        // single-frame dip. Require 2 consecutive shorter partials (or the
        // 300 ms quiet settle timer) before shrinking for a real self-correction.
        if totalCount < displayedTotalCount {
            consecutiveShorterCount += 1
            if consecutiveShorterCount < 2 {
                return lastDisplayedPair
            }
            displayedTotalCount = totalCount
            consecutiveShorterCount = 0
            let pair = currentDisplayPair()
            lastDisplayedPair = pair
            return pair
        }

        consecutiveShorterCount = 0

        // Committed words and already-displayed indices always stay visible
        // (in-place edits to earlier words never erase the tail). Beyond
        // `displayedTotalCount`, advance while a word is either committed,
        // 2+ words behind the live frontier, or locally agreed across 2 frames.
        var eligibleCount = max(committedWords.count, min(displayedTotalCount, totalCount))
        if eligibleCount < totalCount {
            for i in eligibleCount..<totalCount {
                let behindFrontierByTwo = (i < totalCount - 2)
                let locallyAgreed = i < previousCandidateWords.count
                    && Self.wordsMatch(previousCandidateWords[i], candidateWords[i])
                if behindFrontierByTwo || locallyAgreed {
                    eligibleCount = i + 1
                } else {
                    break
                }
            }
        }

        displayedTotalCount = eligibleCount
        let pair = currentDisplayPair()
        lastDisplayedPair = pair
        return pair
    }

    /// Reveals any remaining quiet trailing frontier word (excluding bare
    /// trailing fillers) or commits a pending shorter revision once no newer
    /// partial update has arrived for `settleDelay`.
    nonisolated mutating func flushSettledTail(for id: UUID) -> (committed: String, volatile: String)? {
        guard sessionID == id else { return nil }
        let total = latestCommittedWordCount + latestCleanVolatileWords.count
        guard displayedTotalCount != total || consecutiveShorterCount > 0 else { return nil }
        displayedTotalCount = total
        consecutiveShorterCount = 0
        let pair = currentDisplayPair()
        lastDisplayedPair = pair
        return pair
    }

    // MARK: - Pure helpers

    private nonisolated func currentDisplayPair() -> (committed: String, volatile: String) {
        let visibleVolatileCount = min(
            latestCleanVolatileWords.count,
            max(0, displayedTotalCount - latestCommittedWordCount)
        )
        guard visibleVolatileCount > 0 else {
            return (latestCommitted, "")
        }
        if visibleVolatileCount == latestCleanVolatileWords.count, latestRawVolatileWasUnstripped {
            return (latestCommitted, latestRawVolatile)
        }
        return (
            latestCommitted,
            CohereStreamingStabilizer.joinTokens(latestCleanVolatileWords.prefix(visibleVolatileCount))
        )
    }

    private nonisolated static func splitWords(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        return CohereStreamingStabilizer.tokenize(text)
    }

    private nonisolated static func stripTrailingFillers(_ words: [String]) -> [String] {
        var end = words.count
        while end > 0 {
            let norm = normalizeWord(words[end - 1])
            if trailingFillers.contains(norm) {
                end -= 1
            } else {
                break
            }
        }
        return end == words.count ? words : Array(words[0..<end])
    }

    nonisolated static func wordsMatch(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        let na = normalizeWord(a)
        let nb = normalizeWord(b)
        return !na.isEmpty && na == nb
    }

    nonisolated static func normalizeWord(_ word: String) -> String {
        word.lowercased().trimmingCharacters(in: .punctuationCharacters)
    }
}
