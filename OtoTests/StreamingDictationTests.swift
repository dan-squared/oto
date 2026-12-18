//
//  StreamingDictationTests.swift
//  OtoTests
//
//  Unit tests for CohereStreamingStabilizer (LocalAgreement-2 prefix promotion,
//  long-session window commit, seam deduplication) and DictationCoordinator
//  real-time streaming (live cleaned snapshots, stale-partial rejection,
//  zero leak into HistoryStore or recovery).
//

import Foundation
import Testing
@testable import Oto

@MainActor
@Suite("Real-time streaming dictation")
struct StreamingDictationTests {

    // MARK: - CohereStreamingStabilizer

    @Test("LocalAgreement-2 promotes words confirmed across consecutive decodes")
    func stabilizerPromotesAgreedPrefix() {
        var stabilizer = CohereStreamingStabilizer()

        let first = stabilizer.ingest(windowText: "Most people spend")
        #expect(first.committedText.isEmpty)
        #expect(first.volatileText == "Most people spend")

        let second = stabilizer.ingest(windowText: "Most people spend at least a third")
        #expect(second.committedText == "Most people spend")
        #expect(second.volatileText == "at least a third")

        let third = stabilizer.ingest(windowText: "Most people spend at least a third of their lives")
        #expect(third.committedText == "Most people spend at least a third")
        #expect(third.volatileText == "of their lives")
    }

    @Test("Pause-window commit locks prefix and finalize deduplicates seam overlap")
    func stabilizerCommitsWindowAndStitchesSeam() {
        var stabilizer = CohereStreamingStabilizer()
        stabilizer.commitWindow(text: "First paragraph ends right here")
        let next = stabilizer.ingest(windowText: "Second paragraph starts")
        #expect(next.committedText == "First paragraph ends right here")
        #expect(next.volatileText == "Second paragraph starts")

        let finalText = stabilizer.finalize(tailText: "right here and continues cleanly.")
        #expect(finalText == "First paragraph ends right here and continues cleanly.")
    }

    // MARK: - DictationCoordinator live streaming

    @Test("Coordinator cleans live partials, resolves reversals live, and clears on finish")
    func coordinatorStreamsCleanedPartialsAndClearsOnFinish() async throws {
        let audio = FakeAudioCapture()
        let speech = FakeSpeechService(finalText: "um let's meet Tuesday, no wait actually Thursday")
        let target = FakeTargetCapture(stubTarget: TargetApplication(bundleIdentifier: "com.apple.Notes", processIdentifier: 42))
        let inserter = FakeTextInsertion(result: .inserted)
        let coordinator = DictationCoordinator(
            audio: audio,
            speech: speech,
            targetService: target,
            inserter: inserter,
            history: nil,
            microphoneAccessOverride: { true },
            speechCleanupProvider: { SpeechCleanupSettings.default },
            localeProvider: { Locale(identifier: "en_US") }
        )

        let sessionID = try #require(await coordinator.beginHold())

        // Wait for recording state.
        for _ in 0..<50 {
            if case .recording = await coordinator.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .recording = await coordinator.state else {
            Issue.record("Coordinator did not reach .recording")
            return
        }

        // Emit a live partial containing a filler and a reversal.
        await speech.emitPartial(SpeechPartialUpdate(
            committedText: "um let's meet Tuesday",
            volatileText: "no wait actually Thursday"
        ))

        var observed: LiveTranscriptSnapshot?
        for _ in 0..<50 {
            observed = await coordinator.currentLiveTranscript()
            if observed != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let snapshot = try #require(observed)
        #expect(snapshot.sessionID == sessionID)
        #expect(!snapshot.combinedText.lowercased().contains("um"))
        #expect(snapshot.combinedText.contains("Thursday"))
        #expect(!snapshot.combinedText.contains("Tuesday"))

        await coordinator.finish(sessionID)
        #expect(await coordinator.currentLiveTranscript() == nil)

        // Late/stale partial after finish must be ignored.
        await speech.emitPartial(SpeechPartialUpdate(committedText: "stale", volatileText: "words"))
        try await Task.sleep(for: .milliseconds(30))
        #expect(await coordinator.currentLiveTranscript() == nil)

        let inserted = await inserter.calls.map(\.text)
        #expect(inserted == ["Let's meet Thursday."])
    }

    @Test("Cancel clears live transcript and discards late partials")
    func cancelClearsLiveTranscript() async throws {
        let audio = FakeAudioCapture()
        let speech = FakeSpeechService(finalText: "never inserted")
        let target = FakeTargetCapture(stubTarget: TargetApplication(bundleIdentifier: "com.apple.Notes", processIdentifier: 42))
        let inserter = FakeTextInsertion(result: .inserted)
        let coordinator = DictationCoordinator(
            audio: audio,
            speech: speech,
            targetService: target,
            inserter: inserter,
            history: nil,
            microphoneAccessOverride: { true },
            speechCleanupProvider: { SpeechCleanupSettings.default },
            localeProvider: { Locale(identifier: "en_US") }
        )

        let sessionID = try #require(await coordinator.beginHold())
        for _ in 0..<50 {
            if case .recording = await coordinator.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        await speech.emitPartial(SpeechPartialUpdate(committedText: "Hello", volatileText: "there"))
        for _ in 0..<50 {
            if await coordinator.currentLiveTranscript() != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await coordinator.currentLiveTranscript() != nil)

        await coordinator.cancel(sessionID)
        #expect(await coordinator.currentLiveTranscript() == nil)
        #expect(await inserter.calls.isEmpty)
    }
}
