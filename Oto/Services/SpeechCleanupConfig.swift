//
//  SpeechCleanupConfig.swift
//  Oto
//
//  Fast, deterministic, zero-LLM speech cleanup preferences. Small scalars
//  live in UserDefaults (same convention as SmartSpacing and CleanupBehavior)
//  so Settings flips apply to the very next dictation with zero restart.
//

import Foundation

/// User-facing toggles for on-device speech cleanup. Small scalars live in
/// UserDefaults (same convention as SmartSpacing and CleanupBehavior) so
/// Settings flips apply to the very next dictation with zero restart.
///
/// Product model: a single honest **Clean up speech** switch (`smartCleanupKey`,
/// backed by `neuralCleanupKey`) turns Smart Cleanup On or Off. When On, Oto
/// runs `CleanupTaggerV3.1` (~30 MB on-device) for English finals and uses
/// `SpeechCleanupEngine` for live captions / non-English / pre-download
/// fallback. When Off, both neural and rule-based speech cleanup stay completely
/// off (only optional `Spoken line breaks` remains independent).
nonisolated struct SpeechCleanupSettings: Equatable, Sendable {
    nonisolated static let removeFillersKey = "app.Oto.cleanupRemoveFillers"
    nonisolated static let autoPunctuationKey = "app.Oto.cleanupAutoPunctuation"
    nonisolated static let handleReversalsKey = "app.Oto.cleanupHandleReversals"
    nonisolated static let removeRepetitionsKey = "app.Oto.cleanupRemoveRepetitions"
    nonisolated static let spokenFormattingKey = "app.Oto.cleanupSpokenFormatting"
    nonisolated static let neuralCleanupKey = "app.Oto.cleanupNeuralTaggerEnabled"
    /// Single user-facing master switch for Smart Speech Cleanup (On/Off).
    nonisolated static let smartCleanupKey = neuralCleanupKey

    var removeFillers: Bool
    var autoPunctuation: Bool
    var handleReversals: Bool
    var removeRepetitions: Bool
    var spokenFormatting: Bool
    /// Uses Hex CleanupTaggerV3.1 (30 MB INT8 ModernBERT Span-CRF + ITN) on
    /// final English transcripts when downloaded; falls back seamlessly to
    /// deterministic `SpeechCleanupEngine` otherwise.
    var neuralCleanupEnabled: Bool

    nonisolated init(
        removeFillers: Bool = true,
        autoPunctuation: Bool = true,
        handleReversals: Bool = true,
        removeRepetitions: Bool = true,
        spokenFormatting: Bool = false,
        neuralCleanupEnabled: Bool = true
    ) {
        self.removeFillers = removeFillers
        self.autoPunctuation = autoPunctuation
        self.handleReversals = handleReversals
        self.removeRepetitions = removeRepetitions
        self.spokenFormatting = spokenFormatting
        self.neuralCleanupEnabled = neuralCleanupEnabled
    }

    /// All speech cleanup features enabled (default shipping configuration,
    /// with spoken line breaks kept opt-in).
    nonisolated static let `default` = SpeechCleanupSettings()

    /// Completely inert (preserves raw recognizer output; used by legacy
    /// tests that isolate snippet/dictionary behavior).
    nonisolated static let disabled = SpeechCleanupSettings(
        removeFillers: false,
        autoPunctuation: false,
        handleReversals: false,
        removeRepetitions: false,
        spokenFormatting: false,
        neuralCleanupEnabled: false
    )

    nonisolated var isAnyEnabled: Bool {
        removeFillers || autoPunctuation || handleReversals || removeRepetitions || spokenFormatting
    }

    nonisolated static func == (lhs: SpeechCleanupSettings, rhs: SpeechCleanupSettings) -> Bool {
        lhs.removeFillers == rhs.removeFillers
            && lhs.autoPunctuation == rhs.autoPunctuation
            && lhs.handleReversals == rhs.handleReversals
            && lhs.removeRepetitions == rhs.removeRepetitions
            && lhs.spokenFormatting == rhs.spokenFormatting
            && lhs.neuralCleanupEnabled == rhs.neuralCleanupEnabled
    }

    nonisolated static func current(defaults: UserDefaults = .standard) -> SpeechCleanupSettings {
        func bool(forKey key: String, default fallback: Bool) -> Bool {
            guard defaults.object(forKey: key) != nil else { return fallback }
            return defaults.bool(forKey: key)
        }
        let smartEnabled = bool(forKey: smartCleanupKey, default: true)
        return SpeechCleanupSettings(
            removeFillers: smartEnabled,
            autoPunctuation: smartEnabled,
            handleReversals: smartEnabled,
            removeRepetitions: smartEnabled,
            spokenFormatting: bool(forKey: spokenFormattingKey, default: false),
            neuralCleanupEnabled: smartEnabled
        )
    }
}
