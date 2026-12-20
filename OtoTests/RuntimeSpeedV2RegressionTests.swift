//
//  RuntimeSpeedV2RegressionTests.swift
//  OtoTests
//
//  Regression tests for the post-v1.2 deep audit critical bug fixes and
//  lossless runtime optimizations.
//

import AVFoundation
import Foundation
import Synchronization
import Testing
@testable import Oto

@Suite("Runtime Speed v2 & Bug Audit Regressions")
struct RuntimeSpeedV2RegressionTests {

    // MARK: - SpeechCleanupEngine

    @Test("URLs and paths never gain double trailing punctuation and slashes inside prose are preserved")
    func urlPathTrailingPunctuation() {
        let urlOut = SpeechCleanupEngine.clean("Please visit https://example.com.")
        #expect(urlOut == "Please visit https://example.com.")
        #expect(!urlOut.contains(".."))

        let pathOut = SpeechCleanupEngine.clean("Please run /usr/bin/git.")
        #expect(pathOut == "Please run /usr/bin/git.")
        #expect(!pathOut.contains(".."))

        let proseSlash = SpeechCleanupEngine.clean("Pick and/or um yes/no please.")
        #expect(proseSlash == "Pick and/or yes/no please.")
    }

    @Test("Normal prose with 'make that', 'no wait', 'err', negative numbers, and 'right' stays intact")
    func proseFalsePositivesPrevented() {
        #expect(SpeechCleanupEngine.clean("I want to make that happen") == "I want to make that happen.")
        #expect(SpeechCleanupEngine.clean("There is no wait time") == "There is no wait time.")
        #expect(SpeechCleanupEngine.clean("Let's err on the side of caution") == "Let's err on the side of caution.")
        #expect(SpeechCleanupEngine.clean("-5 degrees outside") == "-5 degrees outside.")
        #expect(SpeechCleanupEngine.clean("Please turn right") == "Please turn right.")
        #expect(SpeechCleanupEngine.clean("hello\n\nhello") == "Hello\n\nHello")
    }

    @Test("Comma runs preserve spaces before digits, parens, URLs, and preserve newlines")
    func commaRunSpacingAndNewlines() {
        let urlOut = SpeechCleanupEngine.clean("Please visit, like, https://a.com")
        #expect(urlOut == "Please visit, https://a.com.")
        let numOut = SpeechCleanupEngine.clean("Item one, , 2")
        #expect(numOut == "Item one, 2.")
        let parenOut = SpeechCleanupEngine.clean("Say hello, , (world)")
        #expect(parenOut == "Say hello, (world).")
    }

    @Test("'I mean' after a completed sentence preserves the earlier sentence")
    func iMeanPreservesEarlierSentence() {
        let out = SpeechCleanupEngine.clean("I went to the store. I mean, it was closed.")
        #expect(out.contains("I went to the store."))
    }

    // MARK: - TechTermsCorrector & SoundAlikeVocabulary

    @Test("TechTermsCorrector userVocabulary overrides built-ins without corrupting ordinary English words")
    func techTermsUserVocabularyScoped() {
        #expect(TechTermsCorrector.apply(to: "tell us more", userVocabulary: ["U.S."]) == "tell us more")
        #expect(
            TechTermsCorrector.apply(to: "This is a linear regression", userVocabulary: ["Linear"])
                == "This is a linear regression"
        )
        #expect(
            TechTermsCorrector.apply(to: "Check github today", userVocabulary: ["Github"])
                == "Check Github today"
        )
    }

    @Test("SoundAlikeVocabulary user terms beat screen casing variants and compounds preserve punctuation & domains")
    func soundAlikePrecedenceAndPunctuation() {
        let out = SoundAlikeVocabulary.apply(
            userTerms: ["GitHub"],
            screenTerms: ["Github"],
            in: "Push to get hub now",
            locale: Locale(identifier: "en_US")
        )
        #expect(out == "Push to GitHub now")

        let commaOut = SoundAlikeVocabulary.apply(
            userTerms: ["Supabase"],
            screenTerms: [],
            in: "That is super, base indeed",
            locale: Locale(identifier: "en_US")
        )
        #expect(commaOut == "That is super, base indeed")

        let parenOut = SoundAlikeVocabulary.apply(
            userTerms: ["Supabase"],
            screenTerms: [],
            in: "That is super (base) indeed",
            locale: Locale(identifier: "en_US")
        )
        #expect(parenOut == "That is super (base) indeed")

        let domainOut = SoundAlikeVocabulary.apply(
            userTerms: ["Vercel"],
            screenTerms: [],
            in: "Check Versal.com tomorrow",
            locale: Locale(identifier: "en_US")
        )
        #expect(domainOut == "Check Versal.com tomorrow")
    }

    // MARK: - SpeechLocaleMatching & BufferConverter

    @Test("SpeechLocaleMatching prefers matching script over mismatched-script region")
    func localeMatchingScriptPrecedence() {
        let requested = Locale(identifier: "zh-Hant-HK")
        let available = [
            Locale(identifier: "zh-Hans-HK"),
            Locale(identifier: "zh-Hant-TW"),
        ]
        let matched = SpeechLocaleMatching.bestMatch(for: requested, in: available)
        #expect(matched?.identifier == "zh-Hant-TW")
    }

    @Test("BufferConverter resets stale resampler when switching mid-session to target format")
    func bufferConverterResetsOnFormatMatch() throws {
        let converter = BufferConverter()
        let srcFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        let dstFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

        let buf48 = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: 1024)!
        buf48.frameLength = 1024
        if let ch = buf48.floatChannelData?[0] {
            for i in 0..<1024 { ch[i] = sin(Float(i) * 0.05) }
        }
        _ = try converter.convertBuffer(buf48, to: dstFormat)

        let buf16 = AVAudioPCMBuffer(pcmFormat: dstFormat, frameCapacity: 320)!
        buf16.frameLength = 320
        _ = try converter.convertBuffer(buf16, to: dstFormat)

        let flushed = try converter.flush(to: dstFormat)
        #expect(flushed == nil)
    }

    // MARK: - CleanupV3 & CorrectionLearner

    @Test("CleanupV3ITN rejects invalid compound ordinal prefixes while keeping valid ones")
    func cleanupV3CompoundOrdinals() {
        #expect(CleanupV3ITN.number(["one", "second"]) == nil)
        #expect(CleanupV3ITN.number(["five", "first"]) == nil)
        #expect(CleanupV3ITN.number(["twenty", "first"]) == "21st")
        #expect(CleanupV3ITN.number(["one", "hundred", "and", "first"]) == "101st")
    }

    @Test("CorrectionLearner ignores calendar swaps and newly added quantity units")
    func correctionLearnerExclusions() {
        let dayPairs = CorrectionLearner.extractCorrections(
            baseline: "Let's meet on Monday afternoon",
            inserted: "Let's meet on Monday afternoon",
            edited: "Let's meet on Tuesday afternoon"
        )
        #expect(dayPairs.isEmpty)

        let unitPairs = CorrectionLearner.extractCorrections(
            baseline: "Speed is 100kbps right now",
            inserted: "Speed is 100kbps right now",
            edited: "Speed is 200kbps right now"
        )
        #expect(unitPairs.isEmpty)
    }

    // MARK: - Live Preview CJK & HistoryStore

    @Test("StreamingWordRevealTracker alignOverlap handles long CJK scroll shifts accurately")
    func streamingOverlapCJK() {
        let prev = (0..<60).map { "字\($0)" }
        let curr = Array(prev.dropFirst(12)) + ["新", "詞"]
        let (shift, matched) = StreamingWordRevealTracker.alignOverlap(previous: prev, current: curr)
        #expect(shift == 12)
        #expect(matched == 48)
    }

    @Test("DictionaryStore importData deduplicates colliding UUIDs")
    @MainActor
    func dictionaryImportDeduplicatesUUIDs() async {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("oto-dict-uuid-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = DictionaryStore(persistence: LocalPersistence(directory: dir))
        await store.load()

        let sharedID = UUID()
        let existing = DictionaryRule(id: sharedID, spoken: "alpha", replacement: "Alpha")
        let incoming = DictionaryRule(id: sharedID, spoken: "beta", replacement: "Beta")
        struct Envelope: Encodable {
            let schemaVersion: Int
            let rules: [DictionaryRule]
        }
        let payload1 = try! JSONEncoder().encode(Envelope(schemaVersion: LocalPersistence.schemaVersion, rules: [existing]))
        let payload2 = try! JSONEncoder().encode(Envelope(schemaVersion: LocalPersistence.schemaVersion, rules: [incoming]))

        _ = await store.importData(payload1)
        _ = await store.importData(payload2)
        #expect(store.rules.count == 2)
        #expect(Set(store.rules.map(\.id)).count == 2)
    }
}
