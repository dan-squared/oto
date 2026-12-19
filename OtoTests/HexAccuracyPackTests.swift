//
//  HexAccuracyPackTests.swift
//  OtoTests
//
//  Unit & integration tests for the 6 high-value accuracy/audio upgrades
//  adapted from anomalyco/hex (MIT License):
//  1. Speech-aware Release Tail (`ReleaseTailPolicy` / `ReleaseTailTracker`)
//  2. Active-Window AX Screen Vocabulary (`ScreenVocabulary`)
//  3. Sound-Alike Dictionary Matching (`SoundAlikeVocabulary`)
//  4. Built-in Tech Terms & Spoken Acronyms (`TechTermsCorrector`)
//  5. Learn from Corrections (`CorrectionLearner`)
//  6. AirPods Stereo HFP (`AirPodsStereoService` with fake `BluetoothStereoHAL`)
//

import CoreAudio
import Foundation
import Synchronization
import Testing
@testable import Oto

@Suite("Hex Accuracy Pack & AirPods Stereo HFP")
struct HexAccuracyPackTests {

    // MARK: - 1. Release Tail

    @Test("ReleaseTailPolicy drains quickly after pre-release silence, keeps base tail, and extends for trailing speech")
    func releaseTailPolicyDecisions() {
        let policy = ReleaseTailPolicy()

        // Already quiet ≥60 ms before release on ≥250 ms clip: waits through 40 ms min tail, then stops.
        #expect(policy.decide(
            elapsedSinceReleaseMs: 20,
            totalRecordedMs: 500,
            trailingQuietMs: 120,
            hadSpeechBeforeRelease: true,
            speechAfterRelease: false
        ) == .wait(growing: false))
        #expect(policy.decide(
            elapsedSinceReleaseMs: 40,
            totalRecordedMs: 500,
            trailingQuietMs: 120,
            hadSpeechBeforeRelease: true,
            speechAfterRelease: false
        ) == .stopNow)

        // Normal release (spoke right up to release): waits until baseTailMs (140 ms).
        #expect(policy.decide(
            elapsedSinceReleaseMs: 100,
            totalRecordedMs: 600,
            trailingQuietMs: 20,
            hadSpeechBeforeRelease: true,
            speechAfterRelease: false
        ) == .wait(growing: false))
        #expect(policy.decide(
            elapsedSinceReleaseMs: 140,
            totalRecordedMs: 640,
            trailingQuietMs: 20,
            hadSpeechBeforeRelease: true,
            speechAfterRelease: false
        ) == .stopNow)

        // Speech continues past release: grows past 140 ms until 60 ms quiet arrives or 360 ms cap hits.
        #expect(policy.decide(
            elapsedSinceReleaseMs: 200,
            totalRecordedMs: 700,
            trailingQuietMs: 20,
            hadSpeechBeforeRelease: true,
            speechAfterRelease: true
        ) == .wait(growing: true))
        #expect(policy.decide(
            elapsedSinceReleaseMs: 240,
            totalRecordedMs: 740,
            trailingQuietMs: 60,
            hadSpeechBeforeRelease: true,
            speechAfterRelease: true
        ) == .stopNow)
        #expect(policy.decide(
            elapsedSinceReleaseMs: 360,
            totalRecordedMs: 860,
            trailingQuietMs: 0,
            hadSpeechBeforeRelease: true,
            speechAfterRelease: true
        ) == .stopNow)
    }

    @Test("ReleaseTailTracker tracks pre- and post-release speech frames accurately")
    func releaseTailTrackerLifecycle() {
        var tracker = ReleaseTailTracker()
        tracker.observeBuffer(peak: 0.25, durationMs: 200)
        tracker.observeBuffer(peak: 0.002, durationMs: 100)
        tracker.markReleased()
        tracker.observeBuffer(peak: 0.002, durationMs: 40)
        #expect(tracker.decision(elapsedSinceReleaseMs: 40) == .stopNow)

        tracker.reset()
        tracker.observeBuffer(peak: 0.20, durationMs: 300)
        tracker.markReleased()
        tracker.observeBuffer(peak: 0.18, durationMs: 80)
        #expect(tracker.speechAfterRelease)
        #expect(tracker.decision(elapsedSinceReleaseMs: 160) == .wait(growing: true))
        tracker.observeBuffer(peak: 0.001, durationMs: 60)
        #expect(tracker.decision(elapsedSinceReleaseMs: 220) == .stopNow)
    }

    // MARK: - 2. Active-Window Screen Vocabulary

    @Test("ScreenVocabulary extracts identifiers, acronyms, and names while filtering UI chrome and units")
    func screenVocabularyExtraction() {
        let text = """
        Sidebar Settings Recent INFO ERROR
        Reviewing DictationCoordinator.swift with Krzysztof about Supabase and API latency under 100ms at 1080p.
        Check https://example.com/PathName and hi@example.com for GPT4 benchmarks.
        """
        let terms = ScreenVocabulary.extract(
            from: text,
            documentNames: ["DictationCoordinator.swift — Oto"],
            excluding: ["Supabase"]
        )

        #expect(terms.contains("DictationCoordinator"))
        #expect(terms.contains("Krzysztof"))
        #expect(terms.contains("API"))
        #expect(terms.contains("GPT4"))
        #expect(!terms.contains("Supabase"))   // excluded as already known
        #expect(!terms.contains("Sidebar"))    // UI stopword
        #expect(!terms.contains("Settings"))   // UI stopword
        #expect(!terms.contains("INFO"))       // log level stopword
        #expect(!terms.contains("100ms"))      // unit measurement
        #expect(!terms.contains("1080p"))      // unit measurement
        #expect(!terms.contains("PathName"))   // inside URL
        #expect(terms.count <= ScreenVocabulary.maxTerms)
    }

    // MARK: - 3. Sound-Alike Dictionary Matching

    @Test("SoundAlikeVocabulary fixes sound-alike names, diacritics, and split compounds safely")
    func soundAlikeMatching() {
        let terms = ["Vercel", "Geoff", "Žofie", "Supabase", "HiveMind", "kubectl"]

        #expect(
            SoundAlikeVocabulary.apply(terms: terms, to: "We deployed on Versal yesterday.")
                == "We deployed on Vercel yesterday."
        )
        #expect(
            SoundAlikeVocabulary.apply(terms: terms, to: "Ask Jeff's team and Zofie about it.")
                == "Ask Geoff's team and Žofie about it."
        )
        #expect(
            SoundAlikeVocabulary.apply(terms: terms, to: "Connect to super base and hive mind via cube cuttle.")
                == "Connect to Supabase and HiveMind via kubectl."
        )

        // Safety: never alters sentence-start words, URLs, or backtick code.
        #expect(
            SoundAlikeVocabulary.apply(terms: terms, to: "Versal is fast and `super base` stays untouched.")
                == "Versal is fast and `super base` stays untouched."
        )
        #expect(
            SoundAlikeVocabulary.apply(terms: terms, to: "Visit https://versal.example.com/Jeff today.")
                == "Visit https://versal.example.com/Jeff today."
        )
    }

    // MARK: - 4. Built-in Tech Terms & Spoken Acronyms

    @Test("TechTermsCorrector joins spoken letters and fixes unambiguous tech terms without touching real words or URLs")
    func techTermsNormalization() {
        #expect(
            TechTermsCorrector.apply(to: "Check the a p i and p r s on github for Air P O D stereo.")
                == "Check the API and PRs on GitHub for AirPods stereo."
        )
        #expect(
            TechTermsCorrector.apply(to: "Set up c i c d for swiftui on macos with A. P. I. keys.")
                == "Set up CI/CD for SwiftUI on macOS with API keys."
        )

        // Never touches ambiguous English words, URLs, or inline code.
        #expect(
            TechTermsCorrector.apply(to: "Run cd to check ram id os and `github` at https://github.com/a")
                == "Run cd to check ram id os and `github` at https://github.com/a"
        )

        // User dictionary spelling overrides built-in capitalization.
        #expect(
            TechTermsCorrector.apply(to: "Check github today", userVocabulary: ["Github"])
                == "Check Github today"
        )
    }

    // MARK: - 5. Learn from Corrections

    @Test("CorrectionLearner extracts high-confidence name/tech fixes inside the inserted span only")
    func correctionLearnerExtraction() {
        let baseline = "Notes: We deployed to Versal using super base."
        let inserted = "We deployed to Versal using super base."
        let edited = "Notes: We deployed to Vercel using Supabase."

        let learned = CorrectionLearner.extractCorrections(
            baseline: baseline,
            inserted: inserted,
            edited: edited
        )
        #expect(learned == [
            LearnedCorrection(spoken: "Versal", replacement: "Vercel"),
            LearnedCorrection(spoken: "super base", replacement: "Supabase"),
        ])

        // Ordinary lowercase prose edit teaches nothing.
        let proseEdit = CorrectionLearner.extractCorrections(
            baseline: "We shipped the quick update.",
            inserted: "We shipped the quick update.",
            edited: "We shipped the fast patch."
        )
        #expect(proseEdit.isEmpty)

        // Sentence-start capitalization alone teaches nothing.
        let startCap = CorrectionLearner.extractCorrections(
            baseline: "hello world today.",
            inserted: "hello world today.",
            edited: "Hello world today."
        )
        #expect(startCap.isEmpty)

        // Edit outside the inserted span teaches nothing.
        let outsideEdit = CorrectionLearner.extractCorrections(
            baseline: "From Versal: hello there.",
            inserted: "hello there.",
            edited: "From Vercel: hello there."
        )
        #expect(outsideEdit.isEmpty)

        // Existing rule is not re-learned.
        let existing = [DictionaryRule(spoken: "Versal", replacement: "Vercel")]
        let deduped = CorrectionLearner.extractCorrections(
            baseline: baseline,
            inserted: inserted,
            edited: edited,
            existingRules: existing
        )
        #expect(deduped == [LearnedCorrection(spoken: "super base", replacement: "Supabase")])
    }

    @Test("CorrectionLearner locates inserted text after SmartSpacing adaptation")
    func correctionLearnerSpacingVariants() {
        // Field holds the adapted text: first letter lowercased mid-sentence
        // AND trailing period stripped. `inserted` is the pre-adaptation
        // text the coordinator passes to the watcher.
        let baseline = "Notes: we deployed to Versal using super base"
        let inserted = "We deployed to Versal using super base."
        let edited = "Notes: we deployed to Vercel using Supabase"
        let learned = CorrectionLearner.extractCorrections(
            baseline: baseline,
            inserted: inserted,
            edited: edited
        )
        #expect(learned == [
            LearnedCorrection(spoken: "Versal", replacement: "Vercel"),
            LearnedCorrection(spoken: "super base", replacement: "Supabase"),
        ])

        // Needle set: verbatim first, case flips, period-stripped combos,
        // deduped; empty/whitespace-only inserts yield nothing.
        #expect(CorrectionLearner.insertNeedles("Hello world.") == [
            "Hello world.", "Hello world", "hello world.", "hello world",
        ])
        #expect(CorrectionLearner.insertNeedles("hello").contains("Hello"))
        #expect(CorrectionLearner.insertNeedles("   ").isEmpty)
        #expect(CorrectionLearner.insertNeedles("Wait..").allSatisfy { $0.hasSuffix("..") })
    }

    // MARK: - 6. AirPods Stereo HFP

    private final class FakeBluetoothStereoHAL: BluetoothStereoHAL, @unchecked Sendable {
        var target: BluetoothHeadsetTarget?
        var alive = true
        var failWarmHold = false
        private(set) var stereoHistory: [(AudioObjectID, Bool)] = []
        private(set) var warmHeldIDs: Set<AudioObjectID> = []

        func currentBluetoothInputTarget() -> BluetoothHeadsetTarget? { target }
        func isAlive(_ deviceID: AudioObjectID) -> Bool { alive }

        func setStereoHFP(outputID: AudioObjectID, enabled: Bool) -> Bool {
            stereoHistory.append((outputID, enabled))
            return true
        }

        func holdWarmInput(inputID: AudioObjectID) -> Bool {
            guard !failWarmHold else { return false }
            warmHeldIDs.insert(inputID)
            return true
        }

        func releaseWarmInput(inputID: AudioObjectID) {
            warmHeldIDs.remove(inputID)
        }
    }

    @Test("AirPodsStereoService engages when enabled & capable, defers release during dictation, and restores on shutdown")
    func airPodsStereoLifecycle() async {
        let hal = FakeBluetoothStereoHAL()
        hal.target = BluetoothHeadsetTarget(
            inputID: 101,
            outputID: 102,
            inputUID: "airpods-in",
            outputUID: "airpods-out",
            stereoHFPCapable: true
        )
        let enabled = Mutex(false)
        let service = AirPodsStereoService(
            hal: hal,
            enabledProvider: { enabled.withLock { $0 } },
            observeSleep: false
        )

        // Disabled -> never engages.
        service.reconcileSync()
        #expect(!service.isEngaged)
        #expect(hal.stereoHistory.isEmpty)

        // Enabled -> engages Stereo HFP + warm hold.
        enabled.withLock { $0 = true }
        service.reconcileSync()
        #expect(service.isEngaged)
        #expect(hal.warmHeldIDs == [101])
        #expect(hal.stereoHistory.last?.0 == 102 && hal.stereoHistory.last?.1 == true)

        // Turning off mid-dictation defers release until dictation finishes.
        service.noteDictationStarted()
        enabled.withLock { $0 = false }
        service.reconcileSync()
        #expect(service.isEngaged)

        service.noteDictationFinished()
        try? await Task.sleep(for: .milliseconds(30))
        #expect(!service.isEngaged)
        #expect(hal.warmHeldIDs.isEmpty)
        #expect(hal.stereoHistory.last?.0 == 102 && hal.stereoHistory.last?.1 == false)

        // Re-engage then verify synchronous shutdown restores A2DP cleanly.
        enabled.withLock { $0 = true }
        service.reconcileSync()
        #expect(service.isEngaged)
        service.shutdownSync()
        #expect(!service.isEngaged)
        #expect(hal.warmHeldIDs.isEmpty)
    }

    @Test("AirPodsStereoService reverts Stereo HFP if warm input hold fails")
    func airPodsStereoRevertsOnWarmHoldFailure() {
        let hal = FakeBluetoothStereoHAL()
        hal.target = BluetoothHeadsetTarget(
            inputID: 201,
            outputID: 202,
            inputUID: "airpods-in",
            outputUID: "airpods-out",
            stereoHFPCapable: true
        )
        hal.failWarmHold = true
        let service = AirPodsStereoService(
            hal: hal,
            enabledProvider: { true },
            observeSleep: false
        )

        service.reconcileSync()
        #expect(!service.isEngaged)
        #expect(hal.stereoHistory.count == 2)
        #expect(hal.stereoHistory[0].1 == true)
        #expect(hal.stereoHistory[1].1 == false)
    }

    // MARK: - End-to-End Coordinator Integration

    @MainActor
    @Test("DictationCoordinator applies ephemeral ScreenVocabulary + SoundAlike + TechTerms automatically")
    func coordinatorIntegratesScreenVocabSoundAlikeAndTechTerms() async throws {
        let audio = FakeAudioCapture()
        let speech = FakeSpeechService(
            finalText: "um ask Jeff about the a p i on Air P O D stereo"
        )
        let target = FakeTargetCapture(
            stubTarget: TargetApplication(bundleIdentifier: "com.apple.Notes", processIdentifier: 99)
        )
        let inserter = FakeTextInsertion(result: .inserted)
        let coordinator = DictationCoordinator(
            audio: audio,
            speech: speech,
            targetService: target,
            inserter: inserter,
            history: nil,
            microphoneAccessOverride: { true },
            speechCleanupProvider: { .default },
            localeProvider: { Locale(identifier: "en_US") },
            screenVocabularyProvider: { _, _ in ["Geoff"] }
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

        let inserted = await inserter.calls.last?.text
        #expect(inserted == "Ask Geoff about the API on AirPods stereo.")
    }
}
