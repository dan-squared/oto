//
//  CohereIntegrationTests.swift
//  OtoTests
//
//  Unit tests for CohereModelManager (atomic install, interrupted resume detection,
//  clean cancel with zero leftover artifacts, delete callback) and RoutingSpeechService
//  (session-latched engine routing).
//

import Foundation
import Testing
@testable import Oto

@MainActor
@Suite("Cohere integration")
struct CohereIntegrationTests {

    private func makeTempRoot() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("oto-cohere-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("Model manager reports notInstalled on empty folder")
    func emptyFolderIsNotInstalled() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let manifest = [
            CohereModelFileSpec(relativePath: "weights.bin", expectedBytes: 100),
            CohereModelFileSpec(relativePath: "vocab.json", expectedBytes: 12),
        ]
        let manager = CohereModelManager(modelsRoot: root, manifest: manifest)
        let state = await manager.state
        #expect(state == .notInstalled)
        #expect(manager.installedModelDirectoryIfReady() == nil)
    }

    @Test("Interrupted partial download is detected and cancel leaves zero artifacts")
    func interruptedDetectedAndCancelCleansStaging() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let manifest = [
            CohereModelFileSpec(relativePath: "sub/weights.bin", expectedBytes: 100),
            CohereModelFileSpec(relativePath: "vocab.json", expectedBytes: 12),
        ]
        let staging = root.appendingPathComponent(CohereModelManifest.stagingDirectoryName, isDirectory: true)
        let partURL = staging.appendingPathComponent("sub/weights.bin.part")
        try FileManager.default.createDirectory(at: partURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0xAB, count: 40).write(to: partURL)

        let manager = CohereModelManager(modelsRoot: root, manifest: manifest)
        let state = await manager.state
        if case .interrupted(let done, let total, _) = state {
            #expect(done == 40)
            #expect(total == 112)
        } else {
            Issue.record("Expected .interrupted state, got \(state)")
        }

        await manager.cancelDownload()
        #expect(await manager.state == .notInstalled)
        #expect(!FileManager.default.fileExists(atPath: staging.path))
    }

    @Test("Installed bundle requires ready marker and exact file sizes, and delete fires unload")
    func installedVerificationAndDelete() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let manifest = [
            CohereModelFileSpec(relativePath: "weights.bin", expectedBytes: 32),
            CohereModelFileSpec(relativePath: "vocab.json", expectedBytes: 2),
        ]
        let finalDir = root.appendingPathComponent(CohereModelManifest.modelDirectoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: finalDir, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 32).write(to: finalDir.appendingPathComponent("weights.bin"))
        try Data("{}".utf8).write(to: finalDir.appendingPathComponent("vocab.json"))

        // Without ready marker, must NOT be treated as installed.
        #expect(CohereModelManager.inspectDiskState(modelsRoot: root, manifest: manifest) == .notInstalled)

        // With ready marker and matching sizes, reports .installed.
        try Data("v1\n".utf8).write(to: finalDir.appendingPathComponent(CohereModelManifest.readyMarkerFilename))
        let manager = CohereModelManager(modelsRoot: root, manifest: manifest)
        #expect(await manager.state == .installed(diskBytes: 34))
        #expect(manager.installedModelDirectoryIfReady() == finalDir)

        actor Flag { var fired = false; func mark() { fired = true } }
        let flag = Flag()
        await manager.setWillDeleteHandler { await flag.mark() }
        await manager.deleteModel()

        #expect(await flag.fired == true)
        #expect(await manager.state == .notInstalled)
        #expect(!FileManager.default.fileExists(atPath: finalDir.path))
    }

    @Test("RoutingSpeechService latches active engine for the entire session")
    func routingLatchesEnginePerSession() async throws {
        let apple = FakeSpeechService(finalText: "from-apple")
        let cohere = FakeSpeechService(finalText: "from-cohere")

        nonisolated final class EngineBox: @unchecked Sendable {
            var current: SpeechEngine = .cohereNano
        }
        let box = EngineBox()
        let router = RoutingSpeechService(
            apple: apple,
            cohere: cohere,
            engineProvider: { box.current }
        )

        try await router.prepare()
        // Flip engine mid-session: finish() must STILL complete on cohere.
        box.current = .appleSpeech
        let text = try await router.finish()
        #expect(text == "from-cohere")
        #expect(await cohere.prepareCalls == 1)
        #expect(await cohere.finishCalls == 1)
        #expect(await apple.prepareCalls == 0)
        #expect(await apple.finishCalls == 0)

        // Next session picks up the new engine.
        try await router.prepare()
        let text2 = try await router.finish()
        #expect(text2 == "from-apple")
        #expect(await apple.prepareCalls == 1)
        #expect(await apple.finishCalls == 1)
    }
}
