//
//  SnippetStore.swift
//  Oto
//
//  Phase 6A: repeated-text snippets. Manual insertion only (menu /
//  Scratchpad / Settings copy) — there are NO spoken-trigger fields in v1.
//  A phrase like "my email" is ordinary speech; ambient matching could expose
//  private text in the wrong place (09 §3.6). Triggers arrive only with a
//  follow-up exact-match gate + matrix.
//

import Foundation
import os

/// Named reusable text. Scope mirrors the dictionary (empty = global).
/// Manual-only by default; `voiceTriggerEnabled` opts a snippet into exact-utterance
/// expansion inside `TranscriptPipeline`.
nonisolated struct Snippet: Sendable, Hashable, Codable, Identifiable {
    nonisolated static let maxNameLength = 60
    nonisolated static let maxExpansionLength = 2000
    nonisolated static let maxSnippets = 500
    nonisolated static let previewLength = 120

    let id: UUID
    var name: String
    var expansion: String
    /// Apps this snippet is offered in; empty means everywhere.
    var bundleIDs: [String]
    /// Opt-in: expand verbatim only when an entire dictation matches `name`.
    var voiceTriggerEnabled: Bool

    nonisolated init(
        id: UUID = UUID(),
        name: String,
        expansion: String,
        bundleIDs: [String] = [],
        voiceTriggerEnabled: Bool = false
    ) {
        self.id = id
        self.name = name
        self.expansion = expansion
        self.bundleIDs = bundleIDs
        self.voiceTriggerEnabled = voiceTriggerEnabled
    }

    // MARK: - Codable

    /// v1 stored one `bundleID`; multi-select scopes store `bundleIDs`.
    /// `voiceTriggerEnabled` is omitted when `false` to preserve v1 JSON bytes.
    private enum CodingKeys: String, CodingKey {
        case id, name, expansion, bundleIDs, bundleID, voiceTriggerEnabled
    }

    nonisolated init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        expansion = try container.decode(String.self, forKey: .expansion)
        if let list = try container.decodeIfPresent([String].self, forKey: .bundleIDs) {
            bundleIDs = list
        } else if let legacy = try container.decodeIfPresent(String.self, forKey: .bundleID) {
            bundleIDs = legacy.isEmpty ? [] : [legacy]
        } else {
            bundleIDs = []
        }
        voiceTriggerEnabled = try container.decodeIfPresent(Bool.self, forKey: .voiceTriggerEnabled) ?? false
    }

    nonisolated func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(expansion, forKey: .expansion)
        if !bundleIDs.isEmpty {
            try container.encode(bundleIDs, forKey: .bundleIDs)
        }
        if voiceTriggerEnabled {
            try container.encode(voiceTriggerEnabled, forKey: .voiceTriggerEnabled)
        }
    }

    /// Trim, drop blanks, dedupe. Nil means a blank scope was supplied.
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

    /// List-row preview: first 120 chars, newlines flattened, "+N more".
    nonisolated func preview() -> String {
        // Fast pure-ASCII UTF-8 scan (avoids ICU regex AND grapheme-cluster
        // iteration on the 99%+ ASCII case).
        let isPureASCII = expansion.utf8.allSatisfy { $0 < 0x80 }
        if isPureASCII {
            var headBytes: [UInt8] = []
            headBytes.reserveCapacity(min(expansion.utf8.count, Self.previewLength))
            var totalFlatCount = 0
            var inSpace = true
            var pendingSpace = false

            for b in expansion.utf8 {
                let isWS = b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C
                if isWS {
                    if !inSpace {
                        pendingSpace = true
                        inSpace = true
                    }
                } else {
                    if pendingSpace {
                        if totalFlatCount < Self.previewLength {
                            headBytes.append(0x20)
                        }
                        totalFlatCount += 1
                        pendingSpace = false
                    }
                    if totalFlatCount < Self.previewLength {
                        headBytes.append(b)
                    }
                    totalFlatCount += 1
                    inSpace = false
                }
            }

            if totalFlatCount <= Self.previewLength {
                return String(decoding: headBytes, as: UTF8.self)
            }
            while headBytes.last == 0x20 {
                headBytes.removeLast()
            }
            let head = String(decoding: headBytes, as: UTF8.self)
            return "\(head)… (+\(totalFlatCount - Self.previewLength) more)"
        }

        var head = ""
        head.reserveCapacity(min(expansion.count, Self.previewLength))
        var totalFlatCount = 0
        var inSpace = true
        var pendingSpace = false

        for ch in expansion {
            if ch.isWhitespace {
                if !inSpace {
                    pendingSpace = true
                    inSpace = true
                }
            } else {
                if pendingSpace {
                    if totalFlatCount < Self.previewLength {
                        head.append(" ")
                    }
                    totalFlatCount += 1
                    pendingSpace = false
                }
                if totalFlatCount < Self.previewLength {
                    head.append(ch)
                }
                totalFlatCount += 1
                inSpace = false
            }
        }

        guard totalFlatCount > Self.previewLength else { return head }
        while head.last?.isWhitespace == true {
            head.removeLast()
        }
        return "\(head)… (+\(totalFlatCount - Self.previewLength) more)"
    }
}

enum SnippetValidationError: Error, Equatable, Sendable {
    case emptyName
    case nameTooLong
    case duplicateName
    case emptyExpansion
    case expansionTooLong
    case emptyAppScope
    case storeFull
    case notFound

    nonisolated var errorDescription: String {
        switch self {
        case .emptyName:
            return "Give the snippet a name."
        case .nameTooLong:
            return "Name is too long (max \(Snippet.maxNameLength) characters)."
        case .duplicateName:
            return "A snippet with that name already exists. Pick another name."
        case .emptyExpansion:
            return "Enter the text to insert."
        case .expansionTooLong:
            return "Expansion is too long (max \(Snippet.maxExpansionLength) characters)."
        case .emptyAppScope:
            return "Choose at least one app, or switch the scope to Everywhere."
        case .storeFull:
            return "Snippets hold \(Snippet.maxSnippets) entries. Delete one before adding another."
        case .notFound:
            return "This snippet was deleted."
        }
    }
}

@Observable @MainActor
final class SnippetStore {
    static let filename = "snippets.v1.json"

    private(set) var snippets: [Snippet] = []
    /// Last write failed; the owning pane keeps the edit visible and says
    /// it is not on disk yet.
    var saveFailed = false
    private let persistence: LocalPersistence
    private let log = Logger(subsystem: "app.Oto", category: "snippets")
    private var loadTask: Task<Void, Never>?
    private var hasLoaded = false
    private var hasLocalMutations = false
    private var loadFailed = false
    private var saveGeneration: UInt64 = 0
    private var pendingSaveTask: Task<Void, Never>?

    init(persistence: LocalPersistence) {
        self.persistence = persistence
    }

    private static func duplicateKey(for name: String) -> String {
        let normalized = TranscriptPipeline.normalizeTriggerPhrase(name)
        return normalized.isEmpty ? name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() : normalized
    }

    func load() async {
        if let existing = loadTask {
            await existing.value
            return
        }
        let task = Task {
            let outcome = await VersionedStoreFile.loadOutcome(
                Snippet.self,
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
                    self.snippets = []
                }
            case .loaded(let diskSnippets):
                self.loadFailed = false
                if !self.hasLocalMutations {
                    self.snippets = diskSnippets
                } else {
                    let localIDs = Set(self.snippets.map(\.id))
                    let localNames = Set(self.snippets.map { Self.duplicateKey(for: $0.name) })
                    let merged = self.snippets + diskSnippets.filter {
                        !localIDs.contains($0.id) && !localNames.contains(Self.duplicateKey(for: $0.name))
                    }
                    self.snippets = Array(merged.prefix(Snippet.maxSnippets))
                    if !diskSnippets.isEmpty {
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
        let snapshot = snippets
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
                self.log.error("snippet save failed")
            }
        }
        pendingSaveTask = task
        await task.value
    }

    /// Validates + inserts using an explicit `AppScope`. `.apps([])` fails
    /// with `.emptyAppScope` instead of silently saving as global.
    @discardableResult
    func add(
        name: String,
        expansion: String,
        scope: AppScope,
        voiceTriggerEnabled: Bool = false
    ) async -> Result<Snippet, SnippetValidationError> {
        switch scope {
        case .global:
            return await add(
                name: name,
                expansion: expansion,
                bundleIDs: [],
                voiceTriggerEnabled: voiceTriggerEnabled
            )
        case .apps(let ids):
            guard !ids.isEmpty else { return .failure(.emptyAppScope) }
            return await add(
                name: name,
                expansion: expansion,
                bundleIDs: ids,
                voiceTriggerEnabled: voiceTriggerEnabled
            )
        }
    }

    @discardableResult
    func add(
        name: String,
        expansion: String,
        bundleIDs: [String] = [],
        voiceTriggerEnabled: Bool = false
    ) async -> Result<Snippet, SnippetValidationError> {
        await waitForLoadIfNeeded()
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { return .failure(.emptyName) }
        guard cleanName.count <= Snippet.maxNameLength else { return .failure(.nameTooLong) }
        guard !expansion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(.emptyExpansion)
        }
        guard expansion.count <= Snippet.maxExpansionLength else { return .failure(.expansionTooLong) }
        guard let cleanScopes = Snippet.normalizeScopes(bundleIDs) else {
            return .failure(.emptyAppScope)
        }
        guard snippets.count < Snippet.maxSnippets else { return .failure(.storeFull) }
        let nameKey = Self.duplicateKey(for: cleanName)
        if snippets.contains(where: { Self.duplicateKey(for: $0.name) == nameKey }) {
            return .failure(.duplicateName)
        }
        let snippet = Snippet(
            name: cleanName,
            expansion: expansion,
            bundleIDs: cleanScopes,
            voiceTriggerEnabled: voiceTriggerEnabled
        )
        hasLocalMutations = true
        snippets.append(snippet)
        await persist()
        return .success(snippet)
    }

    /// Validates + updates using an explicit `AppScope`. `.apps([])` fails
    /// with `.emptyAppScope` instead of silently saving as global.
    func update(_ snippet: Snippet, scope: AppScope) async -> Result<Snippet, SnippetValidationError> {
        var edited = snippet
        switch scope {
        case .global:
            edited.bundleIDs = []
        case .apps(let ids):
            guard !ids.isEmpty else { return .failure(.emptyAppScope) }
            edited.bundleIDs = ids
        }
        return await update(edited)
    }

    func update(_ snippet: Snippet) async -> Result<Snippet, SnippetValidationError> {
        await waitForLoadIfNeeded()
        guard let index = snippets.firstIndex(where: { $0.id == snippet.id }) else {
            return .failure(.notFound)
        }
        var fixed = snippet
        fixed.name = fixed.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fixed.name.isEmpty else { return .failure(.emptyName) }
        guard fixed.name.count <= Snippet.maxNameLength else { return .failure(.nameTooLong) }
        guard !fixed.expansion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(.emptyExpansion)
        }
        guard fixed.expansion.count <= Snippet.maxExpansionLength else { return .failure(.expansionTooLong) }
        guard let cleanScopes = Snippet.normalizeScopes(fixed.bundleIDs) else {
            return .failure(.emptyAppScope)
        }
        fixed.bundleIDs = cleanScopes
        let nameKey = Self.duplicateKey(for: fixed.name)
        if snippets.contains(where: { $0.id != fixed.id && Self.duplicateKey(for: $0.name) == nameKey }) {
            return .failure(.duplicateName)
        }
        hasLocalMutations = true
        snippets[index] = fixed
        await persist()
        return .success(fixed)
    }

    func remove(id: UUID) async {
        await waitForLoadIfNeeded()
        hasLocalMutations = true
        snippets.removeAll { $0.id == id }
        await persist()
    }
}
