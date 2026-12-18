//
//  FlowBarStreamingTests.swift
//  OtoTests
//
//  Headless tests for the expanded Liquid Glass Live Preview Flow Bar:
//  - Bounded 3-line layout & tail windowing on 1-hour-scale transcripts
//  - Monotonic per-word GPU focus-in reveal (never re-blurs already-settled
//    words on later partials or top-line scroll; zero flicker)
//  - Blinking caret (render-server opacity keyframe, static under Reduce Motion)
//  - Smooth expansion from compact pill -> live preview card -> hidden on finish
//

import AppKit
import Foundation
import Testing
@testable import Oto

@MainActor
@Suite("Flow Bar live preview")
struct FlowBarStreamingTests {

    @Test("Live preview caps at 3 lines and max width even on a 5,000-word speech")
    func streamingLayoutBoundedForLongSpeech() {
        let longCommitted = Array(
            repeating: "Most people spend at least a third of their lives being bored.",
            count: 450
        ).joined(separator: " ")
        let metrics = StreamingCaptionLayout.measure(
            committed: longCommitted,
            volatile: "upcoming blurred words"
        )
        #expect(metrics.pillWidth <= StreamingCaptionLayout.maxWidth)
        #expect(metrics.pillWidth >= StreamingCaptionLayout.minWidth)
        #expect(metrics.pillHeight <= 88)
        #expect(metrics.lineCount <= StreamingCaptionLayout.maxLines)
        #expect(metrics.didTruncateTop)
        #expect(metrics.visibleVolatile == "upcoming blurred words")
    }

    @Test("Per-word reveal tracker is monotonic: never re-blurs settled words on new partials or top-line scroll")
    func monotonicPerWordRevealNeverReblurs() {
        var tracker = StreamingWordRevealTracker()

        // First two words arrive at t = 1.00 -> animating in.
        let b1 = tracker.update(text: "Hello world", now: 1.00, reduceMotion: false)
        #expect(b1 != nil)
        #expect(tracker.revealingText == "Hello world")
        #expect(tracker.settledText == "")

        // Re-emitting the exact same text 50 ms later never spawns a second burst.
        let dup = tracker.update(text: "Hello world", now: 1.05, reduceMotion: false)
        #expect(dup == nil)
        #expect(tracker.bursts.count == 1)

        // After 220 ms (t = 1.25), "Hello world" is settled. A new word arrives:
        // ONLY "today" enters through the focus-in blur; "Hello world" stays sharp!
        let b2 = tracker.update(text: "Hello world today", now: 1.25, reduceMotion: false)
        #expect(b2 != nil)
        #expect(tracker.settledText == "Hello world")
        #expect(tracker.revealingText == "today")

        // After "today" settles (t = 1.50), line 1 scrolls off the 3-line top ceiling
        // ("Hello" drops, "world today" shifts left, "is great" arrives):
        // "world today" stays sharp and ONLY "is great" glides into focus!
        let b3 = tracker.update(text: "world today is great", now: 1.50, reduceMotion: false)
        #expect(b3 != nil)
        #expect(tracker.settledText == "world today")
        #expect(tracker.revealingText == "is great")

        // After 220 ms (t = 1.75), everything is settled.
        let pruned = tracker.pruneExpired(at: 1.75)
        #expect(pruned)
        #expect(tracker.settledText == "world today is great")
        #expect(tracker.revealingText == "")
    }

    @Test("PillContentView animates incoming words with focus-in blur + blinking caret and respects Reduce Motion")
    func pillStreamingCaptionBlurAndCaretContract() {
        let metrics = StreamingCaptionLayout.measure(
            committed: "Most people spend at least a third of their lives being bored. And the",
            volatile: "strange part of it"
        )
        let pill = PillContentView(frame: NSRect(
            x: 0, y: 0,
            width: metrics.pillWidth + 2 * PillContentView.glassMargin,
            height: metrics.pillHeight
        ))
        pill.show(visual: .streaming, animated: false)
        pill.layout(width: metrics.pillWidth, height: metrics.pillHeight, animated: false)
        pill.updateStreaming(
            committed: metrics.visibleCommitted,
            volatile: metrics.visibleVolatile,
            didTruncateTop: metrics.didTruncateTop,
            reduceMotion: false
        )

        #expect(pill.artworkIsInsideInk())
        #expect(pill.streamingCaptionVisible())
        #expect(pill.streamingBlurEnabled())
        #expect(pill.streamingCaretVisible())
        #expect(pill.streamingCaretAnimating())
        #expect(pill.streamingCommittedText().contains("Most people"))
        // Long initial sentence caps the entrance reveal to the trailing 3 words.
        #expect(pill.streamingVolatileText() == "part of it")

        // Reduce Motion disables focus-in blur and freezes the blinking caret.
        pill.updateStreaming(
            committed: metrics.visibleCommitted,
            volatile: metrics.visibleVolatile,
            didTruncateTop: metrics.didTruncateTop,
            reduceMotion: true
        )
        #expect(!pill.streamingBlurEnabled())
        #expect(pill.streamingCaretVisible())
        #expect(!pill.streamingCaretAnimating())
    }

    @Test("FlowBarController expands from compact pill to live preview card on live partial and resets on finish")
    func controllerExpandsOnLivePartial() async throws {
        let previousSetting = LiveStreamingSettings.isEnabled()
        LiveStreamingSettings.setEnabled(true)
        defer { LiveStreamingSettings.setEnabled(previousSetting) }

        let audio = FakeAudioCapture()
        let speech = FakeSpeechService(finalText: "Most people spend a third of their lives being bored.")
        let target = FakeTargetCapture(stubTarget: TargetApplication(bundleIdentifier: "com.apple.Notes", processIdentifier: 77))
        let inserter = FakeTextInsertion(result: .inserted)
        let coordinator = DictationCoordinator(
            audio: audio,
            speech: speech,
            targetService: target,
            inserter: inserter,
            history: nil,
            microphoneAccessOverride: { true },
            speechCleanupProvider: { SpeechCleanupSettings.default }
        )
        let controller = FlowBarController(
            coordinator: coordinator,
            analyzer: AudioLevelAnalyzer(),
            box: LevelFeedBox(),
            modal: NoTargetModalController(),
            permission: PermissionModalController(),
            isMicDenied: { false }
        )
        defer { Task { await controller.stop() } }

        let sessionID = try #require(await coordinator.beginHold())
        for _ in 0..<50 {
            if case .recording = await coordinator.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        // Before any words arrive: compact recording pill.
        await controller.pollOnce()
        #expect(controller.currentPillWidth == VisualizerMath.dictationWidth)
        #expect(controller.currentPillHeight == VisualizerMath.pillHeight)

        // Emit live partial -> expands beyond compact dictation pill.
        await speech.emitPartial(SpeechPartialUpdate(
            committedText: "Most people spend at least a third of their lives being bored. And the",
            volatileText: "strange part of it"
        ))
        for _ in 0..<50 {
            if await coordinator.currentLiveTranscript() != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await controller.pollOnce()
        #expect(controller.currentPillWidth > VisualizerMath.dictationWidth)
        #expect(controller.currentPillWidth <= StreamingCaptionLayout.maxWidth)
        #expect(controller.currentPillHeight > VisualizerMath.pillHeight)
        #expect(controller.currentPillHeight <= 88)

        // Finish clears live transcript and shrinks back to compact loader/hidden.
        await coordinator.finish(sessionID)
        await controller.pollOnce()
        #expect(controller.model.liveTranscript == nil)
    }
}
