import Accelerate
@preconcurrency import CoreML
import Foundation

// Self-contained Cohere Transcribe pipeline (cache-external decoder):
//   1. Mel spectrogram matches FilterbankFeatures (n_fft=512, preemph,
//      slaney mel, natural-log + 2^-24 guard, per-feature CMVN ddof=1).
//   2. Cross-attention mask: additive, -1e4 for padded encoder frames
//      (valid = ceil(feature_length * 438 / 3500)).
//   3. Decode: repetition penalty + no-repeat n-gram + SentencePiece
//      byte-fallback detokenization so CJK comes out as real characters.
//
// Supports mixed-precision: load the encoder and decoder from different
// directories (e.g. INT8 encoder for speed, FP16 decoder for quality).

nonisolated private let pipelineLogger = AppLogger(category: "CoherePipeline")

// MARK: - Error type

nonisolated public enum CohereAsrError: Error, LocalizedError {
    case modelNotFound(String)
    case encodingFailed(String)
    case decodingFailed(String)
    case invalidInput(String)
    case generationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .modelNotFound(let msg): return "Model not found: \(msg)"
        case .encodingFailed(let msg): return "Encoding failed: \(msg)"
        case .decodingFailed(let msg): return "Decoding failed: \(msg)"
        case .invalidInput(let msg): return "Invalid input: \(msg)"
        case .generationFailed(let msg): return "Generation failed: \(msg)"
        }
    }
}

// MARK: - Mel spectrogram (FilterbankFeatures-compatible)

@available(macOS 14, iOS 17, *)
nonisolated public final class CohereMelSpectrogram: @unchecked Sendable {

    public struct Config: Sendable {
        public let sampleRate: Int
        public let winLength: Int
        public let hopLength: Int
        public let nMels: Int
        public let fMin: Float
        public let fMax: Float
        public let preemph: Float
        public let magPower: Float
        public let logZeroGuard: Float
        public let cmvnEpsilon: Float

        public init(
            sampleRate: Int = 16_000,
            winLength: Int = 400,
            hopLength: Int = 160,
            nMels: Int = 128,
            fMin: Float = 0.0,
            fMax: Float = 8_000.0,
            preemph: Float = 0.97,
            magPower: Float = 2.0,
            logZeroGuard: Float = 5.960_464_5e-08,  // 2^-24
            cmvnEpsilon: Float = 1.0e-5
        ) {
            self.sampleRate = sampleRate
            self.winLength = winLength
            self.hopLength = hopLength
            self.nMels = nMels
            self.fMin = fMin
            self.fMax = fMax
            self.preemph = preemph
            self.magPower = magPower
            self.logZeroGuard = logZeroGuard
            self.cmvnEpsilon = cmvnEpsilon
        }
    }

    public let config: Config
    public let nFFT: Int
    private let paddedWindow: [Float]
    /// Slaney filterbank, row-major `[nMels, nBins]`, the left operand of the mel matmul.
    private let melFilterFlat: [Float]
    private let fftSetup: vDSP.FFT<DSPSplitComplex>

    /// Prefix-stable cache for streaming growth: when a new call's audio
    /// extends the previous call's audio unchanged, every frame whose
    /// window lies entirely in the (left-pad + audio) region produces the
    /// identical power/mel/log values, so only the tail frames re-run
    /// preemphasis + FFT + SGEMM + log. Two-pass CMVN (`ddof=1`) still writes
    /// directly over the full valid range into the caller's destination,
    /// keeping output bit-identical to a cold compute while avoiding
    /// intermediate allocations and copies. Guarded by `incrementalLock`.
    private struct IncrementalMelCache {
        var audio: [Float]
        var streamToken: UInt64?
        var sampleCount: Int
        /// Post-log mel, row-major `[nMels, capacityFrames]`.
        var postLogMel: [Float]
        var capacityFrames: Int
        var stableFrames: Int
    }

    private let incrementalLock = NSLock()
    private var incrementalCache: IncrementalMelCache?
    private var scratchRealp: [Float] = []
    private var scratchImagp: [Float] = []
    private var scratchWindowed: [Float] = []
    private var scratchTailPowerFrames: [Float] = []
    private var scratchTailMel: [Float] = []
    private var scratchPreemphTail: [Float] = []

    public init(config: Config = Config()) {
        self.config = config
        self.nFFT = Self.nextPowerOfTwo(atLeast: config.winLength)

        // Symmetric hann window (periodic=false): 0.5 * (1 - cos(2π n / (N-1))).
        var hann = [Float](repeating: 0, count: config.winLength)
        if config.winLength > 1 {
            let denom = Float(config.winLength - 1)
            for n in 0..<config.winLength {
                hann[n] = 0.5 * (1.0 - cos(2.0 * .pi * Float(n) / denom))
            }
        }

        // torch.stft zero-pads the window symmetrically to n_fft.
        // Fold the 0.5 vDSP FFT normalization scale directly into the window
        // (exact power-of-2 exponent shift in IEEE-754 float32, bit-identical)
        // so every STFT frame skips the per-bin `* 0.25` / `vDSP_vsmul` pass.
        var padded = [Float](repeating: 0, count: self.nFFT)
        if config.winLength < self.nFFT {
            let padLeft = (self.nFFT - config.winLength) / 2
            for n in 0..<config.winLength { padded[padLeft + n] = hann[n] * 0.5 }
        } else {
            for n in 0..<self.nFFT { padded[n] = hann[n] * 0.5 }
        }
        self.paddedWindow = padded

        self.melFilterFlat = Self.slaneyMelFilter(
            sampleRate: config.sampleRate, nFFT: self.nFFT,
            nMels: config.nMels, fMin: config.fMin, fMax: config.fMax
        ).flatMap { $0 }

        let log2n = vDSP_Length(Int(log2(Double(self.nFFT))))
        guard let setup = vDSP.FFT(log2n: log2n, radix: .radix2, ofType: DSPSplitComplex.self) else {
            fatalError("vDSP.FFT setup failed for n=\(self.nFFT)")
        }
        self.fftSetup = setup
    }

    public func clearCache() {
        incrementalLock.lock()
        incrementalCache = nil
        scratchRealp.removeAll(keepingCapacity: false)
        scratchImagp.removeAll(keepingCapacity: false)
        scratchWindowed.removeAll(keepingCapacity: false)
        scratchTailPowerFrames.removeAll(keepingCapacity: false)
        scratchTailMel.removeAll(keepingCapacity: false)
        scratchPreemphTail.removeAll(keepingCapacity: false)
        incrementalLock.unlock()
    }

    public func validFrameCount(forSamples n: Int) -> Int { max(0, n) / config.hopLength }

    public struct Output {
        public let mel: [[Float]]  // (nMels, nFrames)
        public let validFrames: Int
    }

    public func compute(audio: [Float]) -> Output {
        let padSize = nFFT / 2
        let nFrames = 1 + (audio.count + 2 * padSize - nFFT) / config.hopLength
        let nMels = config.nMels
        var melFlat = [Float](repeating: 0, count: nMels * nFrames)
        let validFrames = melFlat.withUnsafeMutableBufferPointer { dst in
            guard let base = dst.baseAddress else { return 0 }
            return computeInto(audio: audio, streamToken: nil, targetFrames: nFrames, destination: base)
        }
        var mel = [[Float]](repeating: [], count: nMels)
        for m in 0..<nMels {
            let base = m * nFrames
            mel[m] = Array(melFlat[base..<(base + nFrames)])
        }
        return Output(mel: mel, validFrames: validFrames)
    }

    /// Flat row-major `[nMels, fixedFrames]` mel directly padded/truncated for
    /// the encoder's fixed input. Equivalent to `compute` + `padOrTruncate`
    /// without the intermediate `[[Float]]` rows.
    public func computePaddedFlat(
        audio: [Float],
        streamToken: UInt64? = nil,
        fixedFrames: Int = 3_500
    ) -> (mel: [Float], featureLength: Int) {
        var out = [Float](repeating: 0, count: config.nMels * fixedFrames)
        let featureLength = out.withUnsafeMutableBufferPointer { dst in
            guard let base = dst.baseAddress else { return 0 }
            return computeInto(
                audio: audio,
                streamToken: streamToken,
                targetFrames: fixedFrames,
                destination: base
            )
        }
        return (out, featureLength)
    }

    /// Writes normalized CMVN `[nMels, fixedFrames]` row-major mel directly
    /// into `destination` (must hold at least `config.nMels * fixedFrames`
    /// `Float` elements), avoiding an intermediate allocation and copy.
    public func computePaddedInto(
        audio: [Float],
        streamToken: UInt64? = nil,
        fixedFrames: Int = 3_500,
        destination: UnsafeMutablePointer<Float>
    ) -> Int {
        computeInto(
            audio: audio,
            streamToken: streamToken,
            targetFrames: fixedFrames,
            destination: destination
        )
    }

    /// Shared incremental implementation: caches post-log mel `[nMels, capacityFrames]`
    /// and only runs preemphasis + FFT + SGEMM + log on `reuseFrames..<activeFrames`
    /// (skipping discarded trailing frames `activeFrames..<targetFrames`).
    /// Two-pass CMVN (`ddof=1`) writes directly into `destination`.
    private func computeInto(
        audio: [Float],
        streamToken: UInt64?,
        targetFrames: Int,
        destination: UnsafeMutablePointer<Float>
    ) -> Int {
        incrementalLock.lock()
        defer { incrementalLock.unlock() }

        let nMels = config.nMels
        let sampleCount = audio.count
        let validFrames = validFrameCount(forSamples: sampleCount)
        let activeFrames = min(validFrames, targetFrames)
        guard activeFrames > 0, targetFrames > 0 else {
            if nMels > 0, targetFrames > 0 {
                memset(destination, 0, nMels * targetFrames * MemoryLayout<Float>.size)
            }
            return 0
        }

        let padSize = nFFT / 2
        let nBins = nFFT / 2 + 1

        // Incremental prefix hit: O(1) via `streamToken` when supplied by an
        // append-only caller, otherwise fast `memcmp` prefix check.
        var cacheOpt = incrementalCache
        incrementalCache = nil
        var reuseFrames = 0
        if let cache = cacheOpt {
            if let token = streamToken {
                if cache.streamToken == token, sampleCount >= cache.sampleCount {
                    reuseFrames = min(cache.stableFrames, activeFrames)
                }
            } else if cache.streamToken == nil, !cache.audio.isEmpty, sampleCount >= cache.audio.count {
                let prefixBytes = cache.audio.count * MemoryLayout<Float>.size
                let matches = audio.withUnsafeBufferPointer { aBuf in
                    cache.audio.withUnsafeBufferPointer { cBuf in
                        guard let a = aBuf.baseAddress, let c = cBuf.baseAddress else { return false }
                        return memcmp(a, c, prefixBytes) == 0
                    }
                }
                if matches {
                    reuseFrames = min(cache.stableFrames, activeFrames)
                }
            }
        }

        // Reuse the cached post-log mel buffer in-place (refcount == 1 after
        // clearing `incrementalCache`) to eliminate per-poll allocations.
        let desiredCap = max(activeFrames, targetFrames)
        var postLogMel: [Float]
        var capacityFrames: Int
        if reuseFrames > 0, var existing = cacheOpt {
            if existing.capacityFrames >= activeFrames {
                capacityFrames = existing.capacityFrames
                postLogMel = existing.postLogMel
                existing.postLogMel = []
            } else {
                capacityFrames = desiredCap
                var grown = [Float](repeating: 0, count: nMels * capacityFrames)
                existing.postLogMel.withUnsafeBufferPointer { src in
                    grown.withUnsafeMutableBufferPointer { dst in
                        guard let s = src.baseAddress, let d = dst.baseAddress else { return }
                        for m in 0..<nMels {
                            d.advanced(by: m * capacityFrames).update(
                                from: s.advanced(by: m * existing.capacityFrames),
                                count: reuseFrames
                            )
                        }
                    }
                }
                postLogMel = grown
            }
            cacheOpt = nil
        } else if var existing = cacheOpt,
                  existing.capacityFrames >= desiredCap,
                  existing.postLogMel.count >= nMels * existing.capacityFrames
        {
            reuseFrames = 0
            capacityFrames = existing.capacityFrames
            postLogMel = existing.postLogMel
            existing.postLogMel = []
            cacheOpt = nil
        } else {
            reuseFrames = 0
            capacityFrames = desiredCap
            postLogMel = [Float](repeating: 0, count: nMels * capacityFrames)
            cacheOpt = nil
        }

        let tailFrames = activeFrames - reuseFrames
        if tailFrames > 0 {
            let paddedStart = reuseFrames * config.hopLength
            let paddedEnd = (activeFrames - 1) * config.hopLength + nFFT
            let paddedTailCount = paddedEnd - paddedStart
            if scratchPreemphTail.count < paddedTailCount {
                scratchPreemphTail = [Float](repeating: 0, count: paddedTailCount)
            }

            let doPreemph = config.preemph != 0 && sampleCount > 1
            let sStart = max(0, paddedStart - padSize)
            let sEnd = min(sampleCount, paddedEnd - padSize)
            audio.withUnsafeBufferPointer { src in
                scratchPreemphTail.withUnsafeMutableBufferPointer { dst in
                    guard let d = dst.baseAddress else { return }
                    memset(d, 0, paddedTailCount * MemoryLayout<Float>.size)
                    guard let s = src.baseAddress, sStart < sEnd else { return }
                    if doPreemph {
                        var negPre = -config.preemph
                        if sStart == 0 {
                            let baseOffset = padSize - paddedStart
                            d[baseOffset] = s[0]
                            if sEnd > 1 {
                                vDSP_vsma(
                                    s, 1, &negPre,
                                    s.advanced(by: 1), 1,
                                    d.advanced(by: baseOffset + 1), 1,
                                    vDSP_Length(sEnd - 1)
                                )
                            }
                        } else {
                            let dstOffset = sStart + padSize - paddedStart
                            vDSP_vsma(
                                s.advanced(by: sStart - 1), 1, &negPre,
                                s.advanced(by: sStart), 1,
                                d.advanced(by: dstOffset), 1,
                                vDSP_Length(sEnd - sStart)
                            )
                        }
                    } else {
                        let dstOffset = sStart + padSize - paddedStart
                        d.advanced(by: dstOffset).update(from: s.advanced(by: sStart), count: sEnd - sStart)
                    }
                }
            }

            let halfN = nFFT / 2
            if scratchRealp.count < halfN { scratchRealp = [Float](repeating: 0, count: halfN) }
            if scratchImagp.count < halfN { scratchImagp = [Float](repeating: 0, count: halfN) }
            if scratchWindowed.count < nFFT { scratchWindowed = [Float](repeating: 0, count: nFFT) }
            let neededPower = tailFrames * nBins
            if scratchTailPowerFrames.count < neededPower {
                scratchTailPowerFrames = [Float](repeating: 0, count: neededPower)
            }
            let halfPower = config.magPower / 2
            let isDefaultPower = (halfPower == 1)

            scratchPreemphTail.withUnsafeBufferPointer { paddedBuf in
                paddedWindow.withUnsafeBufferPointer { winBuf in
                    scratchWindowed.withUnsafeMutableBufferPointer { wBuf in
                        scratchRealp.withUnsafeMutableBufferPointer { rBuf in
                            scratchImagp.withUnsafeMutableBufferPointer { iBuf in
                                scratchTailPowerFrames.withUnsafeMutableBufferPointer { pBuf in
                                    guard let paddedBase = paddedBuf.baseAddress,
                                          let winBase = winBuf.baseAddress,
                                          let wBase = wBuf.baseAddress,
                                          let rBase = rBuf.baseAddress,
                                          let iBase = iBuf.baseAddress,
                                          let pBase = pBuf.baseAddress
                                    else { return }

                                    var split = DSPSplitComplex(realp: rBase, imagp: iBase)
                                    let nFFTLen = vDSP_Length(nFFT)
                                    let halfNLen = vDSP_Length(halfN)
                                    let interiorLen = vDSP_Length(halfN - 1)

                                    wBase.withMemoryRebound(to: DSPComplex.self, capacity: halfN) { cbuf in
                                        for t in 0..<tailFrames {
                                            let start = t * config.hopLength
                                            vDSP_vmul(paddedBase.advanced(by: start), 1, winBase, 1, wBase, 1, nFFTLen)
                                            vDSP_ctoz(cbuf, 2, &split, 1, halfNLen)
                                            fftSetup.forward(input: split, output: &split)

                                            // vDSP packed: rBase[0] = DC, iBase[0] = Nyquist.
                                            // 0.5 scale is already folded into `paddedWindow`.
                                            let dst = pBase.advanced(by: t * nBins)
                                            let dcSq = rBase[0] * rBase[0]
                                            let nySq = iBase[0] * iBase[0]
                                            if isDefaultPower {
                                                dst[0] = dcSq
                                                dst[nBins - 1] = nySq
                                                var interiorSplit = DSPSplitComplex(
                                                    realp: rBase.advanced(by: 1),
                                                    imagp: iBase.advanced(by: 1)
                                                )
                                                vDSP_zvmags(&interiorSplit, 1, dst.advanced(by: 1), 1, interiorLen)
                                            } else {
                                                dst[0] = pow(dcSq, halfPower)
                                                dst[nBins - 1] = pow(nySq, halfPower)
                                                for k in 1..<halfN {
                                                    let r = rBase[k]
                                                    let im = iBase[k]
                                                    dst[k] = pow(r * r + im * im, halfPower)
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }

            // Mel filterbank via BLAS SGEMM into contiguous L1-friendly scratch
            // `[nMels, tailFrames]`, followed by a single vectorized guard +
            // natural log pass and row-wise scatter into `postLogMel`.
            let neededTailMel = nMels * tailFrames
            if scratchTailMel.count < neededTailMel {
                scratchTailMel = [Float](repeating: 0, count: neededTailMel)
            }
            var logGuard = config.logZeroGuard
            var tailTotal32 = Int32(neededTailMel)
            let tailTotalVDSP = vDSP_Length(neededTailMel)
            melFilterFlat.withUnsafeBufferPointer { fBuf in
                scratchTailPowerFrames.withUnsafeBufferPointer { pBuf in
                    scratchTailMel.withUnsafeMutableBufferPointer { tBuf in
                        postLogMel.withUnsafeMutableBufferPointer { mBuf in
                            guard let fBase = fBuf.baseAddress,
                                  let pBase = pBuf.baseAddress,
                                  let tBase = tBuf.baseAddress,
                                  let mBase = mBuf.baseAddress
                            else { return }
                            cblas_sgemm(
                                CblasRowMajor,
                                CblasNoTrans,
                                CblasTrans,
                                Int32(nMels),
                                Int32(tailFrames),
                                Int32(nBins),
                                1.0,
                                fBase, Int32(nBins),
                                pBase, Int32(nBins),
                                0.0,
                                tBase, Int32(tailFrames)
                            )
                            vDSP_vsadd(tBase, 1, &logGuard, tBase, 1, tailTotalVDSP)
                            vvlogf(tBase, tBase, &tailTotal32)
                            for m in 0..<nMels {
                                mBase.advanced(by: m * capacityFrames + reuseFrames).update(
                                    from: tBase.advanced(by: m * tailFrames),
                                    count: tailFrames
                                )
                            }
                        }
                    }
                }
            }
        }

        // Two-pass per-feature CMVN (ddof=1) directly from immutable
        // post-log cache into `destination`, plus zero-fill of invalid tail.
        postLogMel.withUnsafeBufferPointer { srcBuf in
            guard let srcBase = srcBuf.baseAddress else { return }
            if activeFrames > 1 {
                let vfLen = vDSP_Length(activeFrames)
                let ddofScale = Float(activeFrames) / Float(activeFrames - 1)
                let eps = config.cmvnEpsilon
                for m in 0..<nMels {
                    let srcRow = srcBase.advanced(by: m * capacityFrames)
                    let dstRow = destination.advanced(by: m * targetFrames)
                    var mean: Float = 0
                    vDSP_meanv(srcRow, 1, &mean, vfLen)
                    var negMean = -mean
                    vDSP_vsadd(srcRow, 1, &negMean, dstRow, 1, vfLen)
                    var meanSq: Float = 0
                    vDSP_measqv(dstRow, 1, &meanSq, vfLen)
                    var std = sqrt(meanSq * ddofScale)
                    if !std.isFinite { std = 0.0 }
                    var invDenom = 1.0 / (std + eps)
                    vDSP_vsmul(dstRow, 1, &invDenom, dstRow, 1, vfLen)
                }
            } else {
                for m in 0..<nMels {
                    destination[m * targetFrames] = srcBase[m * capacityFrames]
                }
            }
            if activeFrames < targetFrames {
                let zeroBytes = (targetFrames - activeFrames) * MemoryLayout<Float>.size
                for m in 0..<nMels {
                    memset(destination.advanced(by: m * targetFrames + activeFrames), 0, zeroBytes)
                }
            }
        }

        let stableFrames: Int
        if padSize + sampleCount >= nFFT {
            stableFrames = min(activeFrames, (padSize + sampleCount - nFFT) / config.hopLength + 1)
        } else {
            stableFrames = 0
        }
        incrementalCache = IncrementalMelCache(
            audio: streamToken == nil ? audio : [],
            streamToken: streamToken,
            sampleCount: sampleCount,
            postLogMel: postLogMel,
            capacityFrames: capacityFrames,
            stableFrames: stableFrames
        )
        return activeFrames
    }

    /// Pad or truncate mel to fixed frames for the encoder's fixed input.
    public static func padOrTruncate(
        mel: [[Float]], validFrames: Int, fixedFrames: Int = 3_500
    ) -> (mel: [[Float]], featureLength: Int) {
        let nMels = mel.count
        guard nMels > 0 else { return (mel, 0) }
        let cur = mel[0].count
        if cur == fixedFrames { return (mel, min(validFrames, fixedFrames)) }
        if cur > fixedFrames {
            return (mel.map { Array($0.prefix(fixedFrames)) }, min(validFrames, fixedFrames))
        }
        let padLen = fixedFrames - cur
        let pad = [Float](repeating: 0, count: padLen)
        let padded: [[Float]] = mel.map { row in
            var out = row
            out.reserveCapacity(fixedFrames)
            out.append(contentsOf: pad)
            return out
        }
        return (padded, min(validFrames, fixedFrames))
    }

    private static func nextPowerOfTwo(atLeast n: Int) -> Int {
        var x = 1
        while x < n { x <<= 1 }
        return x
    }

    // MARK: Slaney mel filterbank

    private static func slaneyMelFilter(
        sampleRate: Int, nFFT: Int, nMels: Int, fMin: Float, fMax: Float
    ) -> [[Float]] {
        let nBins = nFFT / 2 + 1
        var fftFreqs = [Float](repeating: 0, count: nBins)
        for k in 0..<nBins { fftFreqs[k] = Float(sampleRate) * Float(k) / Float(nFFT) }

        let melMin = hzToMelSlaney(fMin)
        let melMax = hzToMelSlaney(fMax)
        var melPoints = [Float](repeating: 0, count: nMels + 2)
        let step = (melMax - melMin) / Float(nMels + 1)
        for i in 0..<(nMels + 2) { melPoints[i] = melMin + Float(i) * step }
        let hzPoints = melPoints.map { melToHzSlaney($0) }

        var fb = [[Float]](repeating: [Float](repeating: 0, count: nBins), count: nMels)
        for m in 0..<nMels {
            let lower = hzPoints[m]
            let center = hzPoints[m + 1]
            let upper = hzPoints[m + 2]
            let leftDen = max(center - lower, 1e-10)
            let rightDen = max(upper - center, 1e-10)
            for k in 0..<nBins {
                let f = fftFreqs[k]
                if f < lower || f > upper { continue }
                fb[m][k] = (f <= center) ? (f - lower) / leftDen : (upper - f) / rightDen
            }
            let enorm: Float = 2.0 / max(upper - lower, 1e-10)
            for k in 0..<nBins { fb[m][k] *= enorm }
        }
        return fb
    }

    private static let slaneyMinLogHz: Float = 1000.0
    private static let slaneyMinLogMel: Float = 15.0
    private static let slaneyLogStep: Float = 0.06875177742  // log(6.4) / 27

    private static func hzToMelSlaney(_ hz: Float) -> Float {
        let fSp: Float = 200.0 / 3.0
        if hz >= slaneyMinLogHz {
            return slaneyMinLogMel + log(hz / slaneyMinLogHz) / slaneyLogStep
        }
        return hz / fSp
    }

    private static func melToHzSlaney(_ mel: Float) -> Float {
        let fSp: Float = 200.0 / 3.0
        if mel >= slaneyMinLogMel {
            return slaneyMinLogHz * exp(slaneyLogStep * (mel - slaneyMinLogMel))
        }
        return fSp * mel
    }
}

/// Reusable `MLFeatureProvider` for the decoder's fixed input set. Avoids
/// rebuilding and validating a dictionary-backed provider on every decode
/// step (up to ~256 steps per 35 s window). Inputs are written in place each
/// step and the feature values are replaced only when they change.
nonisolated private final class DecoderInputProvider: NSObject, MLFeatureProvider, @unchecked Sendable {
    let featureNames: Set<String>
    private var features: [String: MLFeatureValue]

    init(features: [String: MLFeatureValue]) {
        self.features = features
        self.featureNames = Set(features.keys)
    }

    func featureValue(for featureName: String) -> MLFeatureValue? {
        features[featureName]
    }

    func set(_ value: MLFeatureValue, for name: String) {
        features[name] = value
    }
}

// MARK: - Pipeline

@available(macOS 14, iOS 17, *)
public actor CoherePipeline {

    public struct LoadedModels: Sendable {
        public let encoder: MLModel
        public let decoder: MLModel
        public let vocabulary: [Int: String]
        /// Which cache-external decoder variant was loaded. Drives the
        /// `attention_mask` build at decode time without re-probing the
        /// model's input shape.
        public let decoderVariant: DecoderVariant
        /// KV-cache slots in the loaded decoder (`k_cache_0` shape `[1, H, slots, D]`).
        /// Shared by the language prompt and the generated tokens; see
        /// `resolveMaxNewTokens` for the resulting output budget.
        public let cacheLength: Int
        /// Element type the decoder was compiled with for its caches and masks.
        public let cacheDataType: MLMultiArrayDataType
        /// Compute units the encoder was loaded with.
        public let encoderComputeUnits: MLComputeUnits
        /// Compute units the decoder was loaded with.
        public let decoderComputeUnits: MLComputeUnits
        /// Which checkpoint the models were exported from; drives the prompt
        /// and the encoder frame count.
        public let model: CohereAsrConfig.Model
        /// Decoder layers, counted from the `k_cache_N` inputs (8 for
        /// 03-2026 and 2.0, 4 for 2.0 Nano).
        public let numDecoderLayers: Int
        /// KV heads per layer, from the `k_cache_0` shape `[1, heads, slots, dim]`
        /// (8 for 03-2026, 4 for the grouped-query 2.0 decoders).
        public let numKVHeads: Int
        /// Head dimension, from the last axis of the `k_cache_0` shape (128 in
        /// all three exports).
        public let headDim: Int
    }

    private nonisolated let melExtractor: CohereMelSpectrogram

    /// Releases cached incremental mel state (and reusable encoder tensor)
    /// when a session ends or models unload so user audio is never retained.
    public nonisolated func clearMelCache() {
        melExtractor.clearCache()
        Self.encoderInputPool.clear()
    }

    private final class EncoderInputPool: @unchecked Sendable {
        struct Slot {
            let mel: MLMultiArray
            let featLen: MLMultiArray
            let provider: MLDictionaryFeatureProvider
            let generation: UInt64
        }
        private let lock = NSLock()
        private var available: [Slot] = []
        private var generation: UInt64 = 0

        func acquire(nMels: Int, nFrames: Int) throws -> Slot {
            let expectedShape: [NSNumber] = [1, NSNumber(value: nMels), NSNumber(value: nFrames)]
            lock.lock()
            let currentGen = generation
            var reused: Slot?
            while let candidate = available.popLast() {
                if candidate.mel.shape == expectedShape {
                    reused = candidate
                    break
                }
            }
            lock.unlock()
            if let reused {
                return Slot(
                    mel: reused.mel,
                    featLen: reused.featLen,
                    provider: reused.provider,
                    generation: currentGen
                )
            }
            let mel = try MLMultiArray(shape: expectedShape, dataType: .float32)
            let featLen = try MLMultiArray(shape: [1], dataType: .int32)
            let provider = try MLDictionaryFeatureProvider(dictionary: [
                "input_features": MLFeatureValue(multiArray: mel),
                "feature_length": MLFeatureValue(multiArray: featLen),
            ])
            return Slot(mel: mel, featLen: featLen, provider: provider, generation: currentGen)
        }

        func release(_ slot: Slot) {
            lock.lock()
            if slot.generation == generation && available.count < 2 {
                available.append(slot)
            }
            lock.unlock()
        }

        func clear() {
            lock.lock()
            generation &+= 1
            available.removeAll(keepingCapacity: false)
            lock.unlock()
        }
    }

    private static let encoderInputPool = EncoderInputPool()

    public init(mel: CohereMelSpectrogram = CohereMelSpectrogram()) {
        self.melExtractor = mel
    }

    /// Cache-external decoder variant selector.
    ///
    /// All variants share the same input/output contract except for the
    /// `attention_mask` shape, the KV-cache length and how position is
    /// sourced.
    public enum DecoderVariant: Sendable {
        /// `cohere_decoder_cache_external_v3.mlmodelc` — static shapes like
        /// v2 with a 256-slot KV cache. Default.
        case v3
        /// `cohere_decoder_cache_external_v2.mlmodelc` — fixed
        /// `attention_mask` shape `[1, 1, 1, 108]`, ANE-friendly.
        case v2
        /// `cohere_decoder_cache_external.mlmodelc` — dynamic
        /// `attention_mask` (`RangeDim(1, 108)`), CPU/GPU only.
        case v1

        public var compiledFileName: String {
            switch self {
            case .v3: return ModelNames.CohereTranscribe.decoderCacheExternalV3CompiledFile
            case .v2: return ModelNames.CohereTranscribe.decoderCacheExternalV2CompiledFile
            case .v1: return ModelNames.CohereTranscribe.decoderCacheExternalCompiledFile
            }
        }

        /// Whether the variant expects a full-length `[1, 1, 1, maxSeqLen]`
        /// additive causal `attention_mask`. The dynamic v1 decoder instead
        /// takes a `[1, 1, 1, step+1]` zero-filled mask.
        public var usesStaticSelfMask: Bool {
            switch self {
            case .v3, .v2: return true
            case .v1: return false
            }
        }
    }

    /// Compute units the encoder loads with unless the caller picks some.
    ///
    /// The INT8 encoder stays INT8 on the Neural Engine. Under `.all`,
    /// Core ML may route it to the GPU instead, where the 1.8 GB of INT8
    /// weights are materialised at full precision: the process keeps ~10 GB
    /// more memory resident after the first `transcribe` (12.4 GB footprint
    /// in #1045, M5 Pro, macOS 26.6) and that first call takes over a
    /// minute. On the ANE the footprint stays near 130 MB for the whole
    /// run, at the cost of a slower warm encoder (~1.2 s vs ~0.5 s per 35 s
    /// window on M5 Pro). Pass `encoderComputeUnits: .all` or `.cpuAndGPU`
    /// to opt into the GPU on machines that can afford the memory. See
    /// Documentation/ASR/Cohere.md, "Compute units and memory".
    public static let defaultEncoderComputeUnits: MLComputeUnits = .cpuAndNeuralEngine

    /// Compute units the decoder loads with unless the caller picks some.
    ///
    /// The FP16 cache-external decoder is 291 MB and ANE-resident with its
    /// static shapes. Moving it to `.all` changes its time by a few percent
    /// and adds ~100 MB, so it shares the encoder's default.
    public static let defaultDecoderComputeUnits: MLComputeUnits = .cpuAndNeuralEngine

    /// Load encoder, decoder and vocabulary from (potentially different) directories.
    ///
    /// This supports mixed-precision — e.g. INT8 encoder + FP16 decoder. Pass
    /// the same URL to both for a single-precision setup.
    ///
    /// `decoderVariant` selects which cache-external decoder file to load
    /// from `decoderDir`. The default (`.v3`) is the ANE-friendly
    /// static-shape build with a 256-slot cache; `.v2` is the 108-slot
    /// static build and `.v1` the legacy FP16 dynamic-shape decoder. The
    /// runtime reads the cache length from the loaded model and adapts the
    /// `attention_mask` build to whichever variant is loaded.
    ///
    /// Compute units are resolved per model: `encoderComputeUnits` /
    /// `decoderComputeUnits` win, then the shared `computeUnits`, then
    /// `defaultEncoderComputeUnits` / `defaultDecoderComputeUnits` (both
    /// `.cpuAndNeuralEngine`). Keep the encoder off the GPU unless you can
    /// spare ~10 GB; see `defaultEncoderComputeUnits`.
    public static func loadModels(
        encoderDir: URL,
        decoderDir: URL,
        vocabDir: URL,
        model: CohereAsrConfig.Model = .transcribeMarch2026,
        decoderVariant: DecoderVariant = .v3,
        computeUnits: MLComputeUnits? = nil,
        encoderComputeUnits: MLComputeUnits? = nil,
        decoderComputeUnits: MLComputeUnits? = nil
    ) async throws -> LoadedModels {
        let units = resolveComputeUnits(
            shared: computeUnits, encoder: encoderComputeUnits, decoder: decoderComputeUnits)
        let encoderConfig = MLModelConfiguration()
        encoderConfig.computeUnits = units.encoder
        let decoderConfig = MLModelConfiguration()
        decoderConfig.computeUnits = units.decoder

        let encoderURL = encoderDir.appendingPathComponent(
            ModelNames.CohereTranscribe.encoderCompiledFile)
        let decoderURL = decoderDir.appendingPathComponent(decoderVariant.compiledFileName)

        guard FileManager.default.fileExists(atPath: decoderURL.path) else {
            throw CohereAsrError.modelNotFound(
                "Decoder not found at \(decoderURL.path) (variant: \(decoderVariant)).")
        }

        pipelineLogger.info(
            "Loading encoder from \(encoderURL.path) (\(describe(units.encoder)))")
        pipelineLogger.info(
            "Loading decoder from \(decoderURL.path) (\(describe(units.decoder)))")
        async let encoderLoad = MLModel.load(contentsOf: encoderURL, configuration: encoderConfig)
        async let decoderLoad = MLModel.load(contentsOf: decoderURL, configuration: decoderConfig)
        let (encoder, decoder) = try await (encoderLoad, decoderLoad)

        let cacheLength = try Self.probeCacheLength(
            decoder: decoder, variant: decoderVariant, path: decoderURL.path)
        let cacheDataType =
            decoder.modelDescription.inputDescriptionsByName["k_cache_0"]?
            .multiArrayConstraint?.dataType ?? .float16
        let layout = try Self.probeDecoderLayout(decoder: decoder, path: decoderURL.path)
        let expected = model.decoderLayout
        guard layout.layers == expected.layers, layout.kvHeads == expected.kvHeads else {
            let found = CohereAsrConfig.Model.matching(decoderLayers: layout.layers, kvHeads: layout.kvHeads)
            let hint = found.map { "the Cohere Transcribe \($0.rawValue) export" } ?? "no known export"
            throw CohereAsrError.modelNotFound(
                "Decoder at \(decoderURL.path) has \(layout.layers) layers and \(layout.kvHeads) KV heads: "
                    + "\(hint), not \(model.rawValue) (\(expected.layers) layers, \(expected.kvHeads) KV heads). "
                    + "Pass `model:` for the checkpoint these files were exported from.")
        }
        pipelineLogger.info(
            "Decoder \(decoderVariant) (\(model.rawValue)): \(layout.layers) layers, "
                + "\(layout.kvHeads) KV heads x \(layout.headDim), \(cacheLength)-slot KV cache")

        let vocab = try loadVocabulary(vocabDir: vocabDir)
        return LoadedModels(
            encoder: encoder,
            decoder: decoder,
            vocabulary: vocab,
            decoderVariant: decoderVariant,
            cacheLength: cacheLength,
            cacheDataType: cacheDataType,
            encoderComputeUnits: units.encoder,
            decoderComputeUnits: units.decoder,
            model: model,
            numDecoderLayers: layout.layers,
            numKVHeads: layout.kvHeads,
            headDim: layout.headDim)
    }

    /// Layer count, KV heads and head dimension of a cache-external decoder:
    /// one `k_cache_N` / `v_cache_N` input pair per layer, heads on dimension
    /// 1 and head dimension on dimension 3 of `k_cache_0`. Read from the model
    /// so the 8-layer 8-head 03-2026 decoder and the 4-layer 4-KV-head 2.0
    /// Nano decoder run through one loop.
    static func probeDecoderLayout(
        decoder: MLModel, path: String
    ) throws -> (layers: Int, kvHeads: Int, headDim: Int) {
        let inputs = decoder.modelDescription.inputDescriptionsByName
        let layers = Self.decoderLayerCount(inputNames: Array(inputs.keys))
        guard layers > 0 else {
            throw CohereAsrError.decodingFailed(
                "Decoder at \(path) declares no k_cache_N/v_cache_N input pairs.")
        }
        guard let kDesc = inputs["k_cache_0"], let kConstraint = kDesc.multiArrayConstraint,
            kConstraint.shape.count == 4
        else {
            throw CohereAsrError.decodingFailed(
                "Decoder at \(path) is not cache-external (missing rank-4 k_cache_0).")
        }
        let kvHeads = Self.maxExtent(of: kConstraint, dimension: 1)
        let headDim = Self.maxExtent(of: kConstraint, dimension: 3)
        guard kvHeads > 0, headDim > 0 else {
            throw CohereAsrError.decodingFailed(
                "Decoder at \(path) declares an empty KV head layout (k_cache_0 shape \(kConstraint.shape)).")
        }
        return (layers, kvHeads, headDim)
    }

    /// Number of consecutive layers `0..<n` that have both a `k_cache_N` and
    /// a `v_cache_N` input.
    static func decoderLayerCount(inputNames: [String]) -> Int {
        let names = Set(inputNames)
        var n = 0
        while names.contains("k_cache_\(n)"), names.contains("v_cache_\(n)") { n += 1 }
        return n
    }

    /// Per-model compute units for `loadModels`: the per-model value wins,
    /// then the shared value, then the model's default.
    static func resolveComputeUnits(
        shared: MLComputeUnits?, encoder: MLComputeUnits?, decoder: MLComputeUnits?
    ) -> (encoder: MLComputeUnits, decoder: MLComputeUnits) {
        return (
            encoder: encoder ?? shared ?? defaultEncoderComputeUnits,
            decoder: decoder ?? shared ?? defaultDecoderComputeUnits
        )
    }

    /// Log label for a compute-unit choice.
    public static func describe(_ units: MLComputeUnits) -> String {
        switch units {
        case .cpuOnly: return "cpu-only"
        case .cpuAndGPU: return "cpu-gpu"
        case .cpuAndNeuralEngine: return "cpu-ane"
        case .all: return "all"
        @unknown default: return "unknown"
        }
    }

    /// Read the KV-cache length from the decoder's `k_cache_0` input shape
    /// (`[1, heads, slots, headDim]`) instead of assuming a constant, so the
    /// 108-slot and 256-slot exports load through the same path. Static
    /// variants must declare a matching `[1, 1, 1, slots]` `attention_mask`.
    static func probeCacheLength(
        decoder: MLModel, variant: DecoderVariant, path: String
    ) throws -> Int {
        let inputs = decoder.modelDescription.inputDescriptionsByName
        guard let kDesc = inputs["k_cache_0"], kDesc.type == .multiArray,
            let kConstraint = kDesc.multiArrayConstraint, kConstraint.shape.count == 4
        else {
            throw CohereAsrError.decodingFailed(
                "Decoder at \(path) is not cache-external (missing rank-4 k_cache_0).")
        }
        let slots = Self.maxExtent(of: kConstraint, dimension: 2)
        guard slots > 0 else {
            throw CohereAsrError.decodingFailed(
                "Decoder at \(path) declares an empty KV cache (k_cache_0 shape \(kConstraint.shape)).")
        }
        if variant.usesStaticSelfMask {
            guard let mDesc = inputs["attention_mask"], mDesc.type == .multiArray,
                let mConstraint = mDesc.multiArrayConstraint, !mConstraint.shape.isEmpty,
                Self.maxExtent(of: mConstraint, dimension: mConstraint.shape.count - 1) == slots
            else {
                throw CohereAsrError.decodingFailed(
                    "Decoder at \(path): static attention_mask length does not match the "
                        + "\(slots)-slot KV cache (variant \(variant)).")
            }
        }
        return slots
    }

    /// Largest size an input can take along `dimension`: the declared size for
    /// a fixed shape, the upper bound of a range, or the widest enumerated
    /// shape. The shipped exports are fixed-shape; the fallback keeps a
    /// flexible export from reporting its (small) default shape as capacity.
    static func maxExtent(of constraint: MLMultiArrayConstraint, dimension: Int) -> Int {
        return maxExtent(
            shape: constraint.shape,
            shapeConstraint: constraint.shapeConstraint,
            dimension: dimension)
    }

    static func maxExtent(
        shape: [NSNumber], shapeConstraint: MLMultiArrayShapeConstraint?, dimension: Int
    ) -> Int {
        guard dimension >= 0, dimension < shape.count else { return 0 }
        guard let shapeConstraint else { return shape[dimension].intValue }
        switch shapeConstraint.type {
        case .range:
            let ranges = shapeConstraint.sizeRangeForDimension
            guard dimension < ranges.count else { return shape[dimension].intValue }
            let range = ranges[dimension].rangeValue
            return range.location + range.length - 1
        case .enumerated:
            let widest = shapeConstraint.enumeratedShapes.compactMap { shape -> Int? in
                dimension < shape.count ? shape[dimension].intValue : nil
            }.max()
            return widest ?? shape[dimension].intValue
        case .unspecified:
            return shape[dimension].intValue
        @unknown default:
            return shape[dimension].intValue
        }
    }

    private static func loadVocabulary(vocabDir: URL) throws -> [Int: String] {
        let vocabURL = vocabDir.appendingPathComponent("vocab.json")
        let data = try Data(contentsOf: vocabURL)
        let json = try JSONSerialization.jsonObject(with: data)
        guard let dict = json as? [String: String] else {
            throw CohereAsrError.modelNotFound("Invalid vocab.json format")
        }
        var vocab: [Int: String] = [:]
        vocab.reserveCapacity(dict.count)
        for (key, value) in dict {
            if let tokenId = Int(key) { vocab[tokenId] = value }
        }
        pipelineLogger.info("Loaded vocabulary with \(vocab.count) tokens")
        return vocab
    }

    // MARK: Transcribe

    public struct TranscriptionResult: Sendable {
        public let text: String
        public let tokenIds: [Int]
        /// Encoder time summed over the windows of this call. With
        /// `transcribeLong(maxConcurrency:)` above 1 the windows overlap in
        /// time, so this and `decoderSeconds` can exceed `totalSeconds`.
        public let encoderSeconds: Double
        public let decoderSeconds: Double
        public let totalSeconds: Double
        /// Number of 35 s windows whose decode loop exhausted the token
        /// budget without emitting EOS. Non-zero means the tail of those
        /// windows was dropped; the budget is `maxNewTokens` or, by default,
        /// the decoder's cache length minus the prompt.
        public let cappedWindows: Int
    }

    /// Output-token budget for one window: the caller's `maxNewTokens` if
    /// given, otherwise everything the KV cache can hold. The decode loop
    /// runs at most `cacheLength` steps (one cache slot each); the last
    /// prompt step already yields the first output, so the prompt costs
    /// `promptCount - 1` steps and the capacity is `cacheLength - promptCount + 1`:
    /// with the 10-token 03-2026 prompt 99 on a 108-slot cache and 247 on 256,
    /// with the 6-token 2.0 prompt 103 and 251. Either way the budget never
    /// exceeds the cache.
    static func resolveMaxNewTokens(
        requested: Int?, cacheLength: Int, promptCount: Int
    ) -> Int {
        let capacity = max(0, cacheLength - promptCount + 1)
        guard let requested = requested else { return capacity }
        return max(0, min(requested, capacity))
    }

    /// Decode steps needed to emit `maxNewTokens` outputs after a
    /// `promptCount`-token prompt, bounded by the cache. Outputs start at step
    /// `promptCount - 1`, so `steps - (promptCount - 1)` tokens come out.
    static func decodeStepCount(maxNewTokens: Int, promptCount: Int, cacheLength: Int) -> Int {
        return max(0, min(maxNewTokens + promptCount - 1, cacheLength))
    }

    /// Everything a window decode needs besides its audio, resolved once per call
    /// so serial and concurrent windows run with identical settings.
    struct WindowSettings: Sendable {
        let prompt: [Int]
        let budget: Int
        let repetitionPenalty: Float
        let noRepeatNgram: Int

        init(
            models: LoadedModels,
            language: CohereAsrConfig.Language?,
            transcriptMode: CohereAsrConfig.TranscriptMode,
            maxNewTokens: Int?,
            repetitionPenalty: Float?,
            noRepeatNgram: Int?
        ) throws {
            prompt = try models.model.promptSequence(language: language, mode: transcriptMode)
            budget = CoherePipeline.resolveMaxNewTokens(
                requested: maxNewTokens, cacheLength: models.cacheLength, promptCount: prompt.count)
            self.repetitionPenalty = repetitionPenalty ?? models.model.defaultRepetitionPenalty
            self.noRepeatNgram = noRepeatNgram ?? models.model.defaultNoRepeatNgram
            guard self.repetitionPenalty > 0 else {
                throw CohereAsrError.invalidInput(
                    "repetitionPenalty must be positive (1.0 disables it), got \(self.repetitionPenalty)")
            }
        }
    }

    /// Transcribe up to 35 s of 16 kHz mono audio in one window.
    ///
    /// Omitting `language` means English on every model. Pass `nil` to let
    /// Cohere Transcribe 2.0 detect the language (`<|unklang|>`, the upstream
    /// default); 03-2026 does not support detection and throws on `nil`.
    /// `transcriptMode` picks verbatim or clean output on 2.0 and is ignored
    /// by 03-2026. `repetitionPenalty` / `noRepeatNgram` default to the
    /// model's values (`CohereAsrConfig.Model.defaultRepetitionPenalty`,
    /// `defaultNoRepeatNgram`): the 03-2026 anti-loop filters, none for 2.0.
    public func transcribe(
        audio: [Float],
        models: LoadedModels,
        language: CohereAsrConfig.Language? = .english,
        transcriptMode: CohereAsrConfig.TranscriptMode = .verbatim,
        maxNewTokens: Int? = nil,
        repetitionPenalty: Float? = nil,
        noRepeatNgram: Int? = nil,
        streamToken: UInt64? = nil
    ) async throws -> TranscriptionResult {
        let settings = try WindowSettings(
            models: models, language: language, transcriptMode: transcriptMode,
            maxNewTokens: maxNewTokens, repetitionPenalty: repetitionPenalty, noRepeatNgram: noRepeatNgram)
        return try await Self.transcribeWindow(
            audio: audio,
            streamToken: streamToken,
            models: models,
            settings: settings,
            melExtractor: melExtractor,
            label: nil
        )
    }

    /// Mel → encoder → cache-external decode → detokenize for one window of at
    /// most 35 s. `transcribe` and every `transcribeLong` window, serial or
    /// concurrent, go through here so they throw and log the same way. The
    /// actor's `CohereMelSpectrogram` is shared across windows (filterbank
    /// and FFT setup built once per pipeline; its incremental prefix cache
    /// is lock-serialized inside `computeInto`).
    private static func transcribeWindow(
        audio: [Float],
        streamToken: UInt64? = nil,
        models: LoadedModels,
        settings: WindowSettings,
        melExtractor: CohereMelSpectrogram,
        label: String?
    ) async throws -> TranscriptionResult {
        let total0 = CFAbsoluteTimeGetCurrent()

        // Cancelled streams must not burn a mel pass + ANE encode on a
        // window nobody will read (key-up stopStreaming relies on this).
        try Task.checkCancellation()

        guard melExtractor.validFrameCount(forSamples: audio.count) > 0 else {
            throw CohereAsrError.invalidInput("Audio too short to extract mel features")
        }

        // 1+2) Mel spectrogram written directly into the pooled encoder input slot
        let enc0 = CFAbsoluteTimeGetCurrent()
        let (encoderHidden, encoderValid) = try await runEncoder(
            audio: audio,
            streamToken: streamToken,
            melExtractor: melExtractor,
            encoder: models.encoder,
            model: models.model
        )
        let encoderSecs = CFAbsoluteTimeGetCurrent() - enc0
        try Task.checkCancellation()

        // 3) Cache-external decode
        let dec0 = CFAbsoluteTimeGetCurrent()
        let decoded = try await decodeCacheExternal(
            encoderHidden: encoderHidden,
            encoderValidFrames: encoderValid,
            prompt: settings.prompt,
            maxNewTokens: settings.budget,
            repetitionPenalty: settings.repetitionPenalty,
            noRepeatNgram: settings.noRepeatNgram,
            decoder: models.decoder,
            numLayers: models.numDecoderLayers,
            kvHeads: models.numKVHeads,
            headDim: models.headDim,
            cacheLength: models.cacheLength,
            cacheDType: models.cacheDataType,
            useStaticSelfMask: models.decoderVariant.usesStaticSelfMask)
        let decoderSecs = CFAbsoluteTimeGetCurrent() - dec0
        let prefix = label.map { "\($0): " } ?? ""
        if decoded.hitCap {
            pipelineLogger.warning(
                "\(prefix)Window hit the \(settings.budget)-token decode cap without EOS "
                    + "(\(models.cacheLength)-slot cache); trailing speech in this window was dropped.")
        }
        if let label {
            pipelineLogger.debug(
                "\(label): \(decoded.tokens.count) tokens, "
                    + "encoder \(String(format: "%.2f", encoderSecs))s, "
                    + "decoder \(String(format: "%.2f", decoderSecs))s"
                    + (decoded.hitCap ? ", hit cap" : ""))
        }

        // 4) Detokenize
        let text = convertTokensToText(decoded.tokens, vocabulary: models.vocabulary)

        return TranscriptionResult(
            text: text,
            tokenIds: decoded.tokens,
            encoderSeconds: encoderSecs,
            decoderSeconds: decoderSecs,
            totalSeconds: CFAbsoluteTimeGetCurrent() - total0,
            cappedWindows: decoded.hitCap ? 1 : 0)
    }

    // MARK: Long-form (sliding-window over the 35 s single-chunk encoder)

    /// How `transcribeLong` cuts audio longer than one 35 s encoder window.
    /// Audio that fits one window is decoded as one window whatever the mode.
    public enum ChunkingMode: Sendable, Equatable {
        /// `.pauseAligned()` for a named language written without spaces
        /// (Japanese, Chinese), `.sliding` for everything else, including a
        /// detected language. The default.
        case automatic
        /// 35 s windows every 30 s, stitched at the longest common token run
        /// inside the 5 s overlap (upstream `overlap_chunk_second: 5`).
        case sliding
        /// Non-overlapping chunks of at most `maxSeconds` (clamped to 5...35),
        /// each ending at the quietest 100 ms of the `searchSeconds` before
        /// that limit (clamped to 1...maxSeconds/2). The defaults are the
        /// values the Japanese/Chinese path was measured with in #1140. Long
        /// multi-speaker recordings whose seams the sliding merge gets wrong
        /// are the other use.
        case pauseAligned(
            maxSeconds: Float = CohereAsrConfig.pauseChunkSeconds,
            searchSeconds: Float = CohereAsrConfig.pauseSearchSeconds)
    }

    /// Whether every sample stays below `peakThreshold` (default `1e-3`,
    /// -60 dBFS). A peak gate rather than window RMS, so a brief quiet
    /// utterance inside an otherwise silent window keeps the window.
    public static func isEffectivelySilent(
        _ samples: ArraySlice<Float>, peakThreshold: Float = 1e-3
    ) -> Bool {
        guard !samples.isEmpty else { return true }
        var peak: Float = 0
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            vDSP_maxmgv(base, 1, &peak, vDSP_Length(buf.count))
        }
        return peak < peakThreshold
    }

    /// Pause-chunk geometry for `mode` and `language`, in samples after the
    /// clamps; `nil` means sliding windows.
    static func pauseGeometry(
        for mode: ChunkingMode, language: CohereAsrConfig.Language?,
        sampleRate: Int = CohereAsrConfig.sampleRate
    ) -> (maxSamples: Int, searchSamples: Int)? {
        switch mode {
        case .automatic:
            guard let language, language.writesWithoutSpaces else { return nil }
            return pauseGeometry(for: .pauseAligned(), language: language, sampleRate: sampleRate)
        case .sliding:
            return nil
        case .pauseAligned(let maxSeconds, let searchSeconds):
            let maxS = min(max(5.0, maxSeconds), CohereAsrConfig.maxAudioSeconds)
            let searchS = min(max(1.0, searchSeconds), maxS * 0.5)
            return (Int(maxS * Float(sampleRate)), Int(searchS * Float(sampleRate)))
        }
    }

    /// `windowSamples`-long windows every `hopSamples` over `count` samples.
    /// A final window that would hold nothing but the previous window's
    /// overlap is dropped.
    static func slidingWindowRanges(count: Int, windowSamples: Int, hopSamples: Int) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var start = 0
        while start < count {
            let end = min(start + windowSamples, count)
            if !ranges.isEmpty, end - start <= windowSamples - hopSamples { break }
            ranges.append(start..<end)
            if end >= count { break }
            start += hopSamples
        }
        return ranges
    }

    /// Join per-window token streams in order. Windows that share audio are
    /// merged at the longest common token run in the overlap
    /// (`mergeTokenStreams`); windows that do not (pause chunks, or sliding
    /// windows separated by a skipped silent window) are concatenated, since
    /// the merge heuristic would otherwise cut speech at a chance repeat.
    static func stitchTokens(_ windows: [(range: Range<Int>, tokens: [Int])]) -> [Int] {
        var out: [Int] = []
        var previousEnd: Int?
        for window in windows {
            if let previousEnd, previousEnd > window.range.lowerBound {
                out = mergeTokenStreams(prefix: out, suffix: window.tokens)
            } else {
                out += window.tokens
            }
            previousEnd = window.range.upperBound
        }
        return out
    }

    /// Whether `text` reads as a script written without spaces: it has
    /// Han, Hiragana or Katakana characters and no internal whitespace.
    static func looksSpaceless(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return false }
        return trimmed.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0xFF66...0xFF9F:
                return true
            default:
                return false
            }
        }
    }

    /// Transcribe arbitrary-length audio.
    ///
    /// Audio that fits one 35 s encoder window is decoded as one window and
    /// is byte-identical to `transcribe()`, whatever `chunking` says. Longer
    /// audio is cut per `chunking`: by default 35 s windows every 30 s whose
    /// 5 s overlap is stitched at the longest common token run (upstream
    /// `overlap_chunk_second: 5`), or, for a named Japanese or Chinese,
    /// non-overlapping chunks of at most 20 s that end at pauses, because the
    /// sliding window loses whole sentences there (#1140). Each window gets
    /// its own encoder pass (fixed `[1, 128, 3500]` mel) and a fresh decoder
    /// cache.
    ///
    /// `skipSilentWindows` drops windows whose peak stays below -60 dBFS
    /// (`isEffectivelySilent`) before they reach the encoder; neighbours of a
    /// skipped window are concatenated, not merged. `maxConcurrency` runs that
    /// many windows at once through the shared encoder and decoder; with
    /// values above 1 the `encoderSeconds` / `decoderSeconds` sums cover
    /// overlapping time and can exceed `totalSeconds`.
    ///
    /// Text: pause chunks of a language written without spaces (named, or
    /// detected when every chunk reads as Han or kana) are joined directly;
    /// otherwise the stitched tokens are detokenized.
    public func transcribeLong(
        audio: [Float],
        models: LoadedModels,
        language: CohereAsrConfig.Language? = .english,
        transcriptMode: CohereAsrConfig.TranscriptMode = .verbatim,
        maxNewTokens: Int? = nil,
        repetitionPenalty: Float? = nil,
        noRepeatNgram: Int? = nil,
        chunking: ChunkingMode = .automatic,
        skipSilentWindows: Bool = false,
        maxConcurrency: Int = 1
    ) async throws -> TranscriptionResult {
        let total0 = CFAbsoluteTimeGetCurrent()
        let settings = try WindowSettings(
            models: models, language: language, transcriptMode: transcriptMode,
            maxNewTokens: maxNewTokens, repetitionPenalty: repetitionPenalty, noRepeatNgram: noRepeatNgram)

        let sr = CohereAsrConfig.sampleRate
        let windowSamples = Int(CohereAsrConfig.maxAudioSeconds) * sr
        let hopSamples = Int(CohereAsrConfig.chunkHopSeconds) * sr

        // One window is one window, whatever the mode.
        if audio.count <= windowSamples {
            if skipSilentWindows, Self.isEffectivelySilent(audio[...]) {
                return Self.emptyResult(since: total0)
            }
            return try await Self.transcribeWindow(
                audio: audio, models: models, settings: settings, melExtractor: melExtractor, label: nil)
        }

        // Language detection (`nil`) cannot tell a spaceless script apart, so
        // detected Japanese/Chinese takes the sliding window under
        // `.automatic`; name the language, or pass `.pauseAligned()`.
        if language == nil, chunking == .automatic {
            pipelineLogger.info(
                "Long audio with language detection uses the 35 s sliding window; "
                    + "pass .japanese or .chinese, or chunking: .pauseAligned(), for pause-aligned chunks (#1140).")
        }

        let pause = Self.pauseGeometry(for: chunking, language: language)
        var ranges: [Range<Int>]
        if let pause {
            ranges = Self.pauseAlignedChunks(
                audio,
                maxChunkSamples: pause.maxSamples,
                searchSamples: pause.searchSamples,
                windowSamples: CohereAsrConfig.pauseEnergyWindowSamples)
        } else {
            ranges = Self.slidingWindowRanges(count: audio.count, windowSamples: windowSamples, hopSamples: hopSamples)
        }
        if skipSilentWindows {
            let kept = ranges.filter { !Self.isEffectivelySilent(audio[$0]) }
            if kept.count < ranges.count {
                pipelineLogger.info("Skipped \(ranges.count - kept.count) silent window(s) of \(ranges.count).")
            }
            ranges = kept
            if ranges.isEmpty { return Self.emptyResult(since: total0) }
        }

        let windows = try await Self.decodeWindows(
            ranges, of: audio, models: models, settings: settings,
            melExtractor: melExtractor, maxConcurrency: maxConcurrency)

        var encoderSecs: Double = 0
        var decoderSecs: Double = 0
        var cappedWindows = 0
        for window in windows {
            encoderSecs += window.result.encoderSeconds
            decoderSecs += window.result.decoderSeconds
            cappedWindows += window.result.cappedWindows
        }
        let tokens = Self.stitchTokens(windows.map { ($0.range, $0.result.tokenIds) })

        let text: String
        let texts = windows.map { $0.result.text.trimmingCharacters(in: .whitespacesAndNewlines) }
        let spaceless = language?.writesWithoutSpaces ?? texts.filter { !$0.isEmpty }.allSatisfy(Self.looksSpaceless)
        if pause != nil, spaceless {
            // The SentencePiece `▁` that opens each chunk would otherwise turn
            // into a space inside a script that has none.
            text = texts.filter { !$0.isEmpty }.joined()
        } else {
            text = Self.convertTokensToText(tokens, vocabulary: models.vocabulary)
        }

        return TranscriptionResult(
            text: text,
            tokenIds: tokens,
            encoderSeconds: encoderSecs,
            decoderSeconds: decoderSecs,
            totalSeconds: CFAbsoluteTimeGetCurrent() - total0,
            cappedWindows: cappedWindows)
    }

    private static func emptyResult(since start: CFAbsoluteTime) -> TranscriptionResult {
        TranscriptionResult(
            text: "", tokenIds: [], encoderSeconds: 0, decoderSeconds: 0,
            totalSeconds: CFAbsoluteTimeGetCurrent() - start, cappedWindows: 0)
    }

    /// Decode `ranges` of `audio` through `transcribeWindow`, at most
    /// `maxConcurrency` at a time, returning the results in range order. Mel
    /// runs inside each task alongside the other windows' encoder and decoder
    /// work. An error in one window cancels the rest; so does cancelling the
    /// calling task.
    private static func decodeWindows(
        _ ranges: [Range<Int>],
        of audio: [Float],
        models: LoadedModels,
        settings: WindowSettings,
        melExtractor: CohereMelSpectrogram,
        maxConcurrency: Int
    ) async throws -> [(range: Range<Int>, result: TranscriptionResult)] {
        let width = max(1, min(maxConcurrency, ranges.count))
        let sr = Double(CohereAsrConfig.sampleRate)
        var results = [TranscriptionResult?](repeating: nil, count: ranges.count)

        try await withThrowingTaskGroup(of: (Int, TranscriptionResult).self) { group in
            var next = 0
            func addNext() {
                guard next < ranges.count else { return }
                let index = next
                next += 1
                let range = ranges[index]
                let chunk = Array(audio[range])
                let label = String(
                    format: "Window %d [%.2fs, %.2fs)", index, Double(range.lowerBound) / sr,
                    Double(range.upperBound) / sr)
                _ = group.addTaskUnlessCancelled {
                    try Task.checkCancellation()
                    let result = try await transcribeWindow(
                        audio: chunk, models: models, settings: settings, melExtractor: melExtractor, label: label)
                    return (index, result)
                }
            }
            for _ in 0..<width { addNext() }
            while let (index, result) = try await group.next() {
                results[index] = result
                addNext()
            }
        }

        var out: [(range: Range<Int>, result: TranscriptionResult)] = []
        out.reserveCapacity(ranges.count)
        for (range, result) in zip(ranges, results) {
            guard let result else {
                throw CohereAsrError.decodingFailed("Window \(range) was not decoded (cancelled).")
            }
            out.append((range, result))
        }
        return out
    }

    /// Cut `audio` into contiguous, non-overlapping chunks of at most
    /// `maxChunkSamples`, each ending at a pause.
    ///
    /// Port of upstream `split_audio_chunks_energy` with configurable lengths:
    /// from each chunk start, the cut goes at the start of the
    /// `windowSamples`-long window with the least energy among those stepped
    /// through the `searchSamples` before the chunk limit. Audio that fits in
    /// one chunk is returned whole.
    static func pauseAlignedChunks(
        _ audio: [Float],
        maxChunkSamples: Int,
        searchSamples: Int,
        windowSamples: Int
    ) -> [Range<Int>] {
        guard audio.count > maxChunkSamples, maxChunkSamples > 0 else {
            return audio.isEmpty ? [] : [0..<audio.count]
        }

        var chunks: [Range<Int>] = []
        var start = 0
        while start < audio.count {
            let limit = start + maxChunkSamples
            if limit >= audio.count {
                chunks.append(start..<audio.count)
                break
            }
            let cut = quietestWindowStart(
                audio, from: max(start, limit - searchSamples), to: limit, windowSamples: windowSamples)
            // A cut at the chunk start would never advance.
            let end = max(start + 1, cut)
            chunks.append(start..<end)
            start = end
        }
        return chunks
    }

    /// Start of the lowest-energy `windowSamples` window stepped through
    /// `[from, to)`; the midpoint when the range is shorter than one window.
    static func quietestWindowStart(
        _ audio: [Float], from: Int, to: Int, windowSamples: Int
    ) -> Int {
        guard to - from >= windowSamples, windowSamples > 0 else { return (from + to) / 2 }
        var quietest = from
        var lowest = Float.infinity
        audio.withUnsafeBufferPointer { samples in
            var offset = from
            // `<=`: the final full window ending exactly at `to` is a candidate.
            while offset + windowSamples <= to {
                var energy: Float = 0
                vDSP_svesq(samples.baseAddress! + offset, 1, &energy, vDSP_Length(windowSamples))
                if energy < lowest {
                    lowest = energy
                    quietest = offset
                }
                offset += windowSamples
            }
        }
        return quietest
    }

    /// Merge two adjacent chunk token streams using longest-common-substring.
    ///
    /// Both chunks transcribe ~5 s of identical audio at their seam, so their
    /// token IDs share a common run near the prefix's tail / the suffix's
    /// head. We search a bounded window (`windowTokens` tokens at the
    /// boundary) for the longest common substring of length ≥ `minMatch`. On
    /// a hit the seam is cut at the end of the matched run: the prefix is
    /// kept up to and including the run, the suffix from just after it. Both
    /// sides' copies of the overlap audio beyond the run are therefore
    /// dropped exactly once — keeping the whole prefix would emit the audio
    /// after the run twice (once per window). On a miss we concatenate
    /// plainly — better to duplicate a few tokens than to lose content.
    ///
    /// Ties between equally long runs go to the one closest to the prefix's
    /// end, so a phrase repeated inside the prefix window does not cut the
    /// seam early and drop the text between its two occurrences.
    ///
    /// For a genuine seam the prefix tokens after the run plus the suffix
    /// tokens up to the run's end together cover the overlap audio once, so
    /// their sum is about the overlap's token count (~30 for dense speech). A
    /// match whose cut would drop more than `windowTokens` tokens in total is
    /// a chance repeat of a common phrase, not the seam, and is ignored.
    static func mergeTokenStreams(
        prefix: [Int],
        suffix: [Int],
        windowTokens: Int = 48,
        minMatch: Int = 4
    ) -> [Int] {
        if prefix.isEmpty { return suffix }
        if suffix.isEmpty { return prefix }

        let pTail = Array(prefix.suffix(windowTokens))
        let sHead = Array(suffix.prefix(windowTokens))
        let m = pTail.count
        let n = sHead.count
        if m == 0 || n == 0 { return prefix + suffix }

        // Classic LCS-substring DP (O(m·n), m,n ≤ windowTokens).
        var dp = [Int](repeating: 0, count: n + 1)
        var bestLen = 0
        var bestPEnd = 0  // index in pTail (exclusive) where the match ends
        var bestSEnd = 0  // index in sHead (exclusive) where the match ends
        for i in 1...m {
            var prev = 0
            for j in 1...n {
                let temp = dp[j]
                if pTail[i - 1] == sHead[j - 1] {
                    dp[j] = prev + 1
                    // Ties go to the later prefix position (larger i); for the
                    // same prefix position the earliest suffix position wins.
                    if dp[j] > bestLen || (dp[j] == bestLen && i > bestPEnd) {
                        bestLen = dp[j]
                        bestPEnd = i
                        bestSEnd = j
                    }
                } else {
                    dp[j] = 0
                }
                prev = temp
            }
        }

        guard bestLen >= minMatch else { return prefix + suffix }
        let prefixDrop = m - bestPEnd
        guard prefixDrop + bestSEnd <= windowTokens else { return prefix + suffix }

        // Cut both streams at the end of the matched run.
        return Array(prefix.prefix(prefix.count - prefixDrop)) + Array(suffix.dropFirst(bestSEnd))
    }

    // MARK: Encoder

    private static func runEncoder(
        audio: [Float],
        streamToken: UInt64?,
        melExtractor: CohereMelSpectrogram,
        encoder: MLModel,
        model: CohereAsrConfig.Model
    ) async throws -> (hidden: MLMultiArray, encoderValidFrames: Int) {
        let nMels = CohereAsrConfig.numMelBins
        let nFrames = 3_500

        let slot = try encoderInputPool.acquire(nMels: nMels, nFrames: nFrames)
        defer { encoderInputPool.release(slot) }

        var featureLength = 0
        slot.mel.withUnsafeMutableBytes { raw, _ in
            guard raw.count >= nMels * nFrames * MemoryLayout<Float>.stride,
                  let melPtr = raw.bindMemory(to: Float.self).baseAddress
            else { return }
            featureLength = melExtractor.computePaddedInto(
                audio: audio,
                streamToken: streamToken,
                fixedFrames: nFrames,
                destination: melPtr
            )
        }
        guard featureLength > 0 else {
            throw CohereAsrError.invalidInput("Audio too short to extract mel features")
        }
        slot.featLen[0] = NSNumber(value: featureLength)

        // Async prediction suspends instead of occupying a cooperative
        // thread for the whole ANE encode.
        let out = try await encoder.prediction(from: slot.provider)
        guard let hidden = out.featureValue(for: "hidden_states")?.multiArrayValue else {
            throw CohereAsrError.encodingFailed("Encoder output missing 'hidden_states'")
        }
        let encoderSeqLen = hidden.shape[1].intValue
        let encoderValid = model.encoderValidFrames(
            featureLength: featureLength, encoderSeqLen: encoderSeqLen)
        return (hidden, encoderValid)
    }

    /// ceil(feature_length * 438 / 3500), clamped to [1, encoderSeqLen]: the
    /// 03-2026 estimate. 2.0 uses the exact subsampling arithmetic in
    /// `CohereAsrConfig.Model.encoderValidFrames`.
    public static func encoderValidFrames(
        featureLength: Int, encoderSeqLen: Int,
        melFrames: Int = 3_500, encoderFrames: Int = 438
    ) -> Int {
        let raw = Int((Double(featureLength * encoderFrames) / Double(melFrames)).rounded(.up))
        return max(1, min(raw, encoderSeqLen))
    }

    // MARK: Decoder (cache-external with corrected mask + penalties)

    private struct DecodeOutput {
        let tokens: [Int]
        /// The loop ran out of budget before the model emitted EOS.
        let hitCap: Bool
    }

    private static func decodeCacheExternal(
        encoderHidden: MLMultiArray,
        encoderValidFrames: Int,
        prompt: [Int],
        maxNewTokens: Int,
        repetitionPenalty: Float,
        noRepeatNgram: Int,
        decoder: MLModel,
        numLayers: Int,
        kvHeads: Int,
        headDim: Int,
        cacheLength: Int,
        cacheDType: MLMultiArrayDataType,
        useStaticSelfMask: Bool
    ) async throws -> DecodeOutput {
        let cacheShape: [NSNumber] = [
            1,
            NSNumber(value: kvHeads),
            NSNumber(value: cacheLength),
            NSNumber(value: headDim),
        ]

        var kCaches: [MLMultiArray] = []
        var vCaches: [MLMultiArray] = []
        kCaches.reserveCapacity(numLayers)
        vCaches.reserveCapacity(numLayers)
        for _ in 0..<numLayers {
            let k = try MLMultiArray(shape: cacheShape, dataType: cacheDType)
            let v = try MLMultiArray(shape: cacheShape, dataType: cacheDType)
            Self.zeroFill(k)
            Self.zeroFill(v)
            kCaches.append(k)
            vCaches.append(v)
        }

        let encoderSeqLen = encoderHidden.shape[1].intValue
        let crossMask = try Self.buildCrossAttentionMask(
            encoderSeqLen: encoderSeqLen,
            encoderValid: encoderValidFrames,
            dtype: cacheDType)

        var outputTokens: [Int] = []
        outputTokens.reserveCapacity(cacheLength)
        var currentToken = prompt[0]
        var sawEos = false
        let effectiveMax = Self.decodeStepCount(
            maxNewTokens: maxNewTokens, promptCount: prompt.count, cacheLength: cacheLength)

        // Reuse fixed-shape scalar inputs and feature wrappers across steps.
        // KV caches intentionally stay as Core ML output objects (ANE-resident IOSurfaces)
        // rather than CPU outputBackings to avoid per-step ANE->CPU copies.
        let inputId = try MLMultiArray(shape: [1, 1], dataType: .int32)
        let positionId = try MLMultiArray(shape: [1, 1], dataType: .int32)
        let inputIdVal = MLFeatureValue(multiArray: inputId)
        let positionIdVal = MLFeatureValue(multiArray: positionId)
        let encHiddenVal = MLFeatureValue(multiArray: encoderHidden)
        let crossMaskVal = MLFeatureValue(multiArray: crossMask)
        let kInNames = (0..<numLayers).map { "k_cache_\($0)" }
        let vInNames = (0..<numLayers).map { "v_cache_\($0)" }
        let kOutNames = (0..<numLayers).map { "k_cache_\($0)_out" }
        let vOutNames = (0..<numLayers).map { "v_cache_\($0)_out" }

        // For static v2/v3 decoders, pre-fill the additive causal mask once with -1e4
        // and unmask a single slot (`selfMask[step] = 0`) on each decode step.
        let staticSelfMask: MLMultiArray?
        let staticSelfMaskVal: MLFeatureValue?
        if useStaticSelfMask {
            let mask = try MLMultiArray(shape: [1, 1, 1, NSNumber(value: cacheLength)], dataType: cacheDType)
            Self.fill(mask, range: 0..<cacheLength, with: Self.maskedValue)
            staticSelfMask = mask
            staticSelfMaskVal = MLFeatureValue(multiArray: mask)
        } else {
            staticSelfMask = nil
            staticSelfMaskVal = nil
        }

        var initialInputs: [String: MLFeatureValue] = [
            "input_id": inputIdVal,
            "position_id": positionIdVal,
            "encoder_hidden_states": encHiddenVal,
            "cross_attention_mask": crossMaskVal,
        ]
        if let val = staticSelfMaskVal {
            initialInputs["attention_mask"] = val
        } else {
            initialInputs["attention_mask"] = MLFeatureValue(multiArray: crossMask) // replaced before first step
        }
        for i in 0..<numLayers {
            initialInputs[kInNames[i]] = MLFeatureValue(multiArray: kCaches[i])
            initialInputs[vInNames[i]] = MLFeatureValue(multiArray: vCaches[i])
        }
        let provider = DecoderInputProvider(features: initialInputs)

        // Mirrors the guards inside applyRepetitionPenalty / applyNoRepeatNgram,
        // so the fast path is taken exactly when both helpers would be no-ops.
        let needsPenalties = repetitionPenalty != 1.0 || noRepeatNgram > 0
        var logitBuf: [Float] = []
        var penaltyState = PenaltyState()

        for step in 0..<effectiveMax {
            // A cancelled transcription stops between steps instead of
            // finishing the window (#1237).
            try Task.checkCancellation()
            if step < prompt.count { currentToken = prompt[step] }

            let currentToken32 = Int32(currentToken)
            let step32 = Int32(step)
            inputId.withUnsafeMutableBytes { raw, _ in
                if raw.count >= MemoryLayout<Int32>.stride,
                   let ptr = raw.bindMemory(to: Int32.self).baseAddress
                {
                    ptr[0] = currentToken32
                }
            }
            positionId.withUnsafeMutableBytes { raw, _ in
                if raw.count >= MemoryLayout<Int32>.stride,
                   let ptr = raw.bindMemory(to: Int32.self).baseAddress
                {
                    ptr[0] = step32
                }
            }

            if let mask = staticSelfMask {
                // Slot `step` is written this step; every earlier slot is already open.
                Self.fill(mask, range: step..<(step + 1), with: 0)
            } else {
                let dynMask = try Self.buildSelfAttentionMask(
                    step: step, length: cacheLength, useStatic: false, dtype: cacheDType)
                provider.set(MLFeatureValue(multiArray: dynMask), for: "attention_mask")
            }

            // Async prediction suspends off the cooperative pool while the ANE
            // runs each decoder step (avoids blocking cooperative threads).
            let out = try await decoder.prediction(from: provider)

            let nextToken: Int
            if step < prompt.count - 1 {
                // Prompt-feeding step: output logits are discarded and the next input is forced.
                nextToken = prompt[step + 1]
            } else {
                guard let logits = out.featureValue(for: "logits")?.multiArrayValue else {
                    throw CohereAsrError.decodingFailed("Decoder output missing 'logits'")
                }
                let contiguous = Self.isContiguous(logits)
                if !needsPenalties && contiguous && logits.dataType == .float32 {
                    // Plain greedy: argmax straight off the output buffer, same
                    // vDSP call (and tie / NaN behaviour) as the penalty path.
                    // withUnsafeBytes (not raw dataPointer): synchronizes
                    // IOSurface-backed ANE outputs; dataPointer is deprecated
                    // and can hand back stale bytes.
                    let count = logits.count
                    nextToken = logits.withUnsafeBytes { raw -> Int in
                        guard raw.count >= count * MemoryLayout<Float>.stride,
                              let ptr = raw.bindMemory(to: Float.self).baseAddress
                        else {
                            return Self.argmaxSlow(logits)
                        }
                        return Self.argmax(ptr, count: count)
                    }
                } else if !needsPenalties && contiguous && logits.dataType == .float16 {
                    // Plain greedy on FP16 logits: scan the half values directly
                    // instead of expanding the whole vocabulary to Float32.
                    let count = logits.count
                    nextToken = logits.withUnsafeBytes { raw -> Int in
                        guard raw.count >= count * MemoryLayout<UInt16>.stride,
                              let ptr = raw.bindMemory(to: UInt16.self).baseAddress
                        else {
                            return Self.argmaxSlow(logits)
                        }
                        return Self.argmaxFloat16(ptr, count: count)
                    }
                } else {
                    Self.copyLogitsFloat32(logits, into: &logitBuf)
                    penaltyState.applyRepetitionPenalty(&logitBuf, penalty: repetitionPenalty)
                    penaltyState.applyNoRepeatNgram(&logitBuf, n: noRepeatNgram)
                    nextToken = Self.argmax(logitBuf)
                }
            }
            if needsPenalties {
                penaltyState.record(currentToken, ngramSize: noRepeatNgram)
            }

            if step >= prompt.count - 1, nextToken == CohereAsrConfig.SpecialTokens.eosToken {
                sawEos = true
                break
            }
            if step >= prompt.count - 1 {
                outputTokens.append(nextToken)
            }

            if step + 1 < effectiveMax {
                for i in 0..<numLayers {
                    guard
                        let kVal = out.featureValue(for: kOutNames[i]),
                        let vVal = out.featureValue(for: vOutNames[i])
                    else {
                        throw CohereAsrError.decodingFailed(
                            "Missing updated cache for layer \(i)")
                    }
                    provider.set(kVal, for: kInNames[i])
                    provider.set(vVal, for: vInNames[i])
                }
            }

            currentToken = nextToken
        }

        return DecodeOutput(tokens: outputTokens, hitCap: !sawEos)
    }

    // MARK: Helpers

    /// Build the self-attention additive mask for one decoding step.
    ///
    /// Dynamic path (RangeDim decoder): shape `[1, 1, 1, step+1]`, all zeros.
    /// The model's attended K/V slice is exactly `step+1` long.
    ///
    /// Static path (fixed-shape decoder): shape `[1, 1, 1, length]` where
    /// `length` is the decoder's cache length. The decoder attends over the
    /// full cache; positions `[0..=step]` get `0` (attend) and
    /// `[step+1..length-1]` get `-1e4` (masked — the cache slots aren't
    /// written yet).
    static func buildSelfAttentionMask(
        step: Int, length: Int, useStatic: Bool, dtype: MLMultiArrayDataType
    ) throws -> MLMultiArray {
        if !useStatic {
            let mask = try MLMultiArray(
                shape: [1, 1, 1, NSNumber(value: step + 1)], dataType: dtype)
            zeroFill(mask)
            return mask
        }

        let mask = try MLMultiArray(
            shape: [1, 1, 1, NSNumber(value: length)], dataType: dtype)
        zeroFill(mask)
        let firstBlocked = step + 1
        guard firstBlocked < length else { return mask }
        fill(mask, range: firstBlocked..<length, with: maskedValue)
        return mask
    }

    /// Additive-mask value for positions the decoder must not attend to:
    /// large enough to zero the softmax weight, small enough for fp16.
    static let maskedValue: Float = -1.0e4

    /// Write `value` to `mask[0, 0, 0, i]` for every `i` in `range`, for a
    /// rank-4 `[1, 1, 1, n]` fp16 or fp32 mask (the mask builders, the
    /// static-mask pre-fill and the per-step unmask all go through here).
    static func fill(_ mask: MLMultiArray, range: Range<Int>, with value: Float) {
        guard !range.isEmpty else { return }
        let strideElem = isContiguous(mask) ? 1 : (mask.strides.last?.intValue ?? 0)
        guard strideElem > 0 else {
            for i in range {
                mask[[0, 0, 0, NSNumber(value: i)] as [NSNumber]] = NSNumber(value: value)
            }
            return
        }
        let requiredElements = (range.upperBound - 1) * strideElem + 1
        switch mask.dataType {
        case .float32:
            var wrote = false
            mask.withUnsafeMutableBytes { raw, _ in
                guard raw.count >= requiredElements * MemoryLayout<Float>.stride,
                      let ptr = raw.bindMemory(to: Float.self).baseAddress
                else { return }
                for i in range { ptr[i * strideElem] = value }
                wrote = true
            }
            if !wrote {
                for i in range {
                    mask[[0, 0, 0, NSNumber(value: i)] as [NSNumber]] = NSNumber(value: value)
                }
            }
        case .float16:
            let bits = float16Bits(value)
            var wrote = false
            mask.withUnsafeMutableBytes { raw, _ in
                guard raw.count >= requiredElements * MemoryLayout<UInt16>.stride,
                      let ptr = raw.bindMemory(to: UInt16.self).baseAddress
                else { return }
                for i in range { ptr[i * strideElem] = bits }
                wrote = true
            }
            if !wrote {
                for i in range {
                    mask[[0, 0, 0, NSNumber(value: i)] as [NSNumber]] = NSNumber(value: value)
                }
            }
        default:
            for i in range {
                mask[[0, 0, 0, NSNumber(value: i)] as [NSNumber]] = NSNumber(value: value)
            }
        }
    }

    static func buildCrossAttentionMask(
        encoderSeqLen: Int, encoderValid: Int, dtype: MLMultiArrayDataType
    ) throws -> MLMultiArray {
        let mask = try MLMultiArray(
            shape: [1, 1, 1, NSNumber(value: encoderSeqLen)], dataType: dtype)
        zeroFill(mask)
        let valid = max(0, min(encoderValid, encoderSeqLen))
        guard valid < encoderSeqLen else { return mask }
        fill(mask, range: valid..<encoderSeqLen, with: maskedValue)
        return mask
    }

    /// IEEE 754 binary16 bit pattern of `value`.
    static func float16Bits(_ value: Float) -> UInt16 {
        var v = value
        var dst: UInt16 = 0
        Float16Conversion.fromFloat32(src: &v, dst: &dst, count: 1)
        return dst
    }

    /// Returns true iff `array`'s memory layout is densely row-major contiguous
    /// so a flat `withUnsafeBytes` read of `array.count` elements is exact.
    static func isContiguous(_ array: MLMultiArray) -> Bool {
        let shape = array.shape
        let strides = array.strides
        guard shape.count == strides.count, !shape.isEmpty else { return false }
        var expected = 1
        for i in stride(from: shape.count - 1, through: 0, by: -1) {
            let dim = shape[i].intValue
            if dim > 1 && strides[i].intValue != expected {
                return false
            }
            expected *= max(dim, 1)
        }
        return true
    }

    private static func argmaxSlow(_ logits: MLMultiArray) -> Int {
        let count = logits.count
        guard count > 0 else { return 0 }
        var bestIdx = 0
        var bestVal: Float = .nan
        var haveBest = false
        for i in 0..<count {
            let v = logits[i].floatValue
            if v.isNaN { continue }
            if !haveBest || v > bestVal {
                bestVal = v
                bestIdx = i
                haveBest = true
            }
        }
        return bestIdx
    }

    static func copyLogitsFloat32(_ logits: MLMultiArray, into out: inout [Float]) {
        let count = logits.count
        if out.count != count { out = [Float](repeating: 0, count: count) }
        guard isContiguous(logits) else {
            for i in 0..<count { out[i] = logits[i].floatValue }
            return
        }
        switch logits.dataType {
        case .float32:
            logits.withUnsafeBytes { raw in
                guard raw.count >= count * MemoryLayout<Float>.stride,
                      let src = raw.bindMemory(to: Float.self).baseAddress
                else {
                    for i in 0..<count { out[i] = logits[i].floatValue }
                    return
                }
                out.withUnsafeMutableBufferPointer { buf in
                    _ = memcpy(buf.baseAddress, src, count * MemoryLayout<Float>.size)
                }
            }
        case .float16:
            logits.withUnsafeBytes { raw in
                guard raw.count >= count * MemoryLayout<UInt16>.stride,
                      let src = raw.bindMemory(to: UInt16.self).baseAddress
                else {
                    for i in 0..<count { out[i] = logits[i].floatValue }
                    return
                }
                out.withUnsafeMutableBufferPointer { buf in
                    guard let dst = buf.baseAddress else { return }
                    Float16Conversion.toFloat32(src: src, dst: dst, count: count)
                }
            }
        default:
            for i in 0..<count { out[i] = logits[i].floatValue }
        }
    }

    /// Incremental penalty state: the per-token helpers below rebuild a Set
    /// and rescan the full history on EVERY step (O(n²) over a window).
    /// This state updates in O(1) per appended token and answers queries
    /// for the current n-gram prefix directly.
    struct PenaltyState {
        private(set) var seen: Set<Int> = []
        /// (n-1)-gram prefix → tokens that followed it anywhere in history.
        private(set) var followers: [[Int]: Set<Int>] = [:]
        /// Last n-1 recorded tokens (the query prefix for the next step).
        private(set) var tail: [Int] = []

        mutating func record(_ token: Int, ngramSize n: Int) {
            seen.insert(token)
            guard n > 1 else { return }
            if tail.count == n - 1 {
                followers[tail, default: []].insert(token)
                tail.removeFirst()
            }
            tail.append(token)
        }

        func applyRepetitionPenalty(_ logits: inout [Float], penalty: Float) {
            guard penalty != 1.0 else { return }
            for t in seen where t >= 0 && t < logits.count {
                let v = logits[t]
                logits[t] = (v >= 0) ? v / penalty : v * penalty
            }
        }

        func applyNoRepeatNgram(_ logits: inout [Float], n: Int) {
            guard n > 0 else { return }
            if n == 1 {
                for t in seen where t >= 0 && t < logits.count { logits[t] = -1e9 }
                return
            }
            guard tail.count == n - 1, let forbidden = followers[tail] else { return }
            for t in forbidden where t >= 0 && t < logits.count { logits[t] = -1e9 }
        }
    }

    static func applyRepetitionPenalty(
        _ logits: inout [Float], history: [Int], penalty: Float
    ) {
        guard penalty != 1.0, !history.isEmpty else { return }
        var seen = Set<Int>()
        seen.reserveCapacity(history.count)
        for t in history where t >= 0 && t < logits.count { seen.insert(t) }
        for t in seen {
            let v = logits[t]
            logits[t] = (v >= 0) ? v / penalty : v * penalty
        }
    }

    static func applyNoRepeatNgram(_ logits: inout [Float], history: [Int], n: Int) {
        guard n > 0, history.count >= n - 1 else { return }
        if n == 1 {
            for t in history where t >= 0 && t < logits.count { logits[t] = -1e9 }
            return
        }
        let prefix = Array(history.suffix(n - 1))
        var forbidden = Set<Int>()
        let upper = history.count - (n - 1)
        if upper <= 0 { return }
        for i in 0..<upper {
            var match = true
            for j in 0..<(n - 1) where history[i + j] != prefix[j] {
                match = false
                break
            }
            if match {
                let idx = i + (n - 1)
                if idx < history.count { forbidden.insert(history[idx]) }
            }
        }
        for t in forbidden where t >= 0 && t < logits.count { logits[t] = -1e9 }
    }

    static func argmax(_ logits: [Float]) -> Int {
        logits.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return 0 }
            return argmax(base, count: buf.count)
        }
    }

    /// Index of the first maximum (`vDSP_maxvi`); 0 for an empty buffer.
    static func argmax(_ logits: UnsafePointer<Float>, count: Int) -> Int {
        guard count > 0 else { return 0 }
        var maxIdx: vDSP_Length = 0
        var maxVal: Float = 0
        vDSP_maxvi(logits, 1, &maxVal, &maxIdx, vDSP_Length(count))
        return Int(maxIdx)
    }

    /// Index of the first maximum over IEEE binary16 logits without expanding
    /// them to a Float32 buffer. Matches `argmax` semantics (first maximum,
    /// skipping NaNs even if index 0 is NaN and another index is `-inf`).
    static func argmaxFloat16(_ bits: UnsafePointer<UInt16>, count: Int) -> Int {
        guard count > 0 else { return 0 }
        let halves = UnsafeRawPointer(bits).bindMemory(to: Float16.self, capacity: count)
        // Four stride-4 lanes for instruction-level parallelism, merged in
        // index order so first-maximum + NaN-skip semantics are identical
        // to the scalar scan (all-NaN ⇒ 0).
        var laneVal0: Float16 = .nan, laneVal1: Float16 = .nan, laneVal2: Float16 = .nan, laneVal3: Float16 = .nan
        var laneIdx0 = -1, laneIdx1 = -1, laneIdx2 = -1, laneIdx3 = -1
        var i = 0
        while i + 4 <= count {
            let a = halves[i]
            if !a.isNaN, laneIdx0 < 0 || a > laneVal0 { laneVal0 = a; laneIdx0 = i }
            let b = halves[i + 1]
            if !b.isNaN, laneIdx1 < 0 || b > laneVal1 { laneVal1 = b; laneIdx1 = i + 1 }
            let c = halves[i + 2]
            if !c.isNaN, laneIdx2 < 0 || c > laneVal2 { laneVal2 = c; laneIdx2 = i + 2 }
            let d = halves[i + 3]
            if !d.isNaN, laneIdx3 < 0 || d > laneVal3 { laneVal3 = d; laneIdx3 = i + 3 }
            i += 4
        }
        var bestIdx = 0
        var bestVal: Float16 = .nan
        var haveBest = false
        // Merge lane winners + tail in index order (lanes are interleaved,
        // so compare candidates explicitly by index, strict > keeps first).
        func consider(_ idx: Int, _ val: Float16) {
            guard idx >= 0, !val.isNaN else { return }
            if !haveBest || val > bestVal || (val == bestVal && idx < bestIdx) {
                bestVal = val
                bestIdx = idx
                haveBest = true
            }
        }
        consider(laneIdx0, laneVal0)
        consider(laneIdx1, laneVal1)
        consider(laneIdx2, laneVal2)
        consider(laneIdx3, laneVal3)
        while i < count {
            consider(i, halves[i])
            i += 1
        }
        return bestIdx
    }

    static func zeroFill(_ array: MLMultiArray) {
        let count = array.count
        guard count > 0 else { return }
        if isContiguous(array) {
            let elemSize: Int?
            switch array.dataType {
            case .float32, .int32: elemSize = 4
            case .float16: elemSize = 2
            default: elemSize = nil
            }
            if let elemSize {
                let needed = count * elemSize
                var zeroed = false
                array.withUnsafeMutableBytes { raw, _ in
                    guard raw.count >= needed, let base = raw.baseAddress else { return }
                    memset(base, 0, needed)
                    zeroed = true
                }
                if zeroed { return }
            }
        }
        for i in 0..<count {
            array[i] = NSNumber(value: 0)
        }
    }

    // MARK: Detokenize with SentencePiece byte-fallback

    static func convertTokensToText(_ tokenIds: [Int], vocabulary: [Int: String]) -> String {
        guard !tokenIds.isEmpty else { return "" }
        var out = ""
        var byteBuf: [UInt8] = []

        @inline(__always) func flushBytes() {
            if !byteBuf.isEmpty {
                out.append(String(decoding: byteBuf, as: UTF8.self))
                byteBuf.removeAll(keepingCapacity: true)
            }
        }

        for tokenId in tokenIds {
            if tokenId <= 4 || tokenId == CohereAsrConfig.SpecialTokens.eosToken { continue }
            guard let piece = vocabulary[tokenId], !piece.isEmpty else { continue }
            if piece.hasPrefix("<|") { continue }
            if let b = parseByteFallback(piece) {
                byteBuf.append(b)
                continue
            }
            flushBytes()
            out.append(piece)
        }
        flushBytes()
        return out.replacingOccurrences(of: "\u{2581}", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    static func parseByteFallback(_ piece: String) -> UInt8? {
        guard piece.count == 6, piece.hasPrefix("<0x"), piece.hasSuffix(">") else { return nil }
        let start = piece.index(piece.startIndex, offsetBy: 3)
        let end = piece.index(piece.endIndex, offsetBy: -1)
        return UInt8(piece[start..<end], radix: 16)
    }
}
