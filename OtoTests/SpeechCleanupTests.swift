//
//  SpeechCleanupTests.swift
//  OtoTests
//
//  Deterministic unit tests for SpeechCleanupEngine: filler word removal,
//  automatic punctuation & casing, reversals/self-corrections, stutter collapse,
//  span protection, locale safety, and snippet/dictionary pipeline integration.
//

import Foundation
import Testing
@testable import Oto

@Suite("Speech cleanup engine")
struct SpeechCleanupTests {
    private let english = Locale(identifier: "en_US")
    private let full = SpeechCleanupSettings.default

    // MARK: - Filler word cleanup

    @Test("Removes common English vocal fillers cleanly")
    func removesPrimaryFillers() {
        let out = SpeechCleanupEngine.clean(
            "um, I think uh we should erm ship this ah today hmm",
            locale: english,
            settings: full
        )
        #expect(out == "I think we should ship this today.")
    }

    @Test("Removes syntactically isolated discourse fillers without breaking load-bearing words")
    func discourseFillersStaySafe() {
        let isolated = SpeechCleanupEngine.clean(
            "you know, this feature is, like, super fast",
            locale: english,
            settings: full
        )
        #expect(isolated == "This feature is, super fast." || isolated == "This feature is super fast.")

        let loadBearing = SpeechCleanupEngine.clean(
            "i like coffee and do you know bob",
            locale: english,
            settings: full
        )
        #expect(loadBearing == "I like coffee and do you know bob.")
    }

    @Test("Preserves affirmative uh-huh and fails safe on filler-only utterances")
    func preservesAffirmativesAndStandaloneFillers() {
        let affirmative = SpeechCleanupEngine.clean("uh-huh, sounds good", locale: english, settings: full)
        #expect(affirmative.lowercased().contains("uh-huh"))

        let standalone = SpeechCleanupEngine.clean("um", locale: english, settings: full)
        #expect(standalone.lowercased() == "um")
    }

    @Test("Locale-safe: never strips German 'er'/'um' or Portuguese 'um'")
    func localeSafeNonEnglish() {
        let german = SpeechCleanupEngine.clean(
            "er kommt um acht uhr",
            locale: Locale(identifier: "de_DE"),
            settings: full
        )
        #expect(german == "Er kommt um acht uhr.")

        let portuguese = SpeechCleanupEngine.clean(
            "um gato preto",
            locale: Locale(identifier: "pt_BR"),
            settings: full
        )
        #expect(portuguese == "Um gato preto.")
    }

    // MARK: - Reversals / self-corrections

    @Test("Resolves prepositional anchor reversal ('on Tuesday, no wait actually on Thursday')")
    func prepositionalAnchorReversal() {
        let out = SpeechCleanupEngine.clean(
            "let's meet on Tuesday, no wait actually on Thursday",
            locale: english,
            settings: full
        )
        #expect(out == "Let's meet on Thursday.")
    }

    @Test("Resolves different-preposition reversal ('in the folder, no wait actually on the desktop')")
    func crossPrepositionReversal() {
        let out = SpeechCleanupEngine.clean(
            "put it in the folder, no wait actually on the desktop",
            locale: english,
            settings: full
        )
        #expect(out == "Put it on the desktop.")
    }

    @Test("Resolves numeric/unit tail reversal ('5 minutes, wait no, 10 minutes')")
    func numericUnitReversal() {
        let out = SpeechCleanupEngine.clean(
            "set a timer for 5 minutes, wait no, 10 minutes",
            locale: english,
            settings: full
        )
        #expect(out == "Set a timer for 10 minutes.")
    }

    @Test("Resolves short tail-word replacement ('Send it to Bob, no wait, Alice')")
    func shortTailReversal() {
        let out = SpeechCleanupEngine.clean(
            "send it to Bob, no wait, Alice",
            locale: english,
            settings: full
        )
        #expect(out == "Send it to Alice.")
    }

    @Test("Resolves full-clause restart and preserves earlier completed sentences")
    func fullClauseRestartPreservesEarlierSentences() {
        let out = SpeechCleanupEngine.clean(
            "The build passed. Let's ship today, no wait actually we should test it first",
            locale: english,
            settings: full
        )
        #expect(out == "The build passed. We should test it first.")
    }

    @Test("Resolves chained reversals in sequence")
    func chainedReversals() {
        let out = SpeechCleanupEngine.clean(
            "let's order pizza, no wait, sushi, actually make that tacos",
            locale: english,
            settings: full
        )
        #expect(out == "Let's order tacos.")
    }

    @Test("Preserves literal 'No, wait.' and mid-clause 'What I mean is...'")
    func preservesLiteralCuePhrases() {
        let literal = SpeechCleanupEngine.clean("No, wait.", locale: english, settings: full)
        #expect(literal == "No, wait.")

        let prose = SpeechCleanupEngine.clean("what i mean is we should wait", locale: english, settings: full)
        #expect(prose == "What I mean is we should wait.")
    }

    @Test("Streaming partial suppresses incomplete trailing reversal cue")
    func streamingIncompleteReversalDoesNotDelete() {
        let out = SpeechCleanupEngine.clean(
            "let's meet Tuesday, no wait",
            locale: english,
            settings: full,
            isStreamingPartial: true
        )
        #expect(out.contains("Tuesday"))
    }

    // MARK: - Stutters, punctuation, casing, protection

    @Test("Collapses immediate stutters while preserving legitimate English doubles")
    func stutterCollapseWithAllowlist() {
        let stutter = SpeechCleanupEngine.clean("i i think the the file works", locale: english, settings: full)
        #expect(stutter == "I think the file works.")

        let legit = SpeechCleanupEngine.clean("she had had a very very good day", locale: english, settings: full)
        #expect(legit == "She had had a very very good day.")
    }

    @Test("Restores automatic question marks, periods, and pronoun 'I' casing")
    func automaticPunctuationAndCasing() {
        let q = SpeechCleanupEngine.clean("can we ship this before friday", locale: english, settings: full)
        #expect(q == "Can we ship this before friday?")

        let nonQ = SpeechCleanupEngine.clean("how to install the package", locale: english, settings: full)
        #expect(nonQ == "How to install the package.")

        let shortFragment = SpeechCleanupEngine.clean("hello world", locale: english, settings: full)
        #expect(shortFragment == "Hello world")

        let partial = SpeechCleanupEngine.clean(
            "can we ship this before friday",
            locale: english,
            settings: full,
            isStreamingPartial: true
        )
        #expect(!partial.hasSuffix("?") && !partial.hasSuffix("."))
    }

    @Test("Protects URLs, emails, and file paths verbatim")
    func protectsTechnicalSpans() {
        let out = SpeechCleanupEngine.clean(
            "um check https://oto.dani.et/um/test and mail me at um@example.com or ~/um/config.json",
            locale: english,
            settings: full
        )
        #expect(out.contains("https://oto.dani.et/um/test"))
        #expect(out.contains("um@example.com"))
        #expect(out.contains("~/um/config.json"))
    }

    @Test("Spoken formatting converts 'new line' and 'new paragraph' only when opted in")
    func spokenFormattingOptIn() {
        let offOut = SpeechCleanupEngine.clean("first line new line second line", locale: english, settings: full)
        #expect(!offOut.contains("\n"))

        var onSettings = full
        onSettings.spokenFormatting = true
        let onOut = SpeechCleanupEngine.clean("first line new line second line", locale: english, settings: onSettings)
        #expect(onOut.contains("\n"))
        #expect(onOut == "First line\nSecond line.")
    }

    @Test("Voice-triggered snippet still matches when preceded by vocal fillers")
    func snippetMatchesPastFillers() {
        let snippet = Snippet(name: "my email", expansion: "hello@oto.dani.et", voiceTriggerEnabled: true)
        let pipeline = TranscriptPipeline(snippets: [snippet], cleanupSettings: full)
        let result = pipeline.processDetailed("um, my email", for: TargetApplication())
        #expect(result.matchedSnippet)
        #expect(result.text == "hello@oto.dani.et")
    }

    @Test("Performance: cleans 100-word transcript with fillers and reversals in milliseconds")
    func cleansFast() {
        let sample = Array(
            repeating: "um I I think we should meet on Tuesday, no wait actually on Thursday at 3pm",
            count: 7
        ).joined(separator: ". ")
        let clock = ContinuousClock()
        let start = clock.now
        let cleaned = SpeechCleanupEngine.clean(sample, locale: english, settings: full)
        let elapsed = start.duration(to: clock.now)
        #expect(!cleaned.isEmpty)
        #expect(!cleaned.lowercased().contains("tuesday"))
        #expect(elapsed < .milliseconds(50))
    }
}
