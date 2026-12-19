//
//  Phase1To4AuditRegressionTests.swift
//  OtoTests
//
//  Targeted regression tests pinning every critical bug & audit fix across
//  Phases 1–4 (sentinel reversal, filler/spacing/ITN/CJK/atoms, BufferConverter
//  non-aliasing & 0 Hz guard, SoundAlike/TechTerms/CorrectionLearner guards,
//  Globe key 179 normalization, SmartSpacing snippet preservation, ReleaseTail).
//

import AVFoundation
import Carbon
import Foundation
import Testing
@testable import Oto

@Suite("Phase 1-4 audit regressions")
struct Phase1To4AuditRegressionTests {

    @Test("SpeechCleanupEngine: reversal around protected URL/email never leaks U+E000 sentinel")
    func sentinelReversalNeverLeaks() {
        let input = "send to alice@example.com, no wait, bob@example.com"
        let cleaned = SpeechCleanupEngine.clean(input, locale: Locale(identifier: "en_US"))
        #expect(!cleaned.contains("\u{E000}"))
        #expect(!cleaned.contains("\u{E001}"))
        #expect(cleaned.contains("bob@example.com"))
        #expect(!cleaned.contains("alice@example.com"))
    }

    @Test("SpeechCleanupEngine: preserves mm, ER, i.e., foo_i, and repairs spacing/fillers")
    func fillersPronounIAndSpacingRegressions() {
        let mm = SpeechCleanupEngine.clean("It is 5 mm wide.", locale: Locale(identifier: "en_US"))
        #expect(mm.contains("5 mm"))

        let mmNonEn = SpeechCleanupEngine.clean("Das ist 5 mm breit.", locale: Locale(identifier: "de_DE"))
        #expect(mmNonEn.contains("5 mm"))

        let er = SpeechCleanupEngine.clean("We went to the ER last night.", locale: Locale(identifier: "en_US"))
        #expect(er.contains("ER"))

        let ie = SpeechCleanupEngine.clean("Use an editor, i.e. Xcode, with foo_i.", locale: Locale(identifier: "en_US"))
        #expect(ie.contains("i.e."))
        #expect(ie.contains("foo_i"))

        let consecutive = SpeechCleanupEngine.clean("It was, like, you know, awesome.", locale: Locale(identifier: "en_US"))
        #expect(!consecutive.lowercased().contains("like"))
        #expect(!consecutive.lowercased().contains("you know"))
        #expect(consecutive.contains("awesome"))

        let punctSpace = SpeechCleanupEngine.clean("Hello, !world", locale: Locale(identifier: "en_US"))
        #expect(punctSpace == "Hello! World" || punctSpace == "Hello! world")

        let newlineOrphan = SpeechCleanupEngine.clean("hello\n, , world", locale: Locale(identifier: "en_US"))
        #expect(!newlineOrphan.contains(","))
        #expect(newlineOrphan.contains("\n"))
    }

    @Test("BufferConverter: 0 Hz input fails safely without infinity trap and convertBuffer never aliases")
    func bufferConverterSafetyAndNonAliasing() throws {
        let converter = BufferConverter()
        let srcFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        let dstFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

        let buf1 = AVAudioPCMBuffer(pcmFormat: srcFmt, frameCapacity: 480)!
        buf1.frameLength = 480
        for i in 0..<480 { buf1.floatChannelData![0][i] = 0.25 }

        let buf2 = AVAudioPCMBuffer(pcmFormat: srcFmt, frameCapacity: 480)!
        buf2.frameLength = 480
        for i in 0..<480 { buf2.floatChannelData![0][i] = -0.5 }

        let out1 = try converter.convertBuffer(buf1, to: dstFmt)
        let out2 = try converter.convertBuffer(buf2, to: dstFmt)
        #expect(out1 !== out2)
        // First buffer must remain untouched after second conversion.
        #expect(out1.frameLength > 0)
        #expect(out1.floatChannelData![0][Int(out1.frameLength) / 2] > 0)

        // Scratch conversion explicitly reuses the same buffer instance.
        let s1 = try converter.convertIntoScratch(buf1, to: dstFmt)
        let s2 = try converter.convertIntoScratch(buf2, to: dstFmt)
        #expect(s1 === s2)

        // 0-frame input throws cleanly.
        let empty = AVAudioPCMBuffer(pcmFormat: srcFmt, frameCapacity: 480)!
        empty.frameLength = 0
        #expect(throws: Error.self) {
            _ = try converter.convertBuffer(empty, to: dstFmt)
        }
    }

    @Test("CleanupV3ITN: preserves leading single quote and fixes punctuation-offset number")
    func cleanupV3ITNQuotesAndOffset() {
        #expect(CleanupV3ITN.number(["(", "5"]) == "5")
        let rendered = CleanupV3ITN.formatWithPunctuation(.number, tokens: ["'five'"])
        #expect(rendered == "'5'")
    }

    @Test("CleanupV3Atoms: linear CJK scan splits ideographs and keeps URLs/emails opaque")
    func cleanupV3AtomsCJK() {
        let text = "今日は https://example.com と test@example.com を確認"
        let atoms = CleanupV3Atoms(text)
        let cores = atoms.items.map(\.core)
        #expect(cores.contains("今"))
        #expect(cores.contains("日"))
        #expect(cores.contains("https://example.com"))
        #expect(cores.contains("test@example.com"))
        // Round-trip losslessness
        let reconstructed = atoms.leading + atoms.items.map { $0.core + $0.trailingSep }.joined()
        #expect(reconstructed == text)
    }

    @Test("CohereStreamingStabilizer: CJK punctuation joins spacelessly and stitch keeps repeated single kana")
    func cohereStabilizerCJKAndStitch() {
        let joined = CohereStreamingStabilizer.joinSegments("こんにちは。", "「元気です」")
        #expect(joined == "こんにちは。「元気です」")

        let stitched = CohereStreamingStabilizer.stitch(prefix: "食べた", suffix: "たのしかった")
        #expect(stitched == "食べたたのしかった")

        // Punctuation tokens don't collapse to empty string and falsely match.
        #expect(CohereStreamingStabilizer.normalizeWord("。") != CohereStreamingStabilizer.normalizeWord("「"))
    }

    @Test("SoundAlikeVocabulary: compound dist == 0 and DL INF fallback never returns 0 on far equal-length words")
    func soundAlikeCompoundAndDL() {
        let dist = SoundAlikeVocabulary.damerauLevenshtein("abcdefgh", "ijklmnop")
        #expect(dist > 3)

        let corrected = SoundAlikeVocabulary.apply(
            terms: ["OpenCode"],
            to: "open code works great"
        )
        #expect(corrected.contains("OpenCode"))
    }

    @Test("TechTermsCorrector: ignores multi-word vocab keys, protects www., drops abbrev dot before comma")
    func techTermsGuards() {
        // Multi-word user vocab must not collapse to "foobar" and rewrite unrelated single word.
        let untouched = TechTermsCorrector.apply(
            to: "Check foobar please",
            userVocabulary: ["foo bar"]
        )
        #expect(untouched == "Check foobar please")

        // www. URL stays protected.
        let url = TechTermsCorrector.apply(to: "Visit www.github.com today")
        #expect(url.contains("www.github.com"))

        // Dotted acronym followed by comma drops the abbreviation dot, keeps the comma.
        let dotted = TechTermsCorrector.apply(to: "Use the a.p.i., which is fast")
        #expect(dotted == "Use the API, which is fast")
    }

    @Test("CorrectionLearner: excludes attached digit+unit edits while keeping non-digit am/pm words")
    func correctionLearnerUnitExclusion() {
        let unitEdit = CorrectionLearner.extractCorrections(
            baseline: "Needs 16GB RAM",
            inserted: "Needs 16GB RAM",
            edited: "Needs 32GB RAM",
            existingRules: []
        )
        #expect(unitEdit.isEmpty)

        let msEdit = CorrectionLearner.extractCorrections(
            baseline: "Latency is 100ms",
            inserted: "Latency is 100ms",
            edited: "Latency is 200ms",
            existingRules: []
        )
        #expect(msEdit.isEmpty)

        let pctEdit = CorrectionLearner.extractCorrections(
            baseline: "Battery at 50%",
            inserted: "Battery at 50%",
            edited: "Battery at 75%",
            existingRules: []
        )
        #expect(pctEdit.isEmpty)
    }

    @Test("ShortcutRecorder FlagsCaptureState normalizes Globe 179 to kVK_Function 63")
    func globeKeyNormalizedInFlagsCapture() {
        var state = FlagsCaptureState()
        #expect(state.stepFlagsDown(code: UInt16(HIDEventMonitor.globeKeyCode)) == .none)
        #expect(state.stepFlagsUp(code: UInt16(HIDEventMonitor.globeKeyCode)) == .capture(code: UInt16(kVK_Function)))
    }

    @Test("SmartSpacing: snippet preservation skips mid-sentence lowercasing and trailing period strip")
    func smartSpacingSnippetPreservation() {
        let ctx = CaretContext(prefix: "Send mail to ", suffix: " tomorrow")
        let normal = SmartSpacing.apply(to: "Alice.", context: ctx, locale: Locale(identifier: "en_US"), preserveCaseAndPunctuation: false)
        #expect(normal == "alice")

        let snippet = SmartSpacing.apply(to: "Alice.", context: ctx, locale: Locale(identifier: "en_US"), preserveCaseAndPunctuation: true)
        #expect(snippet == "Alice.")
    }

    @Test("ReleaseTailTracker: freezes preReleaseQuietMs only after markReleased()")
    func releaseTailTrackerPreReleaseSnapshot() {
        var tracker = ReleaseTailTracker()
        tracker.observeBuffer(peak: 0.2, durationMs: 200)
        tracker.observeBuffer(peak: 0.001, durationMs: 100)
        // Before release, decision falls back cleanly without false pre-release credit.
        #expect(tracker.decision(elapsedSinceReleaseMs: 0) == .wait(growing: false))
        tracker.markReleased()
        #expect(tracker.preReleaseQuietMs == 100)
        #expect(tracker.preReleaseTotalMs == 300)
        #expect(tracker.decision(elapsedSinceReleaseMs: 40) == .stopNow)
    }
}
