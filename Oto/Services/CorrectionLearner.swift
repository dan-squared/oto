//
//  CorrectionLearner.swift
//  Oto
//
//  Learn-from-corrections engine adapted from anomalyco/hex
//  `src/dictation/correction_terms.rs` + `correction_watch.rs` (MIT License).
//
//  After Oto inserts text into a focused field, `CorrectionWatcher` briefly
//  watches that field via Accessibility. When the user manually fixes a
//  misheard name or technical term inside the inserted text (e.g. changing
//  "Versal" -> "Vercel" or "super base" -> "Supabase"), `CorrectionLearner`
//  extracts the high-confidence `(spoken -> replacement)` rule locally and adds
//  it to Oto's Dictionary.
//
//  Privacy & safety guarantees:
//  - 100% local, never logs field contents or learned terms.
//  - Never reads secure password fields or Oto's own process.
//  - Never learns ordinary prose rewrites (refuses >60% edits, fields >400
//    words, sentence-start capitalization, or single-letter "I"/"A").
//

import ApplicationServices
import Foundation
import os

nonisolated enum CorrectionLearnerSettings: Sendable {
    static let defaultsKey = "app.Oto.learnFromCorrections"

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: defaultsKey) != nil else { return true }
        return defaults.bool(forKey: defaultsKey)
    }

    static func setEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: defaultsKey)
    }
}

nonisolated struct LearnedCorrection: Equatable, Sendable {
    let spoken: String
    let replacement: String

    nonisolated static func == (lhs: LearnedCorrection, rhs: LearnedCorrection) -> Bool {
        lhs.spoken == rhs.spoken && lhs.replacement == rhs.replacement
    }
}

/// Pure LCS word-diff extractor for manual post-paste user corrections.
nonisolated enum CorrectionLearner: Sendable {
    private static let maxLearned = 5
    private static let maxWords = 400
    private static let maxPhraseWords = 3
    private static let maxMisheardWords = 4
    private static let maxChangedPercent = 60
    private static let minChangedWords = 3

    private struct Token {
        let range: Range<String.Index>
        let raw: String
        let core: String
        let startsSentence: Bool
    }

    private struct DiffHunk {
        let removed: Range<Int>
        let added: Range<Int>
    }

    /// Extracts high-confidence `(spoken -> replacement)` pairs taught by
    /// editing `baseline` (field text right after paste) into `edited` (field
    /// text when watch ends) strictly inside `inserted`.
    static func extractCorrections(
        baseline: String,
        inserted: String,
        edited: String,
        existingRules: [DictionaryRule] = []
    ) -> [LearnedCorrection] {
        guard edited != baseline else { return [] }
        let trimmedInserted = inserted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInserted.isEmpty else { return [] }
        guard let insertRange = lastWholeWordRange(of: trimmedInserted, in: baseline) else {
            return []
        }

        let baseTokens = tokenize(baseline)
        let editTokens = tokenize(edited)
        guard baseTokens.count <= maxWords, editTokens.count <= maxWords else {
            return []
        }
        guard let insertedSpan = tokenSpan(in: baseTokens, covering: insertRange) else {
            return []
        }

        let hunks = diffHunks(baseline: baseTokens, edited: editTokens)
        let changedInSpan = hunks
            .filter { isContained($0.removed, in: insertedSpan) }
            .reduce(0) { $0 + $1.removed.count }
        let allowed = max(minChangedWords, (insertedSpan.count * maxChangedPercent) / 100)
        guard changedInSpan > 0, changedInSpan <= allowed else {
            return []
        }

        let knownSpoken = Set(existingRules.map { DictionaryRule.normalizeSpoken($0.spoken).lowercased() })
        let knownReplacements = Set(existingRules.map { $0.replacement.lowercased() })

        var results: [LearnedCorrection] = []
        var seenSpoken = Set<String>()

        for hunk in hunks {
            guard !hunk.removed.isEmpty,
                  !hunk.added.isEmpty,
                  hunk.removed.count <= maxMisheardWords,
                  isContained(hunk.removed, in: insertedSpan)
            else { continue }

            let removedCores = baseTokens[hunk.removed].map(\.core).filter { !$0.isEmpty }
            let addedTokens = Array(editTokens[hunk.added]).filter { !$0.core.isEmpty }
            guard !removedCores.isEmpty, !addedTokens.isEmpty else { continue }

            // Only learn when the replacement contains at least one name-like
            // token in context (acronym, camelCase, alphanumeric, or mid-sentence
            // capitalized proper noun).
            let nameLikeIndices = addedTokens.indices.filter { isNameLike(addedTokens[$0]) }
            guard !nameLikeIndices.isEmpty else { continue }
            guard addedTokens.count <= maxPhraseWords else { continue }

            let spokenPhrase = DictionaryRule.normalizeSpoken(removedCores.joined(separator: " "))
            let replacementPhrase = addedTokens.map(\.core).joined(separator: " ")

            guard !spokenPhrase.isEmpty,
                  !replacementPhrase.isEmpty,
                  spokenPhrase != replacementPhrase,
                  spokenPhrase.count <= DictionaryRule.maxSpokenLength,
                  replacementPhrase.count <= DictionaryRule.maxReplacementLength
            else { continue }

            let spokenKey = spokenPhrase.lowercased()
            let replacementKey = replacementPhrase.lowercased()

            // Guard: if spoken == replacement case-insensitively, only learn if
            // the new casing is genuinely name-like (e.g. "github" -> "GitHub",
            // "kit" -> "Kit" mid-sentence), already guaranteed by `nameLikeIndices`.
            guard !knownSpoken.contains(spokenKey),
                  !(spokenKey == replacementKey && knownReplacements.contains(replacementKey)),
                  seenSpoken.insert(spokenKey).inserted
            else { continue }

            results.append(LearnedCorrection(spoken: spokenPhrase, replacement: replacementPhrase))
            if results.count >= maxLearned {
                break
            }
        }
        return results
    }

    // MARK: - Name-like classifier

    private static func isNameLike(_ token: Token) -> Bool {
        let word = token.core
        let letters = word.filter(\.isLetter)
        guard letters.count >= 2 else { return false }

        // Never learn "I'm", "I've", "I'll", "I'd".
        if let apos = word.firstIndex(where: { $0 == "'" || $0 == "’" }),
           word[..<apos].lowercased() == "i"
        {
            return false
        }

        // All-caps acronym ≥2 letters ("API", "HEX", "SQL").
        if letters.allSatisfy(\.isUppercase) {
            return true
        }
        // Internal uppercase ("SwiftUI", "GitHub", "iPhone", "OpenCode", "AirPods").
        if word.dropFirst().contains(where: \.isUppercase) {
            return true
        }
        // Letters mixed with digits ("GPT4", "B2B", "H2").
        if word.contains(where: \.isNumber) {
            return true
        }
        // Capitalized proper noun strictly mid-sentence ("Vercel", "Krzysztof").
        if !token.startsSentence, word.first?.isUppercase == true {
            return true
        }
        return false
    }

    // MARK: - LCS word diff

    private static func diffHunks(baseline: [Token], edited: [Token]) -> [DiffHunk] {
        let a = baseline.map(\.core)
        let b = edited.map(\.core)
        let m = a.count
        let n = b.count

        // Trim common prefix & suffix so LCS runs on only the edited region.
        var prefix = 0
        while prefix < m && prefix < n && a[prefix] == b[prefix] {
            prefix += 1
        }
        var suffix = 0
        while suffix < (m - prefix) && suffix < (n - prefix) && a[m - 1 - suffix] == b[n - 1 - suffix] {
            suffix += 1
        }
        let aMid = Array(a[prefix..<(m - suffix)])
        let bMid = Array(b[prefix..<(n - suffix)])
        let am = aMid.count
        let bn = bMid.count

        if am == 0 && bn == 0 { return [] }
        if am == 0 { return [DiffHunk(removed: prefix..<prefix, added: prefix..<(prefix + bn))] }
        if bn == 0 { return [DiffHunk(removed: prefix..<(prefix + am), added: prefix..<prefix)] }

        var dp = Array(repeating: Array(repeating: 0, count: bn + 1), count: am + 1)
        for i in stride(from: am - 1, through: 0, by: -1) {
            for j in stride(from: bn - 1, through: 0, by: -1) {
                if aMid[i] == bMid[j] {
                    dp[i][j] = dp[i + 1][j + 1] + 1
                } else {
                    dp[i][j] = max(dp[i + 1][j], dp[i][j + 1])
                }
            }
        }

        // Collect matched pairs in mid-coordinates.
        var matches: [(Int, Int)] = []
        var i = 0
        var j = 0
        while i < am && j < bn {
            if aMid[i] == bMid[j] {
                matches.append((i, j))
                i += 1
                j += 1
            } else if dp[i + 1][j] >= dp[i][j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        matches.append((am, bn))

        var hunks: [DiffHunk] = []
        var prevA = 0
        var prevB = 0
        for (mi, mj) in matches {
            if mi > prevA || mj > prevB {
                hunks.append(DiffHunk(
                    removed: (prefix + prevA)..<(prefix + mi),
                    added: (prefix + prevB)..<(prefix + mj)
                ))
            }
            prevA = mi + 1
            prevB = mj + 1
        }
        return hunks
    }

    // MARK: - Tokenization & span helpers

    private static func isContained(_ range: Range<Int>, in container: Range<Int>) -> Bool {
        range.lowerBound >= container.lowerBound && range.upperBound <= container.upperBound
    }

    private static func lastWholeWordRange(of needle: String, in haystack: String) -> Range<String.Index>? {
        var searchEnd = haystack.endIndex
        while let range = haystack.range(of: needle, options: [.backwards], range: haystack.startIndex..<searchEnd) {
            let leftOK = range.lowerBound == haystack.startIndex
                || !isWordChar(haystack[haystack.index(before: range.lowerBound)])
            let rightOK = range.upperBound == haystack.endIndex
                || !isWordChar(haystack[range.upperBound])
            if leftOK && rightOK {
                return range
            }
            searchEnd = range.lowerBound
        }
        return nil
    }

    private static func isWordChar(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber || ch == "_"
    }

    private static func tokenSpan(in tokens: [Token], covering range: Range<String.Index>) -> Range<Int>? {
        guard let first = tokens.firstIndex(where: { $0.range.upperBound > range.lowerBound }),
              let last = tokens.lastIndex(where: { $0.range.lowerBound < range.upperBound }),
              first <= last
        else { return nil }
        return first..<(last + 1)
    }

    private static func tokenize(_ text: String) -> [Token] {
        let lead = Set<Character>(["(", "[", "{", "\"", "'", "“", "‘", "`"])
        let trail = Set<Character>([",", ".", "?", "!", ";", ":", ")", "]", "}", "\"", "'", "”", "’", "`"])
        let enders = Set<Character>([".", "?", "!", ":", "。", "！", "？"])

        var tokens: [Token] = []
        var idx = text.startIndex
        var nextStartsSentence = true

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
            let range = start..<idx
            let raw = String(text[range])

            var s = raw.startIndex
            var e = raw.endIndex
            while s < e, lead.contains(raw[s]) { s = raw.index(after: s) }
            var endsSentence = false
            while e > s {
                let p = raw.index(before: e)
                if trail.contains(raw[p]) {
                    if enders.contains(raw[p]) { endsSentence = true }
                    e = p
                } else {
                    break
                }
            }
            let core = String(raw[s..<e])
            tokens.append(Token(
                range: range,
                raw: raw,
                core: core,
                startsSentence: nextStartsSentence
            ))
            nextStartsSentence = endsSentence
        }
        return tokens
    }
}

/// Post-paste Accessibility field watcher that silently observes manual user
/// corrections and feeds high-confidence word fixes into Oto's Dictionary.
/// Never logs field contents; stops cleanly on focus leave, new dictation,
/// toggle-off, or 60-second timeout.
actor CorrectionWatcher {
    private let log = Logger(subsystem: "app.Oto", category: "correction-watch")
    private let onLearn: @Sendable ([LearnedCorrection]) async -> Void
    private let existingRulesProvider: @Sendable () async -> [DictionaryRule]
    private var watchTask: Task<Void, Never>?
    private var generation: UInt64 = 0

    init(
        existingRulesProvider: @escaping @Sendable () async -> [DictionaryRule],
        onLearn: @escaping @Sendable ([LearnedCorrection]) async -> Void
    ) {
        self.existingRulesProvider = existingRulesProvider
        self.onLearn = onLearn
    }

    func cancelActiveWatch() {
        generation &+= 1
        watchTask?.cancel()
        watchTask = nil
    }

    func startWatching(inserted: String, target: TargetApplication) {
        generation &+= 1
        let myGen = generation
        watchTask?.cancel()
        watchTask = nil

        guard CorrectionLearnerSettings.isEnabled(),
              let pid = target.processIdentifier,
              pid > 0,
              pid != ProcessInfo.processInfo.processIdentifier,
              !CaretOpaqueApps.isOpaque(target.bundleIdentifier),
              !inserted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return }

        watchTask = Task.detached(priority: .utility) { [weak self] in
            // Allow Cmd+V to settle into the target app's AX value.
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            guard let baseline = Self.readFocusedFieldText(pid: pid),
                  baseline.contains(inserted.trimmingCharacters(in: .whitespacesAndNewlines))
            else { return }

            var latest = baseline
            let deadline = ContinuousClock.now.advanced(by: .seconds(60))

            while !Task.isCancelled, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, CorrectionLearnerSettings.isEnabled() else { return }

                // Stop watching once the user switches away from the target app
                // or clears the field; evaluate the latest edit we saw before leaving.
                guard let current = Self.readFocusedFieldText(pid: pid) else {
                    break
                }
                let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    break
                }
                latest = current
            }

            guard let self else { return }
            await self.finishWatch(
                generation: myGen,
                baseline: baseline,
                inserted: inserted,
                edited: latest
            )
        }
    }

    private func finishWatch(
        generation myGen: UInt64,
        baseline: String,
        inserted: String,
        edited: String
    ) async {
        guard myGen == generation, CorrectionLearnerSettings.isEnabled() else { return }
        guard edited != baseline else { return }
        let existing = await existingRulesProvider()
        let learned = CorrectionLearner.extractCorrections(
            baseline: baseline,
            inserted: inserted,
            edited: edited,
            existingRules: existing
        )
        guard !learned.isEmpty else { return }
        log.info("learned \(learned.count, privacy: .public) correction(s) from post-paste edit")
        await onLearn(learned)
    }

    private nonisolated static func readFocusedFieldText(pid: pid_t) -> String? {
        guard AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.12)

        var focusedRaw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            app, kAXFocusedUIElementAttribute as CFString, &focusedRaw
        ) == .success,
            let raw = focusedRaw,
            CFGetTypeID(raw) == AXUIElementGetTypeID()
        else { return nil }

        let focused = unsafeDowncast(raw, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(focused, 0.12)

        for attr in [kAXRoleAttribute as CFString, kAXSubroleAttribute as CFString] {
            var val: CFTypeRef?
            if AXUIElementCopyAttributeValue(focused, attr, &val) == .success,
               (val as? String) == (kAXSecureTextFieldSubrole as String)
            {
                return nil
            }
        }

        var valueRaw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            focused, kAXValueAttribute as CFString, &valueRaw
        ) == .success,
            let text = valueRaw as? String,
            text.count <= 8_000
        else { return nil }
        return text
    }
}
