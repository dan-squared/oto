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
