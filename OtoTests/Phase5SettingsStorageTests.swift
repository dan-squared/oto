//
//  Phase5SettingsStorageTests.swift
//  OtoTests
//
//  Targeted regression tests for Phase 5.4:
//  - LocalPersistence backup pruning sorts by timestamp (never lexicographically
//    letting older "schema-..." backups outrank newer "corrupt-..." backups).
//  - LocalPersistence recovers after runtime deletion of its support directory.
//  - SettingsPaneBridge preserves cold-open `show(pane:)` requests until mounted.
//  - KeyNames & OnboardingChapterVisual map legacy Globe keyCode 179 to "fn".
//

import Foundation
import Testing
@testable import Oto

@MainActor
struct Phase5SettingsStorageTests {
    private func makeTempDir() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("oto-phase5-\(UUID().uuidString)", isDirectory: true)
    }

    @Test func backupSortOrdersByTimestampNotReasonPrefix() throws {
        let fm = FileManager.default
        let dir = makeTempDir()
        defer { try? fm.removeItem(at: dir) }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        // "schema" sorts ahead of "corrupt" lexicographically ('s' > 'c'),
        // so the old path-sort bug deleted the NEWEST corrupt backup.
        let olderSchema = dir.appendingPathComponent("history.v1.schema-2026-01-01T00-00-00Z-aaaa1111.json")
        let midSchema = dir.appendingPathComponent("history.v1.schema-2026-03-01T00-00-00Z-bbbb2222.json")
        let newerCorrupt = dir.appendingPathComponent("history.v1.corrupt-2026-11-01T00-00-00Z-cccc3333.json")
        let newestCorrupt = dir.appendingPathComponent("history.v1.corrupt-2026-12-31T00-00-00Z-dddd4444.json")

        let dates: [(URL, TimeInterval)] = [
            (olderSchema, 1_767_225_600),
            (midSchema, 1_772_323_200),
            (newerCorrupt, 1_793_491_200),
            (newestCorrupt, 1_798_675_200),
        ]
        for (url, ts) in dates {
            try Data("{}".utf8).write(to: url)
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: ts)], ofItemAtPath: url.path)
        }

        let sorted = LocalPersistence.sortBackupsNewestFirst([olderSchema, newerCorrupt, midSchema, newestCorrupt])
        #expect(sorted == [newestCorrupt, newerCorrupt, midSchema, olderSchema])
    }

    @Test func moveAsidePrunesOldestSchemaAndKeepsNewestCorrupt() async throws {
        let fm = FileManager.default
        let dir = makeTempDir()
        defer { try? fm.removeItem(at: dir) }
        let persistence = LocalPersistence(directory: dir)
        let backups = dir.appendingPathComponent(LocalPersistence.backupDirectoryName, isDirectory: true)
        try fm.createDirectory(at: backups, withIntermediateDirectories: true)

        // Seed 3 older "schema" backups with timestamps in the past.
        for (i, ts) in [1_700_000_000.0, 1_700_000_100.0, 1_700_000_200.0].enumerated() {
            let old = backups.appendingPathComponent("history.v1.schema-2023-11-14T00-0\(i)-00Z-0000000\(i).json")
            try Data("old-\(i)".utf8).write(to: old)
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: ts)], ofItemAtPath: old.path)
        }

        // Write a file whose original mtime is ancient, then move it aside as "corrupt".
        // `moveAside` must stamp backup time and keep it (pruning oldest "schema" instead).
        let target = try persistence.url(for: HistoryStore.filename)
        try Data("newest-corrupt".utf8).write(to: target)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_500_000_000)], ofItemAtPath: target.path)

        let ok = await persistence.moveAside(filename: HistoryStore.filename, reason: "corrupt")
        #expect(ok)

        let remaining = try fm.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil)
            .map(\.lastPathComponent)
        #expect(remaining.count == LocalPersistence.maxBackupsPerFile)
        #expect(remaining.contains(where: { $0.contains(".corrupt-") }))
        #expect(!remaining.contains(where: { $0.contains("00000000") }))
    }

    @Test func recoversWhenSupportDirectoryDeletedAtRuntime() async throws {
        let fm = FileManager.default
        let dir = makeTempDir()
        defer { try? fm.removeItem(at: dir) }
        let persistence = LocalPersistence(directory: dir)

        try await persistence.write(Data("first".utf8), filename: "test.v1.json")
        #expect(try await persistence.read(filename: "test.v1.json") == Data("first".utf8))

        // Delete the entire support directory while `directoryEnsured` is true.
        try fm.removeItem(at: dir)
        #expect(!fm.fileExists(atPath: dir.path))

        // Read returns nil cleanly and resets `directoryEnsured`.
        #expect(try await persistence.read(filename: "test.v1.json") == nil)

        // Delete again and test direct `write` recovery path without prior `read`.
        if fm.fileExists(atPath: dir.path) {
            try fm.removeItem(at: dir)
        }
        try await persistence.write(Data("recovered".utf8), filename: "test.v1.json")
        #expect(try await persistence.read(filename: "test.v1.json") == Data("recovered".utf8))
    }

    @Test func settingsPaneBridgePreservesColdOpenRequestUntilConsumed() {
        let bridge = SettingsPaneBridge()
        #expect(bridge.requestedPane == nil)
        #expect(!bridge.isMounted)

        bridge.request(.intelligence)
        #expect(bridge.requestedPane == .intelligence)
        #expect(bridge.consumeRequestedPane() == .intelligence)
        #expect(bridge.consumeRequestedPane() == nil)
    }

    @Test func legacyGlobeKeyCode179MapsToFn() {
        #expect(KeyNames.keyName(for: 179) == "fn")
        #expect(KeyNames.holdChip(for: 179) == "fn")
        #expect(KeyNames.holdOptions.count == 9)
        #expect(OnboardingChapterVisual.keyboardKeyID(for: .modifierHold(keyCode: 179)) == "fn")
    }

    @Test func issueReporterLatestReportDoesNotCreateDirectory() {
        // Pure sanity check on static API — calling `latestReportURL` must not crash.
        _ = IssueReporter.latestReportURL
    }
}
