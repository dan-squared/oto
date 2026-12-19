//
//  PolishServiceTests.swift
//  OtoTests
//
//  Slice A: the mapper tells the truth per reason, the fake streams in
//  order and cancels, the affordance rule hides without a model, and the
//  Manual flow provably never writes history (raw is never overwritten).
//

import AppKit
import Foundation
import FoundationModels
import Testing
@testable import Oto

@MainActor
struct PolishServiceTests {
    @Test func availableMapsToAvailable() {
        #expect(LivePolishService.map(.available) == .available)
        #expect(LivePolishService.map(.available, supportsLocale: false) ==
            .unavailable(copy: "Apple Intelligence doesn't support this language yet."))
    }

    @Test func eachReasonMapsToItsCopy() {
        #expect(LivePolishService.map(.unavailable(.deviceNotEligible)) ==
            .unavailable(copy: "This Mac doesn't support Apple Intelligence, so cleanup isn't available."))
        #expect(LivePolishService.map(.unavailable(.appleIntelligenceNotEnabled)) ==
            .unavailable(copy: "Turn on Apple Intelligence in System Settings to use cleanup."))
        #expect(LivePolishService.map(.unavailable(.modelNotReady)) ==
            .unavailable(copy: "The on-device model is still preparing. Try again shortly."))
    }

    @Test func fakeStreamsChunksInOrder() async {
        let fake = FakePolishService()
        fake.chunks = ["Clean", "Clean up", "Clean up."]
        var got: [String] = []
        do {
            for try await snapshot in fake.streamCleanup("raw", job: .cleanup(.light)) {
                got.append(snapshot)
            }
        } catch {
            Issue.record("unexpected stream error: \(error)")
        }
        #expect(got == ["Clean", "Clean up", "Clean up."])
        #expect(fake.prompts == ["raw"])
        #expect(fake.jobs == [.cleanup(.light)])
    }

    @Test func fakeCancelStopsDelivery() async {
        let fake = FakePolishService()
        fake.chunks = ["one", "two", "three"]
        var got: [String] = []
        do {
            for try await snapshot in fake.streamCleanup("raw", job: .cleanup(.medium)) {
                got.append(snapshot)
                break
            }
        } catch {
            Issue.record("unexpected stream error: \(error)")
        }
        // Consumer-side cancel (dismissing the sheet kills its .task):
        // at most the first snapshot escapes.
        #expect(got.count <= 1)
    }

    @Test func fakeErrorThrows() async {
        let fake = FakePolishService()
        fake.shouldError = true
        var got: [String] = []
        var threw = false
        do {
            for try await snapshot in fake.streamCleanup("raw", job: .cleanup(.light)) {
                got.append(snapshot)
            }
        } catch {
            threw = true
        }
        // Throwing (not empty-finish) ⇒ consumers fail open on raw text.
        #expect(got.isEmpty)
        #expect(threw)
    }

    @Test func raceDiscardsPartialOnMidStreamError() async {
        let fake = FakePolishService()
        fake.chunks = ["partial cleaned tex"]
        fake.shouldError = true
        fake.failsAfterChunks = true
        let result = await racePolishText(
            polish: fake, text: "raw", job: .cleanup(.light), timeout: .seconds(5)
        )
        // Truncated partial must never win the race (audit 1.5).
        #expect(result == nil)
    }

    @Test func prewarmIsCounted() {
        let fake = FakePolishService()
        fake.prewarm()
        fake.prewarm()
        #expect(fake.prewarms == 2)
    }

    @Test func manualClipboardWriteHoldsTheCleanedText() {
        let board = NSPasteboard(name: NSPasteboard.Name("test.oto.polish.\(UUID().uuidString)"))
        placePolishedOnClipboard("cleaned text", board: board)
        #expect(board.string(forType: .string) == "cleaned text")
    }

    @Test func manualClipboardWriteReplacesPriorContent() {
        // The clipboard reflects the last copy: a later write never leaves
        // the earlier text paired with it.
        let board = NSPasteboard(name: NSPasteboard.Name("test.oto.polish.\(UUID().uuidString)"))
        placePolishedOnClipboard("polished", board: board)
        placePolishedOnClipboard("helo wrld", board: board)
        #expect(board.string(forType: .string) == "helo wrld")
    }

    @Test func captionFormatsElapsedAndWords() {
        #expect(polishTimingCaption(stats: PolishRunStats(
            firstTokenMs: 400, totalMs: 1400, inWords: 30, outWords: 38
        )) == "Cleaned with Light in 1.4s · 38 words")
        #expect(polishTimingCaption(stats: PolishRunStats(
            firstTokenMs: 120, totalMs: 400, inWords: 4, outWords: 4
        ), job: .transform(.polish)) == "Cleaned with Polish in 0.4s · 4 words")
    }

    @Test func instructionsDifferPerJob() {
        // None never streams (nil instructions); Light is the Matrix-A v2
        // text verbatim; Medium adds exactly the clarity-license sentence;
        // every streamed job carries the meaning-lock + same-language +
        // output-only locks.
        #expect(LivePolishService.instructions(for: .cleanup(.none)) == nil)
        let light = LivePolishService.instructions(for: .cleanup(.light))!
        let medium = LivePolishService.instructions(for: .cleanup(.medium))!
        #expect(light.contains("Preserve the meaning exactly"))
        #expect(light.contains("casual stays casual"))
        #expect(light.contains("Keep the same language"))
        #expect(light.contains("Output only the cleaned text"))
        #expect(medium.hasPrefix(light))
        #expect(medium.contains("clarity and conciseness"))
        #expect(light != medium)
        for preset in TransformPreset.allCases where preset != .custom {
            let prompt = LivePolishService.instructions(for: .transform(preset))!
            #expect(prompt.contains("Preserve the meaning exactly"))
            #expect(prompt.contains("Keep the same language"))
            #expect(prompt.contains("Output only the rewritten text"))
        }
        let concise = LivePolishService.instructions(for: .transform(.concise))!
        #expect(concise.contains("keep every fact and number"))
        let professional = LivePolishService.instructions(for: .transform(.professional))!
        #expect(professional.contains("work-ready"))
        #expect(TransformPreset.polish.displayName == "Polish")
        #expect(TransformPreset.polish.tagline == "Improve clarity and conciseness")
        #expect(TransformPreset.custom.tagline == "Your own instruction")
        #expect(TransformPreset.custom.pillVerb == "Custom")
    }

    @Test func customInstructionWrapsWithLocksMinusLanguage() {
        // Unjudged user text keeps meaning + output-only locks; the
        // same-language lock is dropped so translation works.
        let custom = CustomPrompt(name: "Bullets", instruction: "rewrite as 3 bullet points")
        let prompt = LivePolishService.instructions(for: .transform(.custom), custom: custom)!
        #expect(prompt.hasPrefix("rewrite as 3 bullet points"))
        #expect(prompt.contains("Preserve the meaning exactly"))
        #expect(prompt.contains("Output only the rewritten text"))
        #expect(!prompt.contains("Keep the same language"))
        // Empty instruction ⇒ nil ⇒ fail-closed upstream.
        #expect(LivePolishService.instructions(for: .transform(.custom), custom: CustomPrompt(name: "", instruction: "  ")) == nil)
        // Fixed presets ignore the injected custom (byte-identical either way).
        let a = LivePolishService.instructions(for: .transform(.polish), custom: custom)!
        let b = LivePolishService.instructions(for: .transform(.polish), custom: CustomPrompt(name: "", instruction: ""))!
        #expect(a == b)
    }

    @Test func customPromptCapsAndSanitize() {
        #expect(CustomPrompt.sanitizeName(nil) == "")
        #expect(CustomPrompt.sanitizeName("  Bullets\t\nrock  ") == "Bullets rock")
        #expect(CustomPrompt.sanitizeName(String(repeating: "a", count: 100)).count == CustomPrompt.nameCap)
        #expect(CustomPrompt.sanitizeInstruction(nil) == "")
        #expect(CustomPrompt.sanitizeInstruction(String(repeating: "b", count: 900)).count == CustomPrompt.instructionCap)
        #expect(CustomPrompt(name: "", instruction: "").isUsable == false)
        #expect(CustomPrompt(name: "", instruction: "do x").isUsable == true)
        #expect(CustomPrompt(name: "", instruction: "").nameOrFallback == "Custom")
        #expect(CustomPrompt(name: "Mine", instruction: "do x").nameOrFallback == "Mine")
        // Round-trip through injected defaults (never shared standard).
        let defaults = UserDefaults(suiteName: "test.oto.\(UUID().uuidString)")!
        let original = CustomPrompt(name: "Bullets", instruction: "rewrite as 3 bullets")
        original.save(to: defaults)
        #expect(CustomPrompt.load(defaults: defaults) == original)
    }

    @Test func tokenCapScalesWithInput() {
        // Dynamic scaling without the old 512-token truncation ceiling, using
        // greedy sampling for deterministic lower-latency cleanup.
        let short = LivePolishService.options(for: String(repeating: "a", count: 20))
        #expect(short.maximumResponseTokens == 266)
        #expect(short.samplingMode == .greedy)

        let medium = LivePolishService.options(for: String(repeating: "a", count: 200))
        #expect(medium.maximumResponseTokens == 356)

        // Long dictations (>350 words) must scale well past 512 tokens.
        let long = LivePolishService.options(for: String(repeating: "a", count: 3000), contextSize: 4096)
        #expect((long.maximumResponseTokens ?? 0) > 1024)
        #expect(long.maximumResponseTokens == 1756)

        // Bounded by half of contextSize.
        let huge = LivePolishService.options(for: String(repeating: "a", count: 10_000), contextSize: 4096)
        #expect(huge.maximumResponseTokens == 2048)
    }

    @Test func promptWrappersMatchJobAndUseDelimiters() {
        let cleanup = LivePolishService.prompt(for: "um hello world", job: .cleanup(.light))
        #expect(cleanup.contains("dictation transcript"))
        #expect(cleanup.contains("<text>\num hello world\n</text>"))

        let transform = LivePolishService.prompt(for: "hello world", job: .transform(.custom))
        #expect(!transform.contains("dictation transcript"))
        #expect(transform.contains("system instructions"))
        #expect(transform.contains("<text>\nhello world\n</text>"))
    }

    @Test func exceedsSafeContextFailsOpenOnHugeInput() {
        let instr = LivePolishService.lightInstructions
        #expect(!LivePolishService.exceedsSafeContext(text: "hello world", instructions: instr, contextSize: 4096))
        let huge = String(repeating: "a", count: 12_000)
        #expect(LivePolishService.exceedsSafeContext(text: huge, instructions: instr, contextSize: 4096))
    }

    @Test func customPromptNeverReachesLogs() throws {
        // Structural pin: the user's instruction must not appear in any
        // log line. Scans the service source (located relative to this
        // file) for prompt-content interpolation in logs — a tripwire, not
        // a parser: any hit fails for human review, never auto-fixed.
        let thisFile = URL(fileURLWithPath: #filePath)
        let sourceURL = thisFile
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Oto/Services/WritingPolishService.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)
        for line in source.components(separatedBy: "\n") {
            let lower = line.lowercased()
            if lower.contains("log.") && (lower.contains("instruction") || lower.contains("customprompt") || lower.contains("prompt")) {
                Issue.record("possible prompt content in logs: \(line)")
            }
        }
    }

    @Test func cleanupDraftNeverWritesHistory() async {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let defaults = UserDefaults(suiteName: "test.oto.\(UUID().uuidString)")!
        let store = HistoryStore(
            persistence: LocalPersistence(directory: dir),
            defaults: defaults
        )
        store.setEnabled(true)
        await store.load()
        await store.record(finalText: "helo wrld", bundleID: "com.example.App")
        #expect(store.entries.count == 1)

        // Streaming a cleanup draft (the Auto Cleanup path) and copying it
        // must leave the stored row byte-identical.
        let fake = FakePolishService()
        fake.chunks = ["hello world"]
        var draft = ""
        do {
            for try await snapshot in fake.streamCleanup(store.entries[0].finalText, job: .cleanup(.light)) {
                draft = snapshot
            }
        } catch {
            Issue.record("unexpected stream error: \(error)")
        }
        let board = NSPasteboard(name: NSPasteboard.Name("test.oto.polish.\(UUID().uuidString)"))
        placePolishedOnClipboard(draft, board: board)

        #expect(board.string(forType: .string) == "hello world")
        #expect(store.entries.count == 1)
        #expect(store.entries[0].finalText == "helo wrld")
    }
}
