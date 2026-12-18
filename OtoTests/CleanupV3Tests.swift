//
//  CleanupV3Tests.swift
//  OtoTests
//
//  Unit & integration tests for Hex CleanupTaggerV3.1 (MIT) ported to Oto:
//  - Lossless Unicode atomization (ASCII, em-dash, URLs, emails, CLI flags, CJK)
//  - Span-CRF decoding (fillers, reparandum+cue reversals, posterior gating)
//  - Permanent safety vetoes + Oto protected dictionary terms + compound joining
//  - CleanupV3ModelManager disk-state verification (offline, zero network)
//  - DictationCoordinator end-to-end routing (neural tagger -> deterministic fallback -> exact snippets)
//

import Foundation
import Testing
@testable import Oto

@Suite("CleanupV3 neural tagger & safety")
struct CleanupV3Tests {

    private static func testConfig(
        pairBias: [Float] = [Float](repeating: 0, count: 9)
    ) -> CleanupV3Config {
        CleanupV3Config(
            schemaVersion: 3,
            maxSeqLen: 512,
            expectedFoldedMatmuls: 0,
            actionCRF: CleanupV3CRF.zeros(size: 15),
            punctPair: CleanupV3PairReadout(
                weight: [[Float]](repeating: [Float](repeating: 0, count: 131), count: 9),
                bias: pairBias
            ),
            prefixTokens: true,
            decode: CleanupV3Decode(
                keepBias: 0.2,
                minSpanProb: 0.5,
                minPunctEditProb: 0.90,
                minNonseamPunctEditProb: 0.85,
                minCaseEditProb: 0.90,
                deleteOpeners: false,
                useItn: true
            ),
            decodeByAsr: [:]
        )
    }

    private static func logits(
        actionState: Int = 0,
        actionScore: Float = 12,
        caseState: Int = 0,
        caseScore: Float = 0,
        leftZero: Float = 0,
        rightZero: Float = 0
    ) -> CleanupV3Logits {
        var action = [Float](repeating: 0, count: 15)
        action[actionState] = actionScore
        var casing = [Float](repeating: 0, count: 4)
        if caseScore != 0 {
            casing[caseState] = caseScore
        }
        var left = [Float](repeating: 0, count: 64)
        var right = [Float](repeating: 0, count: 64)
        left[0] = leftZero
        right[0] = rightZero
        return CleanupV3Logits(action: action, left: left, right: right, casing: casing)
    }

    @Test("Lossless Unicode atomizer round-trips ASCII, em-dashes, URLs, emails, flags, and CJK")
    func atomsRoundTrip() {
        let samples = [
            "  Hello, world!  ",
            "So—um—the plan is https://example.com/a--b and hi@oto.app --dry-run",
            "今天天气很好，we should go.",
        ]
        for sample in samples {
            let atoms = CleanupV3Atoms(sample)
            let rebuilt = atoms.leading + atoms.items.map { $0.core + $0.trailingSep }.joined()
            #expect(rebuilt == sample)
        }

        let opaqueAtoms = CleanupV3Atoms("visit https://example.com/a--b --flag hi@oto.app")
        #expect(opaqueAtoms.items.map(\.core) == ["visit", "https://example.com/a--b", "--flag", "hi@oto.app"])
    }

    @Test("Engine deletes fillers and reparandum+cue reversals via Span-CRF and preserves surviving punctuation")
    func engineDeletesFillersAndReversals() async {
        // Input: "um send Tuesday no wait Wednesday"
        // Indices: 0:um(S_FILLER=3) 1:send(KEEP=0, CAP_FIRST=1) 2:Tuesday(B_REPARANDUM=11)
        //          3:no(B_CUE=13) 4:wait(I_CUE=14) 5:Wednesday(KEEP=0)
        let config = Self.testConfig()
        let engine = CleanupV3Engine(scorer: { words, _, _ in
            #expect(words == ["um", "send", "Tuesday", "no", "wait", "Wednesday"])
            let row = [
                Self.logits(actionState: 3), // S_FILLER
                Self.logits(actionState: 0, caseState: 1, caseScore: 10), // KEEP + CAP_FIRST
                Self.logits(actionState: 11), // B_REPARANDUM
                Self.logits(actionState: 13), // B_CUE
                Self.logits(actionState: 14), // I_CUE
                Self.logits(actionState: 0), // KEEP
            ]
            return (row, config)
        })

        let cleaned = await engine.clean("um send Tuesday no wait Wednesday", engine: .appleSpeech)
        #expect(cleaned == "Send Wednesday")
    }

    @Test("Protected dictionary terms veto neural deletions and join split compounds")
    func protectedTermsVetoAndJoinCompounds() async {
        // Model tries to delete "like" (S_FILLER), but user protected "like" in dictionary.
        let config = Self.testConfig()
        let engine = CleanupV3Engine(scorer: { words, _, _ in
            let row = words.map { word in
                word.lowercased() == "like"
                    ? Self.logits(actionState: 3)
                    : Self.logits(actionState: 0)
            }
            return (row, config)
        })

        let cleaned = await engine.clean(
            "I like type script",
            engine: .cohereNano,
            protectedTerms: ["like", "TypeScript"]
        )
        #expect(cleaned == "I like TypeScript")
    }

    @Test("Multi-line transcripts preserve line breaks across independent line decodes")
    func multiLinePreserved() async {
        let config = Self.testConfig()
        let engine = CleanupV3Engine(scorer: { words, _, _ in
            let row = words.map { word in
                word.lowercased() == "uh"
                    ? Self.logits(actionState: 3)
                    : Self.logits(actionState: 0)
            }
            return (row, config)
        })

        let cleaned = await engine.clean("uh first line\nuh second line", engine: .appleSpeech)
        #expect(cleaned == "first line\nsecond line")
    }

    @Test("Budget scales smoothly per 300-word window and caps at 1 second")
    func budgetCalculation() {
        #expect(CleanupV3Budget.forText("hello world", loaded: false) == .loading)
        #expect(CleanupV3Budget.forText("hello world", loaded: false).duration == 1.0)
        #expect(CleanupV3Budget.forText("hello world", loaded: true).duration == 0.35)
        let longText = Array(repeating: "word", count: 700).joined(separator: " ")
        #expect(CleanupV3Budget.forText(longText, loaded: true).duration == 0.85)
    }

    @Test("CleanupV3ModelManager reports notInstalled on empty or unpinned directories without network")
    func modelManagerDiskInspection() throws {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("oto-cleanup-v3-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)

        #expect(CleanupV3ModelManager.inspectDiskState(modelsRoot: tmpRoot) == .notInstalled)

        // Create incomplete folder missing .pin -> must stay .notInstalled.
        let modelDir = tmpRoot.appendingPathComponent(CleanupV3ModelArtifact.rootDirectoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: modelDir.appendingPathComponent(CleanupV3ModelArtifact.tokenizerName))
        #expect(CleanupV3ModelManager.inspectDiskState(modelsRoot: tmpRoot) == .notInstalled)
    }

    @Test("Single Smart Cleanup switch honestly toggles all speech cleanup features together")
    func singleSwitchSpeechCleanupConfig() {
        let suiteName = "oto.test.cleanup.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Default: Smart Cleanup ON, spoken line breaks OFF.
        let initial = SpeechCleanupSettings.current(defaults: defaults)
        #expect(initial.neuralCleanupEnabled)
        #expect(initial.removeFillers)
        #expect(initial.autoPunctuation)
        #expect(initial.handleReversals)
        #expect(initial.removeRepetitions)
        #expect(!initial.spokenFormatting)

        // Turning Smart Cleanup OFF disables both neural and rule-based cleanup.
        defaults.set(false, forKey: SpeechCleanupSettings.smartCleanupKey)
        defaults.set(true, forKey: SpeechCleanupSettings.spokenFormattingKey)
        let off = SpeechCleanupSettings.current(defaults: defaults)
        #expect(!off.neuralCleanupEnabled)
        #expect(!off.removeFillers)
        #expect(!off.autoPunctuation)
        #expect(!off.handleReversals)
        #expect(!off.removeRepetitions)
        #expect(off.spokenFormatting)
    }

    @Test("CleanupStylePolicy selects casual style for chat apps and prose for writing/dev apps")
    func appAwareStylePolicy() {
        #expect(CleanupStylePolicy.isCasual(bundleIdentifier: "com.apple.MobileSMS"))
        #expect(CleanupStylePolicy.isCasual(bundleIdentifier: "com.tinyspeck.slackmacgap"))
        #expect(CleanupStylePolicy.isCasual(bundleIdentifier: "com.hnc.Discord"))
        #expect(CleanupStylePolicy.isCasual(bundleIdentifier: "net.whatsapp.WhatsApp"))
        #expect(!CleanupStylePolicy.isCasual(bundleIdentifier: "com.apple.Notes"))
        #expect(!CleanupStylePolicy.isCasual(bundleIdentifier: "com.apple.mail"))
        #expect(!CleanupStylePolicy.isCasual(bundleIdentifier: "com.apple.dt.Xcode"))
        #expect(!CleanupStylePolicy.isCasual(bundleIdentifier: nil))
    }
}

private nonisolated final class FakeCleanupV3: CleanupV3Cleaning, @unchecked Sendable {
    let isInstalled: Bool
    private let response: String?
    private let lock = NSLock()
    private var _calls: [(text: String, engine: SpeechEngine, casual: Bool, protectedTerms: [String])] = []
    private var _prewarmCount = 0

    init(installed: Bool = true, response: String?) {
        self.isInstalled = installed
        self.response = response
    }

    var calls: [(text: String, engine: SpeechEngine, casual: Bool, protectedTerms: [String])] {
        lock.withLock { _calls }
    }

    var prewarmCount: Int {
        lock.withLock { _prewarmCount }
    }

    func prewarmIfInstalled() {
        lock.withLock { _prewarmCount += 1 }
    }

    func unload() {}

    func clean(
        _ text: String,
        engine: SpeechEngine,
        casual: Bool,
        protectedTerms: [String]
    ) async -> String? {
        lock.withLock {
            _calls.append((text, engine, casual, protectedTerms))
        }
        return response
    }
}

@MainActor
@Suite("DictationCoordinator CleanupV3 routing")
struct CoordinatorCleanupV3Tests {

    private func runSession(
        rawTranscript: String,
        bundleID: String = "com.apple.Notes",
        locale: Locale = Locale(identifier: "en_US"),
        engine: SpeechEngine = .appleSpeech,
        cleanupSettings: SpeechCleanupSettings = .default,
        dictionaryRules: [DictionaryRule] = [],
        snippets: [Snippet] = [],
        neural: FakeCleanupV3
    ) async throws -> String? {
        let audio = FakeAudioCapture()
        let speech = FakeSpeechService(finalText: rawTranscript)
        let target = FakeTargetCapture(stubTarget: TargetApplication(bundleIdentifier: bundleID, processIdentifier: 42))
        let inserter = FakeTextInsertion(result: .inserted)
        let pipeline = TranscriptPipeline(
            dictionaryRules: dictionaryRules,
            snippets: snippets
        )
        let coordinator = DictationCoordinator(
            audio: audio,
            speech: speech,
            targetService: target,
            inserter: inserter,
            pipeline: pipeline,
            history: nil,
            microphoneAccessOverride: { true },
            speechCleanupProvider: { cleanupSettings },
            localeProvider: { locale },
            engineProvider: { engine },
            cleanupV3: neural
        )

        let sessionID = try #require(await coordinator.beginHold())
        for _ in 0..<50 {
            if case .recording = await coordinator.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await coordinator.finish(sessionID)
        for _ in 0..<50 {
            if case .idle = await coordinator.state { break }
            if case .failed = await coordinator.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        return await inserter.calls.last?.text
    }

    @Test("Installed CleanupV3 runs on English, prewarms on record, passes dictionary terms, and applies dictionary after")
    func neuralCleanupRunsAndRespectsDictionary() async throws {
        let neural = FakeCleanupV3(installed: true, response: "Let's meet on Wednesday with oto.")
        let dict = [
            DictionaryRule(spoken: "oto", replacement: "Oto", isEnabled: true),
            DictionaryRule(spoken: "disabled", replacement: "DisabledTerm", isEnabled: false),
        ]

        let inserted = try await runSession(
            rawTranscript: "um let's meet Tuesday no wait Wednesday with oto",
            engine: .cohereNano,
            dictionaryRules: dict,
            neural: neural
        )

        #expect(inserted == "Let's meet on Wednesday with Oto.")
        #expect(neural.prewarmCount == 1)
        #expect(neural.calls.count == 1)
        #expect(neural.calls[0].engine == .cohereNano)
        #expect(neural.calls[0].protectedTerms == ["Oto"])
    }

    @Test("CleanupV3 falls back cleanly to fast deterministic SpeechCleanupEngine when unavailable or nil")
    func fallsBackToDeterministicWhenNil() async throws {
        let neural = FakeCleanupV3(installed: true, response: nil)
        let inserted = try await runSession(
            rawTranscript: "um I think we should ship on Tuesday, no wait, Wednesday",
            neural: neural
        )

        #expect(neural.calls.count == 1)
        #expect(inserted == "I think we should ship on Wednesday.")
    }

    @Test("Non-English locales bypass English CleanupV3 and use locale-aware SpeechCleanupEngine")
    func nonEnglishBypassesNeuralTagger() async throws {
        let neural = FakeCleanupV3(installed: true, response: "SHOULD NOT BE USED")
        let inserted = try await runSession(
            rawTranscript: "euh bonjour tout le monde",
            locale: Locale(identifier: "fr_FR"),
            neural: neural
        )

        #expect(neural.calls.isEmpty)
        #expect(inserted == "Bonjour tout le monde.")
    }

    @Test("Exact voice snippets bypass CleanupV3 and insert verbatim")
    func exactVoiceSnippetWinsBeforeNeuralCleanup() async throws {
        let neural = FakeCleanupV3(installed: true, response: "SHOULD NOT BE USED")
        let snippet = Snippet(name: "my email", expansion: "dan@example.com", voiceTriggerEnabled: true)
        let inserted = try await runSession(
            rawTranscript: "My email.",
            snippets: [snippet],
            neural: neural
        )

        #expect(neural.calls.isEmpty)
        #expect(inserted == "dan@example.com")
    }

    @Test("Coordinator passes casual style for Slack and prose style for Notes")
    func coordinatorPassesAppAwareStyle() async throws {
        let slackNeural = FakeCleanupV3(installed: true, response: "sounds good")
        _ = try await runSession(
            rawTranscript: "um sounds good",
            bundleID: "com.tinyspeck.slackmacgap",
            neural: slackNeural
        )
        #expect(slackNeural.calls.count == 1)
        #expect(slackNeural.calls[0].casual == true)

        let notesNeural = FakeCleanupV3(installed: true, response: "Sounds good.")
        _ = try await runSession(
            rawTranscript: "um sounds good",
            bundleID: "com.apple.Notes",
            neural: notesNeural
        )
        #expect(notesNeural.calls.count == 1)
        #expect(notesNeural.calls[0].casual == false)
    }
}
