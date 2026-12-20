//
//  CohereMelIncrementalTests.swift
//  OtoTests
//
//  Pins the Phase-2 pipeline optimizations to their pre-change semantics:
//  incremental mel == cold mel (bit-identical), quietest-window boundary,
//  incremental penalties == rescanning helpers, FP16 argmax lane merge ==
//  scalar scan.
//

import Foundation
import Testing
@testable import Oto

@Suite("Cohere mel incremental")
struct CohereMelIncrementalTests {
    private func makeAudio(count: Int) -> [Float] {
        // Deterministic pseudo-speech: mixed sines with an amplitude envelope.
        (0..<count).map { i in
            let t = Float(i) / 16_000.0
            let env = 0.3 + 0.7 * (0.5 + 0.5 * sin(2.0 * .pi * 0.7 * t))
            return env * (0.6 * sin(2.0 * .pi * 220.0 * t) + 0.4 * sin(2.0 * .pi * 440.0 * t + 1.3))
        }
    }

    @Test("incremental mel matches cold compute bit-for-bit")
    func incrementalMatchesCold() {
        let audio = makeAudio(count: 16_000)
        let cold = CohereMelSpectrogram()
        let expected = cold.compute(audio: audio)

        let incremental = CohereMelSpectrogram()
        _ = incremental.compute(audio: Array(audio.prefix(6_400)))
        _ = incremental.compute(audio: Array(audio.prefix(11_200)))
        let got = incremental.compute(audio: audio)

        #expect(got.validFrames == expected.validFrames)
        #expect(got.mel.count == expected.mel.count)
        for row in 0..<expected.mel.count {
            #expect(got.mel[row].count == expected.mel[row].count)
            #expect(got.mel[row] == expected.mel[row])
        }
    }

    @Test("incremental padded-flat matches cold compute")
    func incrementalPaddedMatchesCold() {
        let audio = makeAudio(count: 12_800)
        let cold = CohereMelSpectrogram().computePaddedFlat(audio: audio)
        let incremental = CohereMelSpectrogram()
        _ = incremental.computePaddedFlat(audio: Array(audio.prefix(4_800)))
        let got = incremental.computePaddedFlat(audio: audio)
        #expect(got.featureLength == cold.featureLength)
        #expect(got.mel.count == cold.mel.count)
        // AMX/NEON BLAS SGEMM tile sizes (N=51 vs N=80) can differ by ~1–2 FP32 ULPs
        // (~1e-6 after CMVN), 500x tighter than FP16 encoder precision; padded tail is exact 0.
        var maxDiff: Float = 0
        for i in 0..<cold.mel.count {
            let d = abs(got.mel[i] - cold.mel[i])
            if d > maxDiff { maxDiff = d }
        }
        #expect(maxDiff < 2e-6)
        let fixedFrames = 3_500
        for m in 0..<128 {
            for f in got.featureLength..<fixedFrames {
                #expect(got.mel[m * fixedFrames + f] == 0)
            }
        }
    }

    @Test("incremental streamToken and computePaddedInto match cold compute")
    func incrementalStreamTokenAndIntoMatchCold() {
        let audio = makeAudio(count: 16_000)
        let cold = CohereMelSpectrogram().computePaddedFlat(audio: audio)
        let mel = CohereMelSpectrogram()
        var dst = [Float](repeating: -99, count: 128 * 3_500)
        _ = dst.withUnsafeMutableBufferPointer { buf in
            mel.computePaddedInto(audio: Array(audio.prefix(6_400)), streamToken: 7, destination: buf.baseAddress!)
        }
        let featureLength = dst.withUnsafeMutableBufferPointer { buf in
            mel.computePaddedInto(audio: audio, streamToken: 7, destination: buf.baseAddress!)
        }
        #expect(featureLength == cold.featureLength)
        var maxDiff: Float = 0
        for i in 0..<cold.mel.count {
            let d = abs(dst[i] - cold.mel[i])
            if d > maxDiff { maxDiff = d }
        }
        #expect(maxDiff < 2e-6)
    }

    @Test("quietest window includes the final full window")
    func quietestFinalWindow() {
        var audio = [Float](repeating: 1.0, count: 1_000)
        for i in 750..<1_000 { audio[i] = 0 }
        let cut = CoherePipeline.quietestWindowStart(audio, from: 0, to: 1_000, windowSamples: 250)
        #expect(cut == 750)
    }

    @Test("incremental penalties match rescanning helpers")
    func penaltyStateMatchesHelpers() {
        let vocab = 50
        var history: [Int] = []
        var state = CoherePipeline.PenaltyState()
        var rng = SystemRandomNumberGenerator()
        // Deterministic LCG so failures reproduce.
        var seed: UInt64 = 0x1234_5678
        func nextToken() -> Int {
            seed = seed &* 6_364_136_223_046_000_005 &+ 1_442_695_040_888_963_407
            return Int((seed >> 33) % 20)
        }
        _ = rng
        for _ in 0..<300 {
            let token = nextToken()
            history.append(token)
            state.record(token, ngramSize: 3)

            var viaState = (0..<vocab).map { Float($0) - 10.0 }
            state.applyRepetitionPenalty(&viaState, penalty: 1.3)
            state.applyNoRepeatNgram(&viaState, n: 3)

            var viaHelpers = (0..<vocab).map { Float($0) - 10.0 }
            CoherePipeline.applyRepetitionPenalty(&viaHelpers, history: history, penalty: 1.3)
            CoherePipeline.applyNoRepeatNgram(&viaHelpers, history: history, n: 3)
            #expect(viaState == viaHelpers)
        }
    }

    @Test("FP16 argmax lanes match scalar scan incl. NaN and ties")
    func argmaxFloat16MatchesScalar() {
        func scalarReference(_ values: [Float]) -> Int {
            var bestIdx = 0
            var bestVal = values.first ?? 0
            var have = !(values.first?.isNaN ?? true)
            for i in values.indices.dropFirst() {
                let v = values[i]
                if v.isNaN { continue }
                if !have || v > bestVal { bestVal = v; bestIdx = i; have = true }
            }
            return bestIdx
        }
        var seed: UInt64 = 99
        func nextFloat() -> Float {
            seed = seed &* 6_364_136_223_046_000_005 &+ 1_442_695_040_888_963_407
            let r = UInt32(truncatingIfNeeded: seed >> 40)
            if r % 23 == 0 { return .nan }
            return Float(Int(r % 2001) - 1000) / 10.0
        }
        for _ in 0..<200 {
            seed = seed &* 6_364_136_223_046_000_005 &+ 1_442_695_040_888_963_407
            let count = Int((seed >> 33) % 70) + 1
            var values: [Float] = []
            var bits: [UInt16] = []
            for _ in 0..<count {
                let v = nextFloat()
                values.append(v)
                bits.append(Float16(v).bitPattern)
            }
            let got = bits.withUnsafeBufferPointer { CoherePipeline.argmaxFloat16($0.baseAddress!, count: count) }
            #expect(got == scalarReference(values))
        }
    }
}
