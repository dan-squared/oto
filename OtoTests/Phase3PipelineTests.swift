//
//  Phase3PipelineTests.swift
//  OtoTests
//
//  Phase 3 (NLP/cleanup pipeline) targeted pins: banded edit distance
//  exactness in the ≤3 zone, dictionary path-boundary veto, dotted-acronym
//  dot handling, ordinal suffix recomputation, live-transcript freeze
//  splitting, and CRF gated() zero-deletion equivalence.
//

import Foundation
import Testing
@testable import Oto

@Suite("Phase 3 pipeline")
struct Phase3PipelineTests {
    // Reference full-matrix optimal-string-alignment Damerau-Levenshtein.
    private func referenceDL(_ a: String, _ b: String) -> Int {
        let s = Array(a), t = Array(b)
        let m = s.count, n = t.count
        var d = [[Int]](repeating: [Int](repeating: 0, count: n + 1), count: m + 1)
        for i in 0...m { d[i][0] = i }
        for j in 0...n { d[0][j] = j }
        guard m > 0, n > 0 else { return d[m][n] }
        for i in 1...m {
            for j in 1...n {
                let cost = s[i - 1] == t[j - 1] ? 0 : 1
                var best = min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + cost)
                if i > 1 && j > 1 && s[i - 1] == t[j - 2] && s[i - 2] == t[j - 1] {
                    best = min(best, d[i - 2][j - 2] + 1)
                }
                d[i][j] = best
            }
        }
        return d[m][n]
    }

    @Test("banded DL is exact for distances ≤ 3")
    func bandedDLExactInCapZone() {
        var seed: UInt64 = 0x2545_F491
        func nextRand(_ bound: Int) -> Int {
            seed = seed &* 6_364_136_223_046_000_005 &+ 1_442_695_040_888_963_407
            return Int((seed >> 33) % UInt64(bound))
        }
        let alphabet = Array("abcdef")
        for _ in 0..<400 {
            let lenA = nextRand(13)
            let lenB = max(0, lenA + nextRand(7) - 3)
            let a = String((0..<lenA).map { _ in alphabet[nextRand(alphabet.count)] })
            let b = String((0..<lenB).map { _ in alphabet[nextRand(alphabet.count)] })
            let expected = referenceDL(a, b)
            let got = SoundAlikeVocabulary.damerauLevenshtein(a, b)
            if expected <= 3 {
                #expect(got == expected, "a=\(a) b=\(b) expected \(expected) got \(got)")
            } else {
                #expect(got > 3, "a=\(a) b=\(b) expected >3 got \(got)")
            }
        }
    }

    @Test("dictionary path veto: ci/cd replaceable, real paths protected")
    func dictionaryPathBoundary() {
        let target = TargetApplication(bundleIdentifier: "com.example.App")
        let rules = [DictionaryRule(spoken: "cd", replacement: "CD")]
        #expect(applyDictionaryRules(rules, to: "open ci/cd pipeline", for: target) == "open ci/CD pipeline")
        #expect(applyDictionaryRules(rules, to: "run /usr/bin/cd now", for: target) == "run /usr/bin/cd now")
        #expect(applyDictionaryRules(rules, to: "cd home", for: target) == "CD home")
    }

    @Test("dotted acronym keeps sentence dot, drops mid-sentence dot")
    func dottedAcronymDot() {
        #expect(TechTermsCorrector.apply(to: "the a.p.i. keys are here") == "the API keys are here")
        #expect(TechTermsCorrector.apply(to: "i use the a.p.i.") == "i use the API.")
    }

    @Test("ordinal suffix recomputed from the sum")
    func ordinalSuffixRecomputed() {
        #expect(CleanupV3ITN.number(["one", "hundred", "ten", "third"]) == "113th")
        #expect(CleanupV3ITN.number(["twenty", "first"]) == "21st")
        #expect(CleanupV3ITN.number(["twenty", "third"]) == "23rd")
        #expect(CleanupV3ITN.number(["one", "hundred", "eleventh"]) == "111th")
    }

    @Test("frozen sentence prefix split")
    func frozenPrefixSplit() {
        let a = DictationCoordinator.splitFrozenSentencePrefix("Hello world. Next bit")
        #expect(a.frozen == "Hello world.")
        #expect(a.separator == " ")
        #expect(a.active == "Next bit")
        let b = DictationCoordinator.splitFrozenSentencePrefix("no terminator yet")
        #expect(b.frozen == "")
        #expect(b.active == "no terminator yet")
        // Lone completed sentence stays active so a trailing volatile reversal
        // ("scratch that") can still reach across it.
        let c = DictationCoordinator.splitFrozenSentencePrefix("Done.")
        #expect(c.frozen == "")
        #expect(c.active == "Done.")
        // Paragraph newline preserved.
        let d = DictationCoordinator.splitFrozenSentencePrefix("First.\nSecond")
        #expect(d.frozen == "First.")
        #expect(d.separator == "\n")
        #expect(d.active == "Second")
        // CJK terminator preserves spaceless separator.
        let e = DictationCoordinator.splitFrozenSentencePrefix("こんにちは。元気")
        #expect(e.frozen == "こんにちは。")
        #expect(e.separator == "")
        #expect(e.active == "元気")
        // Abbreviations do not trigger a false sentence split.
        let f = DictationCoordinator.splitFrozenSentencePrefix("Use e.g. apples")
        #expect(f.frozen == "")
        #expect(f.active == "Use e.g. apples")
    }

    @Test("CRF gated equals ungated when Viterbi deletes nothing")
    func crfGatedZeroDeletionEquivalence() {
        // Zeros CRF: every path ties at 0; Viterbi picks state 0 (first max),
        // so gated must return the same all-keep path without posterior work.
        let crf = CleanupV3CRF.zeros(size: 15)
        let emissions = [[Float](repeating: 1.0, count: 15), [Float](repeating: 0.5, count: 15)]
        let plain = crf.viterbi(emissions)
        let gated = crf.gated(emissions, floor: 0.5)
        #expect(plain.allSatisfy { $0 == 0 })
        #expect(gated == plain)
    }
}
