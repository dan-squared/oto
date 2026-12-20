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

import AppKit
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
        // The field holds the SmartSpacing-adapted text, not `inserted`
        // verbatim (mid-sentence first-letter lowercasing, sentence-start
        // autocapitalization, trailing-period strip). Locate any variant.
        var insertRange: Range<String.Index>?
        for needle in insertNeedles(inserted) {
            if let found = lastWholeWordRange(of: needle, in: baseline) {
                insertRange = found
                break
            }
        }
        guard let insertRange else {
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

            // Never learn time/quantity edits ("3 pm" -> "4 pm", "5 kg" ->
            // "10 kg") or calendar day/month swaps ("Monday" -> "Tuesday",
            // "March" -> "April"): those are value changes, not misheard names.
            guard !isTimeOrQuantityEdit(removed: removedCores, added: addedTokens.map(\.core)) else { continue }
            guard !isCalendarSwap(removed: removedCores, added: addedTokens.map(\.core)) else { continue }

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

    /// Candidate forms of the inserted text as it may appear in the field
    /// after SmartSpacing adaptation: verbatim trimmed, first-letter case
    /// flipped both ways (mid-sentence lowercasing; target-app
    /// autocapitalization), a single trailing period stripped
    /// (mid-sentence adaptation), and both combined. Deduped, non-empty,
    /// verbatim first so the common path locates identically to before.
    static func insertNeedles(_ inserted: String) -> [String] {
        let trimmed = inserted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var bases = [trimmed]
        if let first = trimmed.first {
            let lowered = first.lowercased() + String(trimmed.dropFirst())
            if lowered != trimmed { bases.append(lowered) }
            let uppered = first.uppercased() + String(trimmed.dropFirst())
            if uppered != trimmed { bases.append(uppered) }
        }
        var needles: [String] = []
        var seen = Set<String>()
        for base in bases {
            var variants = [base]
            if base.hasSuffix("."), !base.hasSuffix("..") {
                let stripped = String(base.dropLast())
                if !stripped.isEmpty { variants.append(stripped) }
            }
            for variant in variants where seen.insert(variant).inserted {
                needles.append(variant)
            }
        }
        return needles
    }

    private static let quantityUnits: Set<String> = [
        "am", "pm", "kg", "g", "mg", "lb", "lbs", "oz", "km", "m", "cm", "mm",
        "ft", "yd", "mi", "mph", "kph",
        "px", "rem", "em", "pt", "vw", "vh",
        "kb", "mb", "gb", "tb", "kib", "mib", "gib",
        "kbps", "mbps", "gbps",
        "hz", "khz", "mhz", "ghz", "deg", "rpm",
        "ns", "us", "ms", "s", "fps", "sec", "secs", "second", "seconds",
        "min", "mins", "minute", "minutes", "hr", "hrs", "hour", "hours",
        "day", "days", "wk", "wks", "mo", "mos", "yr", "yrs",
        "usd", "eur", "gbp", "%", "percent",
    ]

    private static let calendarWords: Set<String> = [
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "mon", "tue", "tues", "wed", "thu", "thur", "thurs", "fri", "sat", "sun",
        "january", "february", "march", "april", "may", "june",
        "july", "august", "september", "october", "november", "december",
        "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec",
    ]

    private static func isCalendarSwap(removed: [String], added: [String]) -> Bool {
        guard removed.count == 1, added.count == 1 else { return false }
        return calendarWords.contains(removed[0].lowercased())
            && calendarWords.contains(added[0].lowercased())
    }

    /// True when either side of the hunk is a clock time or a quantity+unit
    /// expression (separate or attached digit+unit like "16GB", "100ms", "3pm",
    /// "50%", or clock form "3:30"). Does not reject non-digit-led tokens like
    /// "pnpm 9" or "RAM 2".
    private static func isTimeOrQuantityEdit(removed: [String], added: [String]) -> Bool {
        func isAttachedDigitUnit(_ token: String) -> Bool {
            guard token.first?.isNumber == true else { return false }
            var idx = token.startIndex
            while idx < token.endIndex, token[idx].isNumber || token[idx] == "." || token[idx] == "," {
                idx = token.index(after: idx)
            }
            guard idx < token.endIndex else { return false }
            let suffix = String(token[idx...])
            return quantityUnits.contains(suffix)
        }

        func looksLikeTimeOrQuantity(_ cores: [String]) -> Bool {
            let lowered = cores.map { $0.lowercased() }
            let hasDigit = lowered.contains { $0.contains(where: \.isNumber) }
            guard hasDigit else { return false }
            if lowered.contains(where: { quantityUnits.contains($0) }) { return true }
            if lowered.contains(where: isAttachedDigitUnit) { return true }
            // Bare clock forms: "3:30", "12:00".
            return lowered.contains { token in
                token.first?.isNumber == true && token.contains(":")
            }
        }
        return looksLikeTimeOrQuantity(removed) || looksLikeTimeOrQuantity(added)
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

        let strideWidth = bn + 1
        var dp = [Int](repeating: 0, count: (am + 1) * strideWidth)
        for i in stride(from: am - 1, through: 0, by: -1) {
            let row = i * strideWidth
            let nextRow = row + strideWidth
            for j in stride(from: bn - 1, through: 0, by: -1) {
                if aMid[i] == bMid[j] {
                    dp[row + j] = dp[nextRow + j + 1] + 1
                } else {
                    let down = dp[nextRow + j]
                    let right = dp[row + j + 1]
                    dp[row + j] = down >= right ? down : right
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
            } else if dp[(i + 1) * strideWidth + j] >= dp[i * strideWidth + j + 1] {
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

    private static let tokenLeadChars: Set<Character> = ["(", "[", "{", "\"", "'", "“", "‘", "`"]
    private static let tokenTrailChars: Set<Character> = [",", ".", "?", "!", ";", ":", ")", "]", "}", "\"", "'", "”", "’", "`"]
    private static let tokenSentenceEnders: Set<Character> = [".", "?", "!", ":", "。", "！", "？"]

    private static func tokenize(_ text: String) -> [Token] {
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
            while s < e, tokenLeadChars.contains(raw[s]) { s = raw.index(after: s) }
            var endsSentence = false
            while e > s {
                let p = raw.index(before: e)
                if tokenTrailChars.contains(raw[p]) {
                    if tokenSentenceEnders.contains(raw[p]) { endsSentence = true }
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
    private struct FlushOutcome: Sendable {
        let baseline: String
        let inserted: String
        let edited: String
    }

    private let log = Logger(subsystem: "app.Oto", category: "correction-watch")
    private let onLearn: @Sendable ([LearnedCorrection]) async -> Void
    private let existingRulesProvider: @Sendable () async -> [DictionaryRule]
    private var watchTask: Task<FlushOutcome?, Never>?
    private var generation: UInt64 = 0

    init(
        existingRulesProvider: @escaping @Sendable () async -> [DictionaryRule],
        onLearn: @escaping @Sendable ([LearnedCorrection]) async -> Void
    ) {
        self.existingRulesProvider = existingRulesProvider
        self.onLearn = onLearn
    }

    /// Cancels the active watch AFTER flushing any observed edit.
    /// Generation bumps synchronously BEFORE awaiting `task.value`, so a
    /// concurrent `startWatching()` can never lose its generation or race
    /// `finishWatch` across the suspension point.
    func cancelActiveWatch() async {
        generation &+= 1
        if let task = watchTask {
            watchTask = nil
            task.cancel()
            if let outcome = await task.value {
                await evaluateAndLearn(outcome)
            }
        }
    }

    func startWatching(inserted: String, target: TargetApplication) async {
        // Bump generation synchronously before awaiting any prior watch flush
        // so the cancelled task won't double-evaluate and no concurrent caller
        // can invalidate our new watch's generation.
        generation &+= 1
        let myGen = generation
        if let task = watchTask {
            watchTask = nil
            task.cancel()
            if let outcome = await task.value {
                await evaluateAndLearn(outcome)
            }
        }
        // If another startWatching/cancelActiveWatch superseded us while
        // flushing the prior watch, step aside cleanly.
        guard myGen == generation else { return }

        guard CorrectionLearnerSettings.isEnabled(),
              let pid = target.processIdentifier,
              pid > 0,
              pid != ProcessInfo.processInfo.processIdentifier,
              !CaretOpaqueApps.isOpaque(target.bundleIdentifier),
              !inserted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return }

        watchTask = Task.detached(priority: .utility) { [weak self] () -> FlushOutcome? in
            // Allow Cmd+V to settle into the target app's AX value.
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return nil }
            // Gate on any SmartSpacing variant: the field holds the adapted
            // text (case/period may differ from what was passed in).
            guard let initial = Self.readFocusedField(pid: pid),
                  CorrectionLearner.insertNeedles(inserted).contains(where: { initial.text.contains($0) })
            else { return nil }

            let baselineElement = initial.element
            let baseline = initial.text
            var latest = baseline
            let deadline = ContinuousClock.now.advanced(by: .seconds(60))

            while !Task.isCancelled, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { break }
                guard CorrectionLearnerSettings.isEnabled() else { break }

                // Stop watching once the user switches away from the target
                // app, moves focus to a DIFFERENT text field (`!CFEqual`),
                // or clears the field; evaluate the latest edit we saw before
                // leaving.
                let frontPID = await MainActor.run {
                    NSWorkspace.shared.frontmostApplication?.processIdentifier
                }
                guard frontPID == pid else {
                    break
                }
                guard let current = Self.readFocusedField(pid: pid),
                      CFEqual(baselineElement, current.element)
                else {
                    break
                }
                let trimmed = current.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    break
                }
                latest = current.text
            }

            let outcome = latest != baseline
                ? FlushOutcome(baseline: baseline, inserted: inserted, edited: latest)
                : nil
            if Task.isCancelled {
                // Caller (`cancelActiveWatch` / `startWatching`) awaits our
                // return value to flush deterministically without racing `generation`.
                return outcome
            }
            if let outcome, let self {
                await self.finishWatch(generation: myGen, outcome: outcome)
            }
            return nil
        }
    }

    private func finishWatch(generation myGen: UInt64, outcome: FlushOutcome) async {
        guard myGen == generation else { return }
        await evaluateAndLearn(outcome)
    }

    private func evaluateAndLearn(_ outcome: FlushOutcome) async {
        guard CorrectionLearnerSettings.isEnabled() else { return }
        guard outcome.edited != outcome.baseline else { return }
        let existing = await existingRulesProvider()
        let learned = CorrectionLearner.extractCorrections(
            baseline: outcome.baseline,
            inserted: outcome.inserted,
            edited: outcome.edited,
            existingRules: existing
        )
        guard !learned.isEmpty else { return }
        log.info("learned \(learned.count, privacy: .public) correction(s) from post-paste edit")
        await onLearn(learned)
    }

    private nonisolated static let focusedFieldBatchAttrs: [String] = [
        kAXSubroleAttribute,
        kAXValueAttribute,
    ]

    private nonisolated static func readFocusedField(pid: pid_t) -> (element: AXUIElement, text: String)? {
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

        var outRef: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(
            focused,
            focusedFieldBatchAttrs as CFArray,
            AXCopyMultipleAttributeOptions(),
            &outRef
        ) == .success,
            let arr = outRef,
            CFArrayGetCount(arr) == 2
        else { return nil }

        func valueAt(_ index: Int) -> AnyObject? {
            guard let ptr = CFArrayGetValueAtIndex(arr, index) else { return nil }
            let obj = Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue()
            if CFGetTypeID(obj) == AXValueGetTypeID(),
               AXValueGetType(unsafeDowncast(obj, to: AXValue.self)) == .axError
            {
                return nil
            }
            return obj
        }

        if (valueAt(0) as? String) == (kAXSecureTextFieldSubrole as String) {
            return nil
        }
        guard let text = valueAt(1) as? String, text.count <= 8_000 else { return nil }
        return (focused, text)
    }
}
