//
//  TranscriptPipeline.swift
//  Oto
//
//  Created by Daniel Girma on 19/09/2026.
//

import Foundation
import Synchronization

/// Output from `TranscriptPipeline.processDetailed(_:for:)`.
nonisolated struct ProcessedTranscript: Equatable, Sendable {
    let text: String
    let matchedSnippet: Bool

    nonisolated static func == (lhs: ProcessedTranscript, rhs: ProcessedTranscript) -> Bool {
        lhs.text == rhs.text && lhs.matchedSnippet == rhs.matchedSnippet
    }
}

/// Post-transcript processing seam. Checks opt-in exact-utterance snippets first
/// (never inside longer sentences), then applies trim + deterministic dictionary
/// rules. Rules arrive as a value array (default empty = trim-only) and
/// pre-compile their regular expressions once at initialization so dictations
/// never recompile up to 500 regexes per utterance.
struct TranscriptPipeline: Sendable {
    private struct CompiledRule: @unchecked Sendable {
        let regex: NSRegularExpression
        let replacement: String
        let bundleIDs: [String]
        let appScoped: Bool
        let order: String
    }

    private final class LinkDetectorCache: @unchecked Sendable {
        private let detector = Mutex<NSDataDetector?>(
            try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        )

        nonisolated func ranges(in text: String, fullRange: NSRange) -> [NSRange] {
            detector.withLock { det in
                det?.matches(in: text, options: [], range: fullRange).map(\.range) ?? []
            }
        }
    }

    // Leading boundary (mirrors DictionaryPatternCache): `ci/cd` must not
    // veto as a path via its `/cd` tail.
    private nonisolated static let pathRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "(?<![\\p{L}\\p{N}_])(~|\\.{1,2})?/[\\p{L}\\p{N}._\\-+%@:,/]+"
    )
    private nonisolated static let linkDetector = LinkDetectorCache()
    private nonisolated static let trailingSentencePunctuation = CharacterSet(
        charactersIn: ".!?,;:…。！？、；："
    )

    private let dictionaryRulesStorage: [DictionaryRule]
    private let snippetsStorage: [Snippet]
    let defaultCleanupSettings: SpeechCleanupSettings
    private let compiledRules: [CompiledRule]
    private let rulesByFirstToken: [String: [Int]]
    private let unindexedRuleIndices: [Int]
    private let voiceSnippetsByTrigger: [String: [Snippet]]
    private let maxNormalizedTriggerUTF8Count: Int

    nonisolated var dictionaryRules: [DictionaryRule] { dictionaryRulesStorage }
    nonisolated var snippets: [Snippet] { snippetsStorage }

    /// Value init: `nonisolated` so the background coordinator can rebuild
    /// the pipeline on rule/snippet updates without a MainActor hop (Swift 6).
    nonisolated init(
        dictionaryRules: [DictionaryRule] = [],
        snippets: [Snippet] = [],
        cleanupSettings: SpeechCleanupSettings = .disabled
    ) {
        self.dictionaryRulesStorage = dictionaryRules
        self.snippetsStorage = snippets
        self.defaultCleanupSettings = cleanupSettings

        var compiled: [CompiledRule] = []
        var byToken: [String: [Int]] = [:]
        var unindexed: [Int] = []
        compiled.reserveCapacity(dictionaryRules.count)

        for rule in dictionaryRules where rule.isEnabled {
            let spoken = DictionaryRule.normalizeSpoken(rule.spoken)
            guard !spoken.isEmpty else { continue }
            let pattern = "(?<![\\p{L}\\p{N}_])"
                + NSRegularExpression.escapedPattern(for: spoken)
                + "(?![\\p{L}\\p{N}_])"
            guard let regex = try? NSRegularExpression(
                pattern: pattern,
                options: [.caseInsensitive, .useUnicodeWordBoundaries]
            ) else { continue }
            let idx = compiled.count
            compiled.append(CompiledRule(
                regex: regex,
                replacement: rule.replacement,
                bundleIDs: rule.bundleIDs,
                appScoped: !rule.bundleIDs.isEmpty,
                order: rule.id.uuidString
            ))
            if let key = Self.asciiLeadingWordKey(of: spoken) {
                byToken[key, default: []].append(idx)
            } else {
                unindexed.append(idx)
            }
        }
        self.compiledRules = compiled
        self.rulesByFirstToken = byToken
        self.unindexedRuleIndices = unindexed
        let (snippetIndex, maxTriggerLen) = Self.buildVoiceSnippetIndex(snippets)
        self.voiceSnippetsByTrigger = snippetIndex
        self.maxNormalizedTriggerUTF8Count = maxTriggerLen
    }

    private nonisolated init(
        dictionaryRules: [DictionaryRule],
        snippets: [Snippet],
        cleanupSettings: SpeechCleanupSettings,
        compiledRules: [CompiledRule],
        rulesByFirstToken: [String: [Int]],
        unindexedRuleIndices: [Int]
    ) {
        self.dictionaryRulesStorage = dictionaryRules
        self.snippetsStorage = snippets
        self.defaultCleanupSettings = cleanupSettings
        self.compiledRules = compiledRules
        self.rulesByFirstToken = rulesByFirstToken
        self.unindexedRuleIndices = unindexedRuleIndices
        let (snippetIndex, maxTriggerLen) = Self.buildVoiceSnippetIndex(snippets)
        self.voiceSnippetsByTrigger = snippetIndex
        self.maxNormalizedTriggerUTF8Count = maxTriggerLen
    }

    /// Updates snippets without recompiling dictionary regexes.
    nonisolated func withSnippets(_ snippets: [Snippet]) -> TranscriptPipeline {
        TranscriptPipeline(
            dictionaryRules: dictionaryRulesStorage,
            snippets: snippets,
            cleanupSettings: defaultCleanupSettings,
            compiledRules: compiledRules,
            rulesByFirstToken: rulesByFirstToken,
            unindexedRuleIndices: unindexedRuleIndices
        )
    }

    private nonisolated static func buildVoiceSnippetIndex(_ snippets: [Snippet]) -> ([String: [Snippet]], Int) {
        var index: [String: [Snippet]] = [:]
        var maxLen = 0
        for snippet in snippets where snippet.voiceTriggerEnabled {
            let key = normalizeTriggerPhrase(snippet.name)
            guard !key.isEmpty else { continue }
            if key.utf8.count > maxLen {
                maxLen = key.utf8.count
            }
            index[key, default: []].append(snippet)
        }
        for key in index.keys {
            index[key]?.sort { lhs, rhs in
                let lhsScoped = !lhs.bundleIDs.isEmpty
                let rhsScoped = !rhs.bundleIDs.isEmpty
                if lhsScoped != rhsScoped { return lhsScoped }
                return lhs.id.uuidString < rhs.id.uuidString
            }
        }
        return (index, maxLen)
    }

    /// Extracts the leading pure-ASCII `[a-z0-9]+` token of a normalized spoken
    /// rule if the rule begins with ASCII alphanumeric characters. Any rule
    /// starting with non-ASCII letters or symbols returns `nil` and goes into
    /// `unindexedRuleIndices` so Unicode case-folding / punctuation rules stay
    /// 100% exact.
    nonisolated static func asciiLeadingWordKey(of spoken: String) -> String? {
        let bytes = Array(spoken.utf8)
        guard let first = bytes.first, isASCIIAlphaNum(first) else { return nil }
        var out: [UInt8] = []
        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            if b >= 0x80 { return nil }
            if isASCIIAlphaNum(b) {
                out.append((b >= 0x41 && b <= 0x5A) ? (b + 32) : b)
                i += 1
            } else {
                break
            }
        }
        // Only index if the boundary after the token is non-ASCII-letter/digit
        // (guaranteed by loop exit, and `b < 0x80`).
        return out.isEmpty ? nil : String(decoding: out, as: UTF8.self)
    }

    @inline(__always)
    private nonisolated static func isASCIIAlpha(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
    }

    @inline(__always)
    private nonisolated static func isASCIIAlphaNum(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || isASCIIAlpha(b)
    }

    nonisolated static func asciiWordTokens(in text: String) -> Set<String> {
        var tokens = Set<String>()
        var current: [UInt8] = []
        current.reserveCapacity(24)
        for b in text.utf8 {
            if isASCIIAlphaNum(b) {
                current.append((b >= 0x41 && b <= 0x5A) ? (b + 32) : b)
            } else if !current.isEmpty {
                tokens.insert(String(decoding: current, as: UTF8.self))
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            tokens.insert(String(decoding: current, as: UTF8.self))
        }
        return tokens
    }

    /// True when `.` appears after an ASCII alphanumeric byte and before at
    /// least two ASCII letters (`example.com`, `foo.io`), avoiding expensive
    /// `NSDataDetector` runs on sentence periods, decimals (`3.14`), versions
    /// (`v1.2`), abbreviations (`e.g.`, `a.p.i.`), and ellipses (`...`).
    nonisolated static func hasMidTokenDot(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard bytes.count >= 4 else { return false }
        for i in 1..<(bytes.count - 2) where bytes[i] == 0x2E {
            if isASCIIAlphaNum(bytes[i - 1])
                && isASCIIAlpha(bytes[i + 1])
                && isASCIIAlpha(bytes[i + 2])
            {
                return true
            }
        }
        return false
    }

    private nonisolated static func collapseWhitespace(_ input: String) -> String {
        var out = ""
        out.reserveCapacity(input.count)
        var inSpace = true
        var pendingSpace = false
        for ch in input {
            if ch.isWhitespace {
                if !inSpace {
                    pendingSpace = true
                    inSpace = true
                }
            } else {
                if pendingSpace {
                    out.append(" ")
                    pendingSpace = false
                }
                out.append(ch)
                inSpace = false
            }
        }
        return out
    }

    /// Normalizes a trigger phrase or spoken utterance for exact-utterance matching:
    /// trims whitespace/newlines, strips trailing sentence punctuation (ASCII &
    /// common Unicode/CJK), folds typographic apostrophes, collapses internal
    /// whitespace runs, and lowercases.
    nonisolated static func normalizeTriggerPhrase(_ raw: String) -> String {
        var value = raw
        if value.contains("\u{2019}") {
            value = value.replacingOccurrences(of: "\u{2019}", with: "'")
        }
        if value.contains("\u{2018}") {
            value = value.replacingOccurrences(of: "\u{2018}", with: "'")
        }
        value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = value.unicodeScalars.last, trailingSentencePunctuation.contains(last) {
            value.unicodeScalars.removeLast()
        }
        return collapseWhitespace(value).localizedLowercase
    }

    /// Checks whether `raw` matches an opt-in voice-triggered snippet (exact
    /// match or after stripping leading vocal fillers).
    nonisolated func matchVoiceSnippet(
        _ raw: String,
        for target: TargetApplication,
        locale: Locale? = nil,
        cleanupSettings: SpeechCleanupSettings? = nil
    ) -> String? {
        guard !voiceSnippetsByTrigger.isEmpty else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.utf8.count <= maxNormalizedTriggerUTF8Count + 64
        else { return nil }
        let effectiveCleanup = cleanupSettings ?? defaultCleanupSettings

        let snippetCandidates: [String]
        let rawNormalized = Self.normalizeTriggerPhrase(trimmed)
        if effectiveCleanup.removeFillers {
            let fillerStripped = Self.normalizeTriggerPhrase(
                SpeechCleanupEngine.stripLeadingFillers(trimmed, locale: locale)
            )
            if !fillerStripped.isEmpty, fillerStripped != rawNormalized {
                snippetCandidates = [rawNormalized, fillerStripped]
            } else {
                snippetCandidates = rawNormalized.isEmpty ? [] : [rawNormalized]
            }
        } else {
            snippetCandidates = rawNormalized.isEmpty ? [] : [rawNormalized]
        }

        for candidate in snippetCandidates {
            guard let bucket = voiceSnippetsByTrigger[candidate] else { continue }
            for snippet in bucket {
                if !snippet.bundleIDs.isEmpty {
                    guard let targetID = target.bundleIdentifier,
                          DictionaryRule.scopeMatches(snippet.bundleIDs, target: targetID)
                    else { continue }
                }
                return snippet.expansion
            }
        }
        return nil
    }

    /// Applies deterministic dictionary replacements to already-cleaned text
    /// (used after neural `CleanupV3Engine` output).
    nonisolated func applyDictionaryOnly(to text: String, for target: TargetApplication) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return applyDictionary(to: trimmed, for: target)
    }

    /// Pure opt-in exact-utterance snippet expansion + deterministic speech
    /// cleanup + dictionary (Swift 6: `nonisolated` for the background coordinator).
    nonisolated func processDetailed(
        _ raw: String,
        for target: TargetApplication,
        locale: Locale? = nil,
        cleanupSettings: SpeechCleanupSettings? = nil
    ) -> ProcessedTranscript {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ProcessedTranscript(text: "", matchedSnippet: false)
        }

        let effectiveCleanup = cleanupSettings ?? defaultCleanupSettings
        if let expansion = matchVoiceSnippet(
            trimmed,
            for: target,
            locale: locale,
            cleanupSettings: effectiveCleanup
        ) {
            return ProcessedTranscript(text: expansion, matchedSnippet: true)
        }

        let cleaned = effectiveCleanup.isAnyEnabled
            ? SpeechCleanupEngine.clean(
                trimmed,
                locale: locale,
                settings: effectiveCleanup,
                isStreamingPartial: false
            )
            : trimmed
        let text = applyDictionary(to: cleaned, for: target)
        return ProcessedTranscript(text: text, matchedSnippet: false)
    }

    /// Lightweight streaming formatter: runs deterministic cleanup + dictionary
    /// rules without snippet expansion (snippets only trigger on exact finals).
    nonisolated func processStreaming(
        _ raw: String,
        for target: TargetApplication,
        locale: Locale? = nil,
        cleanupSettings: SpeechCleanupSettings? = nil,
        isStreamingPartial: Bool
    ) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let effectiveCleanup = cleanupSettings ?? defaultCleanupSettings
        let cleaned = effectiveCleanup.isAnyEnabled
            ? SpeechCleanupEngine.clean(
                trimmed,
                locale: locale,
                settings: effectiveCleanup,
                isStreamingPartial: isStreamingPartial
            )
            : trimmed
        return applyDictionary(to: cleaned, for: target)
    }

    /// Pure trim + snippet/dictionary convenience returning just the final text.
    nonisolated func process(
        _ raw: String,
        for target: TargetApplication,
        locale: Locale? = nil,
        cleanupSettings: SpeechCleanupSettings? = nil
    ) -> String {
        processDetailed(raw, for: target, locale: locale, cleanupSettings: cleanupSettings).text
    }

    private nonisolated func applyDictionary(to trimmed: String, for target: TargetApplication) -> String {
        guard !compiledRules.isEmpty else { return trimmed }

        var candidateRuleIndices: [Int] = []
        if !rulesByFirstToken.isEmpty {
            let tokens = Self.asciiWordTokens(in: trimmed)
            for token in tokens {
                if let indices = rulesByFirstToken[token] {
                    candidateRuleIndices.append(contentsOf: indices)
                }
            }
        }
        if !unindexedRuleIndices.isEmpty {
            candidateRuleIndices.append(contentsOf: unindexedRuleIndices)
        }
        guard !candidateRuleIndices.isEmpty else { return trimmed }

        let targetID = target.bundleIdentifier
        var active: [CompiledRule] = []
        active.reserveCapacity(candidateRuleIndices.count)
        for idx in candidateRuleIndices {
            let rule = compiledRules[idx]
            if !rule.bundleIDs.isEmpty {
                guard let targetID, DictionaryRule.scopeMatches(rule.bundleIDs, target: targetID) else {
                    continue
                }
            }
            active.append(rule)
        }
        guard !active.isEmpty else { return trimmed }

        let nsText = trimmed as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)

        var protected: [NSRange] = []
        // Narrow gate: a bare ":" (times like 10:30, ratios) must not pay
        // for a detector run — only scheme URLs, mailto, emails, domains.
        if trimmed.contains("://") || trimmed.contains("mailto:") || trimmed.contains("@") || Self.hasMidTokenDot(trimmed) {
            protected += Self.linkDetector.ranges(in: trimmed, fullRange: fullRange)
        }
        if trimmed.contains("/"), let pathRegex = Self.pathRegex {
            protected += pathRegex.matches(in: trimmed, options: [], range: fullRange).map(\.range)
        }

        struct Candidate {
            let range: NSRange
            let replacement: String
            let appScoped: Bool
            let length: Int
            let order: String
        }
        var candidates: [Candidate] = []
        for rule in active {
            for match in rule.regex.matches(in: trimmed, options: [], range: fullRange) {
                let intersects = protected.contains { NSIntersectionRange($0, match.range).length > 0 }
                guard !intersects else { continue }
                candidates.append(Candidate(
                    range: match.range,
                    replacement: rule.replacement,
                    appScoped: rule.appScoped,
                    length: match.range.length,
                    order: rule.order
                ))
            }
        }
        guard !candidates.isEmpty else { return trimmed }

        candidates.sort {
            if $0.range.location != $1.range.location { return $0.range.location < $1.range.location }
            if $0.length != $1.length { return $0.length > $1.length }
            if $0.appScoped != $1.appScoped { return $0.appScoped }
            return $0.order < $1.order
        }
        var accepted: [Candidate] = []
        var cursor = 0
        for candidate in candidates {
            guard candidate.range.location >= cursor else { continue }
            accepted.append(candidate)
            cursor = candidate.range.location + candidate.range.length
        }

        let result = NSMutableString(string: trimmed)
        for candidate in accepted.reversed() {
            result.replaceCharacters(in: candidate.range, with: candidate.replacement)
        }
        return result as String
    }
}
