//
//  SpeechEngine.swift
//  Oto
//
//  User-selectable speech recognition engine and Cohere Transcribe 2 Nano
//  configuration. Small scalars live in UserDefaults (same rule as
//  CleanupBehavior and SmartSpacing).
//

import Foundation

/// Active speech recognition backend.
nonisolated enum SpeechEngine: String, CaseIterable, Identifiable, Sendable {
    case appleSpeech = "apple_speech"
    case cohereNano = "cohere_transcribe_2_nano"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .appleSpeech: "Apple Speech"
        case .cohereNano: "Cohere Transcribe 2 Nano"
        }
    }

    var shortName: String {
        switch self {
        case .appleSpeech: "Apple Speech"
        case .cohereNano: "Cohere Nano"
        }
    }

    static let defaultsKey = "oto.speechEngine"

    static func current(defaults: UserDefaults = .standard) -> SpeechEngine {
        guard let raw = defaults.string(forKey: defaultsKey),
              let engine = SpeechEngine(rawValue: raw)
        else { return .appleSpeech }
        return engine
    }

    static func set(_ engine: SpeechEngine, defaults: UserDefaults = .standard) {
        defaults.set(engine.rawValue, forKey: defaultsKey)
    }
}

/// Language preference for Cohere Transcribe 2 Nano (14 trained languages + auto-detect).
nonisolated enum CohereLanguagePreference: String, CaseIterable, Identifiable, Sendable {
    case auto = "auto"
    case en
    case ar
    case de
    case el
    case es
    case fr
    case it
    case ja
    case ko
    case nl
    case pl
    case pt
    case vi
    case zh

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: "Auto-detect"
        case .en: "English"
        case .ar: "Arabic"
        case .de: "German"
        case .el: "Greek"
        case .es: "Spanish"
        case .fr: "French"
        case .it: "Italian"
        case .ja: "Japanese"
        case .ko: "Korean"
        case .nl: "Dutch"
        case .pl: "Polish"
        case .pt: "Portuguese"
        case .vi: "Vietnamese"
        case .zh: "Chinese (Mandarin)"
        }
    }

    /// Language code passed to `CoherePipeline` (`nil` triggers `<|unklang|>` auto-detect).
    var cohereCode: String? {
        self == .auto ? nil : rawValue
    }

    static let defaultsKey = "oto.cohereLanguage"

    /// Defaults to the system's language if supported by Cohere (better accuracy on
    /// short <4 s dictations), otherwise `.auto`.
    static func defaultForSystemLocale(_ locale: Locale = .current) -> CohereLanguagePreference {
        if let lang = locale.language.languageCode?.identifier.lowercased(),
           let match = CohereLanguagePreference(rawValue: lang),
           match != .auto
        {
            return match
        }
        return .auto
    }

    static func current(defaults: UserDefaults = .standard) -> CohereLanguagePreference {
        if let raw = defaults.string(forKey: defaultsKey),
           let pref = CohereLanguagePreference(rawValue: raw)
        {
            return pref
        }
        return defaultForSystemLocale()
    }

    static func set(_ pref: CohereLanguagePreference, defaults: UserDefaults = .standard) {
        defaults.set(pref.rawValue, forKey: defaultsKey)
    }
}

/// Lifecycle state of the on-device Cohere Transcribe 2 Nano CoreML bundle.
nonisolated enum CohereModelState: Equatable, Sendable {
    case notInstalled
    case downloading(downloadedBytes: Int64, totalBytes: Int64)
    case interrupted(downloadedBytes: Int64, totalBytes: Int64, reason: String)
    case verifying
    case optimizing
    case installed(diskBytes: Int64)
    case failed(reason: String)

    var isInstalled: Bool {
        if case .installed = self { return true }
        return false
    }

    var isDownloading: Bool {
        if case .downloading = self { return true }
        return false
    }

    var isBusy: Bool {
        switch self {
        case .downloading, .verifying, .optimizing: return true
        default: return false
        }
    }

    var progressFraction: Double {
        switch self {
        case .downloading(let done, let total), .interrupted(let done, let total, _):
            guard total > 0 else { return 0 }
            return min(max(Double(done) / Double(total), 0), 1)
        case .verifying, .optimizing, .installed:
            return 1
        case .notInstalled, .failed:
            return 0
        }
    }
}
