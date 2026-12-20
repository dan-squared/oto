//
//  DictionaryStore.swift
//  Oto
//
//  Phase 6A: personal dictionary. Deterministic literal replacements applied
//  inside TranscriptPipeline (pure function, target-scoped). Exact
//  person-authored values only — no model-generated replacements, no ambient
//  snippet expansion, no cloud.
//

import Foundation
import Synchronization
import os

/// Explicit scope choice from editors so "Selected apps" with zero picked apps
/// fails validation instead of silently saving as global "Everywhere".
nonisolated enum AppScope: Equatable, Sendable {
    case global
    case apps([String])
}

/// One replacement rule. Empty `bundleIDs` means global; otherwise the rule
/// fires only in those exact apps (case-sensitive — bundle IDs are
/// case-sensitive reverse-DNS; lowercasing would silently never fire).
nonisolated struct DictionaryRule: Sendable, Hashable, Codable, Identifiable {
    nonisolated static let maxSpokenLength = 80
    nonisolated static let maxReplacementLength = 200
    nonisolated static let maxRules = 500
    nonisolated static let maxPreviewLength = 1000

    let id: UUID
    var spoken: String
    var replacement: String
    /// Apps this rule is limited to; empty means everywhere.
    var bundleIDs: [String]
    var isEnabled: Bool

    nonisolated init(
        id: UUID = UUID(),
        spoken: String,
        replacement: String,
        bundleIDs: [String] = [],
        isEnabled: Bool = true
    ) {
        self.id = id
        self.spoken = spoken
        self.replacement = replacement
        self.bundleIDs = bundleIDs
        self.isEnabled = isEnabled
    }

    /// Scope key for duplicate detection. Spoken folds case (matching is
    /// case-insensitive); bundle IDs never fold, and the set is order-free.
    nonisolated func duplicateKey() -> String {
        let scope = bundleIDs.isEmpty
            ? "*global*"
            : bundleIDs.sorted().joined(separator: ",")
        return "\(Self.normalizeSpoken(spoken).lowercased())\u{1F}\(scope)"
    }

    // MARK: - Codable

    /// v1 stored one `bundleID`; multi-select rules store `bundleIDs`. Reading
    /// the old key keeps existing dictionaries working without a migration
    /// step or a schema bump.
    private enum CodingKeys: String, CodingKey {
        case id, spoken, replacement, bundleIDs, bundleID, isEnabled
    }

    nonisolated init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        spoken = try container.decode(String.self, forKey: .spoken)
        replacement = try container.decode(String.self, forKey: .replacement)
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        if let list = try container.decodeIfPresent([String].self, forKey: .bundleIDs) {
            bundleIDs = list
        } else if let legacy = try container.decodeIfPresent(String.self, forKey: .bundleID) {
            bundleIDs = legacy.isEmpty ? [] : [legacy]
        } else {
            bundleIDs = []
        }
    }

    nonisolated func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(spoken, forKey: .spoken)
        try container.encode(replacement, forKey: .replacement)
        if !bundleIDs.isEmpty {
            try container.encode(bundleIDs, forKey: .bundleIDs)
        }
        try container.encode(isEnabled, forKey: .isEnabled)
    }

    /// A scope covers the app itself and its own helpers and extensions, so
    /// choosing Journal also covers Journal's widgets and agents. A rule
    /// stored against a helper (v1 data) still fires in the app it belongs to.
    /// The dot boundary keeps neighbours apart: `com.a.Journal` never claims
    /// `com.a.Journalist`.
    nonisolated static func scopeMatches(_ scopes: [String], target: String) -> Bool {
        scopes.contains { scope in
            target == scope
                || target.hasPrefix(scope + ".")
                || scope.hasPrefix(target + ".")
        }
    }

    /// Trim, drop blanks, dedupe. Nil means the input held a blank scope,
    /// which is a validation failure rather than "everywhere".
    nonisolated static func normalizeScopes(_ raw: [String]) -> [String]? {
        var seen = Set<String>()
        var scopes: [String] = []
        for id in raw {
            let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if seen.insert(trimmed).inserted { scopes.append(trimmed) }
        }
        return scopes
    }

    /// Product copy for errors: names, not reverse-DNS.
    @MainActor
    static func scopeDescription(_ bundleIDs: [String]) -> String {
        guard !bundleIDs.isEmpty else { return "globally" }
        return "for \(InstalledApps.names(for: bundleIDs))"
    }

    /// Trim, collapse interior whitespace, NFC. The transcript is used as-is
    /// (renormalizing it would invalidate NSRange splicing), so rules store
    /// NFC and matching documents the residual NFD-miss edge.
    nonisolated static func normalizeSpoken(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        var isASCII = true
        for b in trimmed.utf8 where b >= 0x80 {
            isASCII = false
            break
        }
        if isASCII {
            var out: [UInt8] = []
            out.reserveCapacity(trimmed.utf8.count)
            var inSpace = false
            var sawCollapse = false
            for b in trimmed.utf8 {
                let isWS = b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C
                if isWS {
                    if !inSpace {
                        out.append(0x20)
                        inSpace = true
                    } else {
                        sawCollapse = true
                    }
                    if b != 0x20 { sawCollapse = true }
                } else {
                    out.append(b)
                    inSpace = false
                }
            }
            let collapsed = sawCollapse ? String(decoding: out, as: UTF8.self) : trimmed
            return collapsed.precomposedStringWithCanonicalMapping
        }

        var out = ""
        out.reserveCapacity(trimmed.count)
        var inSpace = false
        for ch in trimmed {
            if ch.isWhitespace {
                if !inSpace {
                    out.append(" ")
                    inSpace = true
                }
            } else {
                out.append(ch)
                inSpace = false
            }
        }
        return out.precomposedStringWithCanonicalMapping
    }
}

/// Named validation failures with product copy (09 §3.5: feedback before the
/// person thinks a rule was saved).
enum DictionaryValidationError: Error, Equatable, Sendable {
    case emptySpoken
    case emptyReplacement
    case spokenTooLong
    case replacementTooLong
    case emptyAppScope
    case duplicate(spoken: String, scope: String)
    case storeFull
    case notFound

    nonisolated var errorDescription: String {
        switch self {
        case .emptySpoken:
            return "Enter what you say — the spoken form can't be empty."
        case .emptyReplacement:
            return "Enter the replacement text."
        case .spokenTooLong:
            return "Spoken form is too long (max \(DictionaryRule.maxSpokenLength) characters)."
        case .replacementTooLong:
            return "Replacement is too long (max \(DictionaryRule.maxReplacementLength) characters)."
        case .emptyAppScope:
            return "Choose at least one app, or switch the scope to Everywhere."
        case .duplicate(let spoken, let scope):
            return "‘\(spoken)’ already exists (\(scope)). Edit the existing rule instead of adding a copy."
        case .storeFull:
            return "Dictionary holds \(DictionaryRule.maxRules) rules. Delete or merge a rule before adding another."
        case .notFound:
            return "This rule was deleted."
        }
    }
}

/// Report for one import file: one bad row never discards the good rows.
struct DictionaryImportReport: Equatable, Sendable {
    var imported: Int
    var skippedDuplicates: Int
    var rejected: [(row: Int, reason: String)]

    nonisolated static func == (lhs: DictionaryImportReport, rhs: DictionaryImportReport) -> Bool {
        lhs.imported == rhs.imported
            && lhs.skippedDuplicates == rhs.skippedDuplicates
            && lhs.rejected.map(\.row) == rhs.rejected.map(\.row)
    }
}

private struct DictionaryImportFile: Codable {
    var schemaVersion: Int
    var rules: [DictionaryRule]
}

// MARK: - Pure application (no store, no isolation, no shared state)

/// Process-wide compiled-pattern cache for the pure apply path. Patterns
/// are immutable after creation and thread-safe for matching (the pipeline
/// caches the same way at init); this serves the Settings preview and
/// tests without recompiling the detector + path regex + one regex per
/// rule on every call. Keyed by raw spoken form; bounded by clearing.
nonisolated private enum DictionaryPatternCache {
    static let detector = Mutex<NSDataDetector?>(
        try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue))
    /// Leading boundary: `ci/cd` must not veto as a path (the `/cd` tail
    /// matched before); a path only protects from a word boundary.
    static let pathRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "(?<![\\p{L}\\p{N}_])(~|\\.{1,2})?/[\\p{L}\\p{N}._\\-+%@:,/]+")
    static let rules = Mutex<[String: (normalized: String, regex: NSRegularExpression)]>([:])

    static func compiledRule(forSpoken rawSpoken: String) -> (normalized: String, regex: NSRegularExpression)? {
        if let hit = rules.withLock({ $0[rawSpoken] }) { return hit }
        let normalized = DictionaryRule.normalizeSpoken(rawSpoken)
        guard !normalized.isEmpty else { return nil }
        let pattern = "(?<![\\p{L}\\p{N}_])"
            + NSRegularExpression.escapedPattern(for: normalized)
            + "(?![\\p{L}\\p{N}_])"
        guard let regex = try? NSRegularExpression(
            pattern: pattern,
            options: [.caseInsensitive, .useUnicodeWordBoundaries]
        ) else { return nil }
        rules.withLock { cache in
            if cache.count > 1024 { cache.removeAll(keepingCapacity: true) }
            cache[rawSpoken] = (normalized, regex)
        }
        return (normalized, regex)
    }
}

/// Deterministic single-pass application. Case-insensitive,
/// diacritic-sensitive, locale-independent; Unicode-aware word boundaries;
/// URL/email/path ranges vetoed; replacements never re-scanned (no cascade).
/// Compiled patterns come from `DictionaryPatternCache` (immutable,
/// thread-safe); no matching state is mutated per call.
nonisolated func applyDictionaryRules(
    _ rules: [DictionaryRule],
    to text: String,
    for target: TargetApplication
) -> String {
    let active = rules.filter(\.isEnabled).filter { rule in
        guard !rule.bundleIDs.isEmpty else { return true }
        guard let targetID = target.bundleIdentifier else { return false }
        return DictionaryRule.scopeMatches(rule.bundleIDs, target: targetID)
    }
    guard !active.isEmpty, !text.isEmpty else { return text }

    // Index ASCII-led rules by their first token so plain prose skips
    // regex evaluation for rules whose leading token isn't present.
    var rulesByFirstToken: [String: [Int]] = [:]
    var unindexedIndices: [Int] = []
    for (idx, rule) in active.enumerated() {
        let normalized = DictionaryRule.normalizeSpoken(rule.spoken)
        guard !normalized.isEmpty else { continue }
        if let key = TranscriptPipeline.asciiLeadingWordKey(of: normalized) {
            rulesByFirstToken[key, default: []].append(idx)
        } else {
            unindexedIndices.append(idx)
        }
    }
    var candidateRuleIndices: [Int] = []
    if !rulesByFirstToken.isEmpty {
        let tokens = TranscriptPipeline.asciiWordTokens(in: text)
        for token in tokens {
            if let indices = rulesByFirstToken[token] {
                candidateRuleIndices.append(contentsOf: indices)
            }
        }
    }
    if !unindexedIndices.isEmpty {
        candidateRuleIndices.append(contentsOf: unindexedIndices)
    }
    guard !candidateRuleIndices.isEmpty else { return text }

    let nsText = text as NSString
    let fullRange = NSRange(location: 0, length: nsText.length)

    // Protected ranges: links (URLs, emails) + file paths (detector blind spot).
    // Reuse TranscriptPipeline's tightened dot gate so sentences, decimals,
    // versions, and abbreviations never pay for NSDataDetector.
    var protected: [NSRange] = []
    let hasLinkMarker = text.utf8.contains(0x40)
        || text.contains("://")
        || text.contains("mailto:")
        || TranscriptPipeline.hasMidTokenDot(text)
    if hasLinkMarker {
        protected += DictionaryPatternCache.detector.withLock { detector in
            detector?.matches(in: text, options: [], range: fullRange).map(\.range) ?? []
        }
    }
    if text.utf8.contains(0x2F), let pathRegex = DictionaryPatternCache.pathRegex {
        protected += pathRegex.matches(in: text, options: [], range: fullRange).map(\.range)
    }

    struct Candidate {
        let range: NSRange
        let replacement: String
        let appScoped: Bool
        let length: Int
        let order: String
    }
    var candidates: [Candidate] = []
    for idx in candidateRuleIndices {
        let rule = active[idx]
        guard let (_, regex) = DictionaryPatternCache.compiledRule(forSpoken: rule.spoken) else { continue }
        for match in regex.matches(in: text, options: [], range: fullRange) {
            let intersects = protected.contains { NSIntersectionRange($0, match.range).length > 0 }
            guard !intersects else { continue }
            candidates.append(Candidate(
                range: match.range,
                replacement: rule.replacement,
                appScoped: !rule.bundleIDs.isEmpty,
                length: match.range.length,
                order: rule.id.uuidString
            ))
        }
    }
    guard !candidates.isEmpty else { return text }

    // Earliest start wins; longest match at same start; app-scoped beats
    // global at identical range; id breaks full ties deterministically.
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

    let result = NSMutableString(string: text)
    for candidate in accepted.reversed() {
        result.replaceCharacters(in: candidate.range, with: candidate.replacement)
    }
    return result as String
}

// MARK: - Store (MainActor owner for Settings; values cross to background)

/// UI-owned rule collection. Persistence and validation live here; the
/// background pipeline receives plain `[DictionaryRule]` values only.
@Observable @MainActor
final class DictionaryStore {
    static let filename = "dictionary.v1.json"

    private(set) var rules: [DictionaryRule] = []
    /// Last write failed. In-memory edits survive; the owning pane says so
    /// instead of pretending the change was committed.
    var saveFailed = false
    private let persistence: LocalPersistence
    private let log = Logger(subsystem: "app.Oto", category: "dictionary")
    private var loadTask: Task<Void, Never>?
    private var hasLoaded = false
    private var hasLocalMutations = false
    private var clearedBeforeLoad = false
    private var loadFailed = false
    private var saveGeneration: UInt64 = 0
    private var pendingSaveTask: Task<Void, Never>?

    init(persistence: LocalPersistence) {
        self.persistence = persistence
    }

    func load() async {
        if let existing = loadTask {
            await existing.value
            return
        }
        let task = Task {
            let outcome = await VersionedStoreFile.loadOutcome(
                DictionaryRule.self,
                filename: Self.filename,
                via: self.persistence
            )
            self.hasLoaded = true
            switch outcome {
            case .readError:
                self.loadFailed = true
                self.saveFailed = true
                return
            case .missing:
                self.loadFailed = false
                if !self.hasLocalMutations {
                    self.rules = []
                }
            case .loaded(let diskRules):
                self.loadFailed = false
                if !self.hasLocalMutations {
                    self.rules = diskRules
                } else if !self.clearedBeforeLoad {
                    let localIDs = Set(self.rules.map(\.id))
                    let localKeys = Set(self.rules.map { $0.duplicateKey() })
                    let merged = self.rules + diskRules.filter {
                        !localIDs.contains($0.id) && !localKeys.contains($0.duplicateKey())
                    }
                    self.rules = Array(merged.prefix(DictionaryRule.maxRules))
                    if !diskRules.isEmpty {
                        await self.persist()
                    }
                }
            }
        }
        loadTask = task
        await task.value
        loadTask = nil
    }

    private func waitForLoadIfNeeded() async {
        if let loadTask {
            await loadTask.value
        } else if !hasLoaded {
            await load()
        }
    }

    private func persist() async {
        if loadFailed {
            saveFailed = true
            return
        }
        saveGeneration &+= 1
        let generation = saveGeneration
        let snapshot = rules
        let previous = pendingSaveTask
        let task = Task {
            await previous?.value
            guard generation == self.saveGeneration else { return }
            do {
                try await VersionedStoreFile.save(snapshot, filename: Self.filename, via: self.persistence)
                if generation == self.saveGeneration {
                    self.saveFailed = false
                }
            } catch {
                if generation == self.saveGeneration {
                    self.saveFailed = true
                }
                self.log.error("dictionary save failed")
            }
        }
        pendingSaveTask = task
        await task.value
    }

    /// Validates + inserts using an explicit `AppScope`. `.apps([])` fails
    /// with `.emptyAppScope` instead of silently saving as global.
    @discardableResult
    func add(
        spoken: String,
        replacement: String,
        scope: AppScope,
        isEnabled: Bool = true
    ) async -> Result<DictionaryRule, DictionaryValidationError> {
        switch scope {
        case .global:
            return await add(spoken: spoken, replacement: replacement, bundleIDs: [], isEnabled: isEnabled)
        case .apps(let ids):
            guard !ids.isEmpty else { return .failure(.emptyAppScope) }
            return await add(spoken: spoken, replacement: replacement, bundleIDs: ids, isEnabled: isEnabled)
        }
    }

    /// Validates + inserts. Returns the saved rule or the blocking error.
    /// Cross-scope same-spoken is legal (app wins at apply time); the caller
    /// surfaces the precedence warning from `precedenceWarning(for:)`.
    @discardableResult
    func add(spoken: String, replacement: String, bundleIDs: [String] = [], isEnabled: Bool = true) async -> Result<DictionaryRule, DictionaryValidationError> {
        await waitForLoadIfNeeded()
        let cleanSpoken = DictionaryRule.normalizeSpoken(spoken)
        guard !cleanSpoken.isEmpty else { return .failure(.emptySpoken) }
        guard cleanSpoken.count <= DictionaryRule.maxSpokenLength else { return .failure(.spokenTooLong) }
        let cleanReplacement = replacement.trimmingCharacters(in: CharacterSet.newlines)
        guard !cleanReplacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(.emptyReplacement)
        }
        guard cleanReplacement.count <= DictionaryRule.maxReplacementLength else {
            return .failure(.replacementTooLong)
        }
        guard let cleanScopes = DictionaryRule.normalizeScopes(bundleIDs) else {
            return .failure(.emptyAppScope)
        }
        guard rules.count < DictionaryRule.maxRules else { return .failure(.storeFull) }
        let candidate = DictionaryRule(
            spoken: cleanSpoken, replacement: cleanReplacement,
            bundleIDs: cleanScopes, isEnabled: isEnabled
        )
        let key = candidate.duplicateKey()
        if rules.contains(where: { $0.duplicateKey() == key }) {
            return .failure(.duplicate(
                spoken: cleanSpoken,
                scope: DictionaryRule.scopeDescription(cleanScopes)
            ))
        }
        hasLocalMutations = true
        rules.append(candidate)
        await persist()
        return .success(candidate)
    }

    /// Validates + updates using an explicit `AppScope`. `.apps([])` fails
    /// with `.emptyAppScope` instead of silently saving as global.
    func update(_ rule: DictionaryRule, scope: AppScope) async -> Result<DictionaryRule, DictionaryValidationError> {
        var edited = rule
        switch scope {
        case .global:
            edited.bundleIDs = []
        case .apps(let ids):
            guard !ids.isEmpty else { return .failure(.emptyAppScope) }
            edited.bundleIDs = ids
        }
        return await update(edited)
    }

    func update(_ rule: DictionaryRule) async -> Result<DictionaryRule, DictionaryValidationError> {
        await waitForLoadIfNeeded()
        guard let index = rules.firstIndex(where: { $0.id == rule.id }) else {
            return .failure(.notFound)
        }
        var fixed = rule
        fixed.spoken = DictionaryRule.normalizeSpoken(rule.spoken)
        guard !fixed.spoken.isEmpty else { return .failure(.emptySpoken) }
        guard fixed.spoken.count <= DictionaryRule.maxSpokenLength else { return .failure(.spokenTooLong) }
        fixed.replacement = rule.replacement.trimmingCharacters(in: CharacterSet.newlines)
        guard !fixed.replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(.emptyReplacement)
        }
        guard fixed.replacement.count <= DictionaryRule.maxReplacementLength else {
            return .failure(.replacementTooLong)
        }
        guard let cleanScopes = DictionaryRule.normalizeScopes(fixed.bundleIDs) else {
            return .failure(.emptyAppScope)
        }
        fixed.bundleIDs = cleanScopes
        let key = fixed.duplicateKey()
        if rules.contains(where: { $0.id != fixed.id && $0.duplicateKey() == key }) {
            return .failure(.duplicate(
                spoken: fixed.spoken,
                scope: DictionaryRule.scopeDescription(fixed.bundleIDs)
            ))
        }
        hasLocalMutations = true
        rules[index] = fixed
        await persist()
        return .success(fixed)
    }

    func remove(id: UUID) async {
        await waitForLoadIfNeeded()
        hasLocalMutations = true
        rules.removeAll { $0.id == id }
        await persist()
    }

    /// Single-write clear of every dictionary rule.
    func clearAll() async {
        await waitForLoadIfNeeded()
        hasLocalMutations = true
        clearedBeforeLoad = true
        loadFailed = false
        rules = []
        await persist()
    }

    func setEnabled(id: UUID, enabled: Bool) async {
        await waitForLoadIfNeeded()
        guard let index = rules.firstIndex(where: { $0.id == id }) else { return }
        hasLocalMutations = true
        rules[index].isEnabled = enabled
        await persist()
    }

    /// Non-blocking notice when a same-spoken rule exists in an overlapping
    /// or wider/narrower scope. Disjoint app-specific rules do not warn.
    func precedenceWarning(for rule: DictionaryRule) -> String? {
        let spokenKey = DictionaryRule.normalizeSpoken(rule.spoken).lowercased()
        let sameSpoken = rules.filter {
            $0.id != rule.id
                && DictionaryRule.normalizeSpoken($0.spoken).lowercased() == spokenKey
        }
        guard !sameSpoken.isEmpty else { return nil }
        if !rule.bundleIDs.isEmpty {
            let hasOverlappingAppRule = sameSpoken.contains { other in
                guard !other.bundleIDs.isEmpty else { return false }
                return rule.bundleIDs.contains { id in
                    DictionaryRule.scopeMatches(other.bundleIDs, target: id)
                }
            }
            if hasOverlappingAppRule {
                return "‘\(rule.spoken)’ also has another rule covering some of the same apps. Keep only one rule per app so the result stays predictable."
            }
            if sameSpoken.contains(where: { $0.bundleIDs.isEmpty }) {
                return "‘\(rule.spoken)’ also has a global rule. This rule wins in its apps; the global rule still applies elsewhere."
            }
            return nil
        } else {
            if sameSpoken.contains(where: { !$0.bundleIDs.isEmpty }) {
                return "‘\(rule.spoken)’ also has an app-specific rule. That rule wins in its apps; this global rule applies everywhere else."
            }
            return nil
        }
    }

    /// Honest preview: the SAME apply path with an explicit scope target.
    nonisolated func test(sample: String, scope: String?, rules snapshot: [DictionaryRule]) -> String {
        let probe = String(sample.prefix(DictionaryRule.maxPreviewLength))
        let target = TargetApplication(bundleIdentifier: scope)
        return applyDictionaryRules(snapshot, to: probe, for: target)
    }

    /// Import: validate every row first; write once. One bad row never
    /// discards the good rows or the existing store.
    func importData(_ data: Data) async -> DictionaryImportReport {
        await waitForLoadIfNeeded()
        var report = DictionaryImportReport(imported: 0, skippedDuplicates: 0, rejected: [])
        let file: DictionaryImportFile
        do {
            file = try JSONDecoder().decode(DictionaryImportFile.self, from: data)
        } catch {
            report.rejected.append((row: 0, reason: "Not an Oto dictionary file."))
            return report
        }
        guard file.schemaVersion == LocalPersistence.schemaVersion else {
            report.rejected.append((row: 0, reason: "Unsupported file version."))
            return report
        }
        var existingKeys = Set(rules.map { $0.duplicateKey() })
        var existingIDs = Set(rules.map(\.id))
        var accepted: [DictionaryRule] = []
        for (offset, var rule) in file.rules.enumerated() {
            rule.spoken = DictionaryRule.normalizeSpoken(rule.spoken)
            rule.replacement = rule.replacement.trimmingCharacters(in: CharacterSet.newlines)
            let problems: String? = {
                if rule.spoken.isEmpty
                    || rule.spoken.count > DictionaryRule.maxSpokenLength { return "Bad spoken form." }
                if rule.replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || rule.replacement.count > DictionaryRule.maxReplacementLength { return "Bad replacement." }
                guard let scopes = DictionaryRule.normalizeScopes(rule.bundleIDs) else {
                    return "Bad app scope."
                }
                rule.bundleIDs = scopes
                return nil
            }()
            if let problems {
                report.rejected.append((row: offset + 1, reason: problems))
                continue
            }
            if existingKeys.contains(rule.duplicateKey()) {
                report.skippedDuplicates += 1
                continue
            }
            if rules.count + accepted.count >= DictionaryRule.maxRules {
                report.rejected.append((row: offset + 1, reason: "Dictionary is full (500 rules)."))
                continue
            }
            if existingIDs.contains(rule.id) {
                rule = DictionaryRule(
                    id: UUID(),
                    spoken: rule.spoken,
                    replacement: rule.replacement,
                    bundleIDs: rule.bundleIDs,
                    isEnabled: rule.isEnabled
                )
            }
            existingIDs.insert(rule.id)
            existingKeys.insert(rule.duplicateKey())
            accepted.append(rule)
        }
        if !accepted.isEmpty {
            hasLocalMutations = true
            rules += accepted
            await persist()
        }
        report.imported = accepted.count
        return report
    }

    /// Export payload (same schema the importer reads).
    func exportData(snapshot: [DictionaryRule]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(DictionaryImportFile(
            schemaVersion: LocalPersistence.schemaVersion, rules: snapshot
        ))
    }
}
