//
//  Phase5FlowBarTests.swift
//  OtoTests
//
//  Targeted unit tests for Phase 5.1–5.3:
//  - StreamingWordRevealTracker scroll alignment (including repeated-word collisions)
//  - LiveTranscriptStabilizer CJK/Thai tokenization & transient empty-partial guard
//  - CatcherText CJK character limit
//  - MorphGeometry.rect origin interpolation
//  - OtoPalette Mutex-backed highContrastOverride thread safety
//  - PillLayers redundant capsuleMask removal while preserving inkMaskIsCapsule(),
//    darkAqua glass appearance, shine frame sync, and drag threshold
//  - StreamingCaptionLayout RTL, .natural alignment, newline/CJK joining, caching
//  - PermissionCardView.cancelMorph() cleanup
//  - FlowBarController transient empty-partial hold & streaming state
//

import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Oto

@MainActor
@Suite(.serialized)
struct Phase5FlowBarTests {

    // MARK: - StreamingWordRevealTracker scroll alignment & CJK

    @Test("alignOverlap prefers strictly better scroll shift even when index 0 collides")
    func alignOverlapHandlesRepeatedWordScrollCollision() {
        let prev = ["the", "cat", "the", "dog", "ran", "fast"]
        let curr = ["the", "dog", "ran", "fast", "away"]
        let (shift, matched) = StreamingWordRevealTracker.alignOverlap(previous: prev, current: curr)
        #expect(shift == 2)
        #expect(matched == 4)

        // Even when directMatches >= 2 ("the" at 0 and 2), a longer shift wins.
        let prev2 = ["the", "foo", "the", "bar", "the", "baz", "qux"]
        let curr2 = ["the", "bar", "the", "baz", "qux", "end"]
        let (shift2, matched2) = StreamingWordRevealTracker.alignOverlap(previous: prev2, current: curr2)
        #expect(shift2 == 2)
        #expect(matched2 == 5)
    }

    @Test("alignOverlap keeps shift == 0 for normal appends and in-place edits")
    func alignOverlapKeepsUnshiftedForInPlaceEdits() {
        let prev = ["it", "shows", "the", "hesitation"]
        let curr = ["It", "showed", "the", "hesitation,", "today"]
        let (shift, matched) = StreamingWordRevealTracker.alignOverlap(previous: prev, current: curr)
        #expect(shift == 0)
        #expect(matched == 4)
    }

    @Test("StreamingWordRevealTracker tokenizes and joins CJK without bogus spaces")
    func revealTrackerHandlesCJKWithoutSpaces() {
        var tracker = StreamingWordRevealTracker()
        _ = tracker.update(text: "こんにちは世界", now: 1.0, reduceMotion: false)
        // Initial burst caps to trailing 3 characters on long CJK utterance.
        #expect(tracker.settledText == "こんにち")
        #expect(tracker.revealingText == "は世界")
        #expect(!tracker.settledText.contains(" "))
        #expect(!tracker.revealingText.contains(" "))

        // Append after settle: only new character animates in.
        _ = tracker.update(text: "こんにちは世界よ", now: 1.3, reduceMotion: false)
        #expect(tracker.settledText == "こんにちは世界")
        #expect(tracker.revealingText == "よ")
    }

    // MARK: - LiveTranscriptStabilizer CJK & transient empty dip

    @Test("LiveTranscriptStabilizer handles CJK per character and joins without spaces")
    func stabilizerHandlesCJKAndJoining() {
        var stabilizer = LiveTranscriptStabilizer()
        let sid = UUID()

        let r1 = stabilizer.ingest(LiveTranscriptSnapshot(
            sessionID: sid, committedText: "", volatileText: "こんにちは", sequence: 1
        ))
        // 5 CJK chars: 3 chars are 2+ behind the live frontier -> shown immediately without spaces.
        #expect(r1.volatile == "こんに")
        #expect(!r1.volatile.contains(" "))

        let r2 = stabilizer.ingest(LiveTranscriptSnapshot(
            sessionID: sid, committedText: "", volatileText: "こんにちは世界", sequence: 2
        ))
        #expect(r2.volatile == "こんにちは")
        #expect(!r2.volatile.contains(" "))

        // LiveTranscriptSnapshot.combinedText avoids spaces between spaceless scripts.
        let snap = LiveTranscriptSnapshot(
            sessionID: sid, committedText: "今日は", volatileText: "いい天気", sequence: 3
        )
        #expect(snap.combinedText == "今日はいい天気")
    }

    @Test("LiveTranscriptStabilizer holds steady on a single transient empty partial")
    func stabilizerGuardsTransientEmptyPartial() {
        var stabilizer = LiveTranscriptStabilizer()
        let sid = UUID()

        _ = stabilizer.ingest(LiveTranscriptSnapshot(
            sessionID: sid, committedText: "Hello world", volatileText: "", sequence: 1
        ))
        let held = stabilizer.ingest(LiveTranscriptSnapshot(
            sessionID: sid, committedText: "", volatileText: "", sequence: 2
        ))
        #expect(held.committed == "Hello world")
        #expect(stabilizer.hasPendingUpdate)

        // Second consecutive empty partial clears cleanly.
        let cleared = stabilizer.ingest(LiveTranscriptSnapshot(
            sessionID: sid, committedText: "", volatileText: "", sequence: 3
        ))
        #expect(cleared.committed.isEmpty)
        #expect(cleared.volatile.isEmpty)
        #expect(!stabilizer.hasPendingUpdate)
    }

    // MARK: - CatcherText CJK char cap & CatcherPalette

    @Test("CatcherText enforces charLimit for spaceless CJK/Thai transcripts")
    func catcherTextEnforcesCharLimitForCJK() {
        let shortCJK = String(repeating: "あ", count: CatcherText.charLimit)
        #expect(!CatcherText.isOverLimit(shortCJK))
        #expect(CatcherText.displayWords(shortCJK) == shortCJK)

        let longCJK = String(repeating: "あ", count: CatcherText.charLimit + 25)
        #expect(CatcherText.isOverLimit(longCJK))
        let display = CatcherText.displayWords(longCJK)
        #expect(display.hasSuffix("…"))
        #expect(display.count == CatcherText.charLimit + 1)
    }

    @Test("CatcherPalette provides crisp white foreground on dark and light Copy button")
    func catcherCopyForegroundContract() {
        #expect(CatcherPalette.dark.copyForeground == .white)
        #expect(CatcherPalette.light.copyForeground == .white)
        #expect(CatcherPalette.dark.copyOpacity == 0.35)
        #expect(CatcherPalette.light.copyOpacity == 1.0)
    }

    // MARK: - MorphGeometry origin interpolation

    @Test("MorphGeometry.rect smoothly interpolates center X and anchor edge when origins differ")
    func morphGeometryInterpolatesOrigins() {
        let pill = NSRect(x: 100, y: 800, width: 80, height: 26)
        let card = NSRect(x: 200, y: 600, width: 464, height: 168)

        let startTop = MorphGeometry.rect(pill: pill, card: card, position: .top, progress: 0)
        #expect(abs(startTop.midX - pill.midX) < 0.001)
        #expect(abs(startTop.maxY - pill.maxY) < 0.001)
        #expect(startTop.size == pill.size)

        let midTop = MorphGeometry.rect(pill: pill, card: card, position: .top, progress: 0.5)
        #expect(abs(midTop.midX - (pill.midX + card.midX) / 2) < 0.001)
        #expect(abs(midTop.maxY - (pill.maxY + card.maxY) / 2) < 0.001)

        let endTop = MorphGeometry.rect(pill: pill, card: card, position: .top, progress: 1)
        #expect(endTop == card)

        let startBottom = MorphGeometry.rect(pill: pill, card: card, position: .bottom, progress: 0)
        #expect(abs(startBottom.midX - pill.midX) < 0.001)
        #expect(abs(startBottom.minY - pill.minY) < 0.001)

        let endBottom = MorphGeometry.rect(pill: pill, card: card, position: .bottom, progress: 1)
        #expect(endBottom == card)
    }

    // MARK: - OtoPalette Mutex thread-safety

    @Test("OtoPalette.NS.highContrastOverride is safe under concurrent access")
    func otoPaletteHighContrastOverrideIsThreadSafe() async {
        let previous = OtoPalette.NS.highContrastOverride
        defer { OtoPalette.NS.highContrastOverride = previous }

        await withTaskGroup(of: Void.self) { group in
            for i in 0..<24 {
                group.addTask {
                    for j in 0..<50 {
                        let flag = (i + j) % 2 == 0
                        OtoPalette.NS.highContrastOverride = flag
                        _ = OtoPalette.NS.highContrastOverride
                    }
                }
            }
        }
        OtoPalette.NS.highContrastOverride = true
        #expect(OtoPalette.white(OtoPalette.NS.ink, for: .darkAqua, highContrastOverride: true) == 1.0)
        #expect(OtoPalette.white(OtoPalette.NS.ink, for: .aqua, highContrastOverride: true) == 0.0)
    }

    // MARK: - PillLayers mask cleanup, darkAqua glass, shine sync, drag threshold

    @Test("PillLayers removes redundant tintGradient mask while preserving inkMaskIsCapsule and darkAqua glass")
    func pillLayersMaskAndAppearanceContracts() {
        let pill = PillContentView(frame: NSRect(
            x: 0, y: 0, width: VisualizerMath.dictationWidth, height: VisualizerMath.pillHeight
        ))
        pill.layout(width: VisualizerMath.dictationWidth)

        #expect(!pill.hasRedundantTintMask())
        #expect(pill.inkMaskIsCapsule())
        #expect(pill.glassIsDarkAqua())
        #expect(PillContentView.dragThreshold == 3.0)

        // Effective opacity at graphite waist with scrim + waist ramp provides
        // strong contrast against white Light-Mode backgrounds even before glass darkening.
        let effectiveWaistOpacity = 1.0 - (1.0 - PillChrome.scrimAlpha) * (1.0 - PillPalette.waistAlpha)
        #expect(effectiveWaistOpacity >= 0.5)
    }

    @Test("PillContentView keeps shineLabel frame synced with label during work layout changes")
    func pillWorkShineFrameStaysSyncedOnResize() {
        let text = "Formalizing"
        let baseW = VisualizerMath.workPillWidth(textWidth: VisualizerMath.measureWorkText(text))
        let pill = PillContentView(frame: NSRect(x: 0, y: 0, width: baseW, height: VisualizerMath.pillHeight))
        pill.show(visual: .work)
        pill.layout(width: baseW)
        pill.update(level: 0, time: 0.3, text: text, centerText: false, reduceMotion: false)
        #expect(pill.shineOverlayFrame() == pill.workLayoutFrames().label)

        // Shrink/expand width mid-morph: shineLabel frame must track label.frame.
        pill.layout(width: baseW + 24)
        #expect(pill.shineOverlayFrame() == pill.workLayoutFrames().label)
    }

    // MARK: - StreamingCaptionLayout RTL, newline, CJK, caching

    @Test("StreamingCaptionLayout supports RTL, .natural alignment, newline/CJK joining, and caching")
    func streamingCaptionLayoutRTLNewlineCJKAndCaching() {
        #expect(StreamingCaptionLayout.isRTL("مرحبا بالعالم"))
        #expect(StreamingCaptionLayout.isRTL("שלום עולם"))
        #expect(!StreamingCaptionLayout.isRTL("Hello world"))
        #expect(!StreamingCaptionLayout.isRTL("日本語テスト"))

        let rtlStyle = StreamingCaptionLayout.paragraphStyle(for: "مرحبا بالعالم")
        #expect(rtlStyle.alignment == .natural)
        #expect(rtlStyle.baseWritingDirection == .rightToLeft)

        let ltrStyle = StreamingCaptionLayout.paragraphStyle(for: "Hello world")
        #expect(ltrStyle.alignment == .natural)
        #expect(ltrStyle.baseWritingDirection == .leftToRight)

        let newlineJoin = StreamingCaptionLayout.joinForDisplay(committed: "Line 1\n", volatile: "Line 2")
        #expect(newlineJoin.combined == "Line 1\nLine 2")

        let cjkJoin = StreamingCaptionLayout.joinForDisplay(committed: "今日は", volatile: "晴れです")
        #expect(cjkJoin.combined == "今日は晴れです")

        // Memoization returns identical metrics.
        let m1 = StreamingCaptionLayout.measure(committed: "Testing memoized", volatile: "layout path")
        let m2 = StreamingCaptionLayout.measure(committed: "Testing memoized", volatile: "layout path")
        #expect(m1 == m2)
        #expect(m1.pillHeight <= 88)
    }

    // MARK: - PermissionCardView cleanup

    @Test("PermissionCardView.cancelMorph clears active morph animation cleanly")
    func permissionCardCancelMorphCleansUp() {
        let card = PermissionCardView(onGrant: nil)
        let pill = NSRect(x: 100, y: 100, width: VisualizerMath.dictationWidth, height: VisualizerMath.pillHeight)
        let target = NSRect(x: 0, y: 100, width: card.contentWidth(), height: PermissionCardView.height)

        card.morph(from: pill, card: target, position: .top, reduceMotion: false)
        #expect(card.hasActiveMorphAnimation())

        card.cancelMorph()
        #expect(!card.hasActiveMorphAnimation())
        #expect(card.layer?.mask == nil)
    }

    // MARK: - FlowBarController transient empty partial

    @Test("FlowBarController disarms analyzer during streaming and holds caption across single transient empty partial")
    func controllerDisarmsAnalyzerAndHoldsSingleEmptyPartial() async throws {
        let previousSetting = LiveStreamingSettings.isEnabled()
        LiveStreamingSettings.setEnabled(true)
        defer { LiveStreamingSettings.setEnabled(previousSetting) }

        let audio = FakeAudioCapture()
        let speech = FakeSpeechService(finalText: "Done.")
        let target = FakeTargetCapture(stubTarget: TargetApplication(bundleIdentifier: "com.apple.Notes", processIdentifier: 99))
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

        // Before any words arrive: analyzer is armed for bars.
        await controller.pollOnce()
        #expect(controller.isAnalyzerArmed)

        // Emit live partial -> streaming replaces bars, analyzer disarms!
        await speech.emitPartial(SpeechPartialUpdate(
            committedText: "Most people spend at least a third of their lives being bored",
            volatileText: ""
        ))
        for _ in 0..<50 {
            if await coordinator.currentLiveTranscript()?.sequence == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await controller.pollOnce()
        let expandedWidth = controller.currentPillWidth
        #expect(expandedWidth > VisualizerMath.dictationWidth)
        #expect(!controller.isAnalyzerArmed)

        // Single transient empty partial routed through stabilizer must hold steady.
        let state = await coordinator.state
        let projection = FlowBarProjection.project(state, recoveryAvailable: false)
        controller.model.updateLiveTranscript(LiveTranscriptSnapshot(
            sessionID: sessionID, committedText: "", volatileText: "", sequence: 2
        ))
        let held = controller.resolveStreamingMetrics(state: state, projection: projection)
        #expect(held != nil)
        #expect(held?.visibleCommitted.contains("Most people") == true)

        // Second consecutive empty partial clears cleanly.
        controller.model.updateLiveTranscript(LiveTranscriptSnapshot(
            sessionID: sessionID, committedText: "", volatileText: "", sequence: 3
        ))
        let cleared = controller.resolveStreamingMetrics(state: state, projection: projection)
        #expect(cleared == nil)

        await coordinator.finish(sessionID)
        await controller.pollOnce()
    }
}
