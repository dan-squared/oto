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

    @Test("PillContentView animates incoming words with single-pass opacity glide + blinking caret and respects Reduce Motion")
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
        #expect(pill.streamingRevealAnimating())
        #expect(pill.streamingCaretVisible())
        #expect(pill.streamingCaretAnimating())
        #expect(pill.streamingCommittedText().contains("Most people"))
        // Long initial sentence caps the entrance reveal to the trailing 3 words.
        #expect(pill.streamingVolatileText() == "part of it")
        // Top-pinned non-flipped frame: caption top edge sits exactly `verticalPadding` below capsule top.
        let captionFrame = pill.streamingCaptionFrame()
        #expect(abs(captionFrame.maxY - (metrics.pillHeight - StreamingCaptionLayout.verticalPadding)) < 0.5)

        // Reduce Motion disables reveal animations and freezes the blinking caret.
        pill.updateStreaming(
            committed: metrics.visibleCommitted,
            volatile: metrics.visibleVolatile,
            didTruncateTop: metrics.didTruncateTop,
            reduceMotion: true
        )
        #expect(!pill.streamingRevealAnimating())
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

    @Test("LiveTranscriptStabilizer suppresses single-frame ASR hesitation, stays monotonic on early edits, and guards 1-frame dips")
    func liveTranscriptStabilizerSuppressesHesitation() {
        var stabilizer = LiveTranscriptStabilizer()
        let sid = UUID()

        // Word-by-word speaking cadence: frontier word waits 1 beat, so speculative
        // guesses ("WordPress") never flash on screen.
        let r1 = stabilizer.ingest(LiveTranscriptSnapshot(
            sessionID: sid, committedText: "", volatileText: "when", sequence: 1
        ))
        #expect(r1.volatile == "")
        #expect(stabilizer.hasPendingUpdate)

        let r2 = stabilizer.ingest(LiveTranscriptSnapshot(
            sessionID: sid, committedText: "", volatileText: "when choosing", sequence: 2
        ))
        #expect(r2.volatile == "when")

        let r3 = stabilizer.ingest(LiveTranscriptSnapshot(
            sessionID: sid, committedText: "", volatileText: "when choosing WordPress", sequence: 3
        ))
        #expect(r3.volatile == "when choosing")

        // ASR corrects "WordPress" -> "words": "WordPress" NEVER appeared.
        let r4 = stabilizer.ingest(LiveTranscriptSnapshot(
            sessionID: sid, committedText: "", volatileText: "when choosing words", sequence: 4
        ))
        #expect(r4.volatile == "when choosing")

        // Next word + trailing filler ("um"): "words" agrees and promotes; bare "um" stripped.
        let r5 = stabilizer.ingest(LiveTranscriptSnapshot(
            sessionID: sid, committedText: "", volatileText: "when choosing words um", sequence: 5
        ))
        #expect(r5.volatile == "when choosing words")
        #expect(!stabilizer.hasPendingUpdate)

        // Earlier word edited in place ("when" -> "while") while adding "and":
        // Strict monotonicity keeps ALL shown words visible — ZERO disappearing tail!
        let r6 = stabilizer.ingest(LiveTranscriptSnapshot(
            sessionID: sid, committedText: "", volatileText: "while choosing words and", sequence: 6
        ))
        #expect(r6.volatile == "while choosing words")
        #expect(stabilizer.hasPendingUpdate)

        // Quiet pause settles "and".
        let flushed = stabilizer.flushSettledTail(for: sid)
        #expect(flushed?.volatile == "while choosing words and")
        #expect(!stabilizer.hasPendingUpdate)

        // Resuming speech after quiet pause NEVER erases the settled word "and".
        let r7 = stabilizer.ingest(LiveTranscriptSnapshot(
            sessionID: sid, committedText: "", volatileText: "while choosing words and more", sequence: 7
        ))
        #expect(r7.volatile == "while choosing words and")

        // 1-frame transient dip (shorter partial) holds steady without erasing words.
        let r8 = stabilizer.ingest(LiveTranscriptSnapshot(
            sessionID: sid, committedText: "", volatileText: "while choosing", sequence: 8
        ))
        #expect(r8.volatile == "while choosing words and")
        #expect(stabilizer.hasPendingUpdate)

        // 2nd consecutive shorter partial (genuine self-correction) commits cleanly once.
        let r9 = stabilizer.ingest(LiveTranscriptSnapshot(
            sessionID: sid, committedText: "", volatileText: "while choosing", sequence: 9
        ))
        #expect(r9.volatile == "while choosing")
        #expect(!stabilizer.hasPendingUpdate)
    }

    @Test("Per-word reveal tracker keeps earlier words settled on punctuation, casing, and in-place edits")
    func revealTrackerIgnoresPunctuationAndCasingEdits() {
        var tracker = StreamingWordRevealTracker()

        _ = tracker.update(text: "it shows the hesitation", now: 1.00, reduceMotion: false)
        // After reveal settles (t = 1.30), ASR capitalizes, edits word #2 ("shows" -> "showed"),
        // and appends "today": ALL earlier words stay sharp (1.0 alpha), ONLY "today" glides in.
        let burst = tracker.update(text: "It showed the hesitation, today", now: 1.30, reduceMotion: false)
        #expect(burst != nil)
        #expect(tracker.settledText == "It showed the hesitation,")
        #expect(tracker.revealingText == "today")
    }

    @Test("AppleSpeechService preserves unfinalized volatile tail when an earlier segment finalizes")
    func appleSpeechPreservesVolatileTailAcrossIsFinal() {
        #expect(
            AppleSpeechService.remainingVolatileSuffix(
                previousVolatile: "hello world how are you",
                finalizedChunk: "Hello, world."
            ) == "how are you"
        )
        #expect(
            AppleSpeechService.remainingVolatileSuffix(
                previousVolatile: "hello world",
                finalizedChunk: "Hello, world."
            ) == ""
        )
        #expect(
            AppleSpeechService.remainingVolatileSuffix(
                previousVolatile: "completely unrelated words",
                finalizedChunk: "hello world"
            ) == ""
        )
    }

    @Test("FlowBarController streaming card dimensions grow monotonically within a session and never jitter smaller")
    func controllerStreamingDimensionsAreMonotonicWithinSession() async throws {
        let previousSetting = LiveStreamingSettings.isEnabled()
        LiveStreamingSettings.setEnabled(true)
        defer { LiveStreamingSettings.setEnabled(previousSetting) }

        let audio = FakeAudioCapture()
        let speech = FakeSpeechService(finalText: "Done.")
        let target = FakeTargetCapture(stubTarget: TargetApplication(bundleIdentifier: "com.apple.Notes", processIdentifier: 78))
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

        // Emit a longer committed caption first -> expands to high-water width/height.
        await speech.emitPartial(SpeechPartialUpdate(
            committedText: "Most people spend at least a third of their lives being bored in meetings",
            volatileText: ""
        ))
        for _ in 0..<50 {
            if await coordinator.currentLiveTranscript()?.sequence == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await controller.pollOnce()
        let expandedWidth = controller.currentPillWidth
        let expandedHeight = controller.currentPillHeight
        #expect(expandedWidth > VisualizerMath.dictationWidth)

        // Emit a shorter revision in the same session -> pill must NOT jitter/shrink smaller.
        await speech.emitPartial(SpeechPartialUpdate(
            committedText: "Most people",
            volatileText: ""
        ))
        for _ in 0..<50 {
            if await coordinator.currentLiveTranscript()?.sequence == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await controller.pollOnce()
        #expect(controller.currentPillWidth == expandedWidth)
        #expect(controller.currentPillHeight == expandedHeight)

        await coordinator.finish(sessionID)
        await controller.pollOnce()
    }
}
