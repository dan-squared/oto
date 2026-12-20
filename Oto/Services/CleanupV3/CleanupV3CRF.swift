import Foundation
import Synchronization

/// Post-CRF structural action class (`src/dictation/cleanup/v2/decode.rs::Action`).
nonisolated enum CleanupV3Action: Equatable, Sendable {
    case keep
    case deleteFiller
    case deleteOpener
    case deleteRestart
    case deleteCorrection

    var isDelete: Bool {
        self != .keep
    }

    static func fromState(_ state: Int) -> CleanupV3Action {
        switch state {
        case 0: .keep
        case 1, 2: .deleteOpener
        case 3...6: .deleteFiller
        case 7...10: .deleteRestart
        default: .deleteCorrection
        }
    }
}

/// Schema-3 linear-chain CRF with exact span-level posterior gating (`src/dictation/cleanup/v2/crf.rs`).
nonisolated struct CleanupV3CRF: Equatable, Sendable, Decodable {
    static let actionNames = [
        "KEEP",
        "B_OPENER",
        "I_OPENER",
        "S_FILLER",
        "B_FILLER",
        "I_FILLER",
        "E_FILLER",
        "S_RESTART",
        "B_RESTART",
        "I_RESTART",
        "E_RESTART",
        "B_REPARANDUM",
        "I_REPARANDUM",
        "B_CUE",
        "I_CUE",
    ]

    var start: [Double]
    var end: [Double]
    var trans: [[Double]]

    static func zeros(size: Int) -> CleanupV3CRF {
        CleanupV3CRF(
            start: [Double](repeating: 0, count: size),
            end: [Double](repeating: 0, count: size),
            trans: [[Double]](repeating: [Double](repeating: 0, count: size), count: size)
        )
    }

    func validate(expectedSize n: Int) throws {
        guard start.count == n,
              end.count == n,
              trans.count == n,
              trans.allSatisfy({ $0.count == n && $0.allSatisfy(\.isFinite) }),
              start.allSatisfy(\.isFinite),
              end.allSatisfy(\.isFinite) else {
            throw CleanupV3Config.ConfigError.invalid("invalid cleanup CRF dimensions or non-finite weights")
        }
    }

    static let sharedSpanCRF: CleanupV3CRF = CleanupV3CRF.spanCRF()

    /// Precompiled CSR representation of a linear-chain CRF for cache-friendly,
    /// zero-hash, lock-free Viterbi and forward-backward decoding.
    struct CompiledCRF: Sendable {
        let n: Int
        let start: [Double]
        let end: [Double]
        /// Incoming CSR edges for target state `j`: range `predOffsets[j]..<predOffsets[j + 1]`.
        let predOffsets: [Int]
        let predStates: [Int]
        let predWeights: [Double]
        /// Outgoing CSR edges for source state `i`: range `succOffsets[i]..<succOffsets[i + 1]`.
        let succOffsets: [Int]
        let succStates: [Int]
        let succWeights: [Double]

        init(start: [Double], end: [Double], trans: [[Double]]) {
            let n = start.count
            self.n = n
            self.start = start
            self.end = end

            var pOff = [Int](repeating: 0, count: n + 1)
            var sOff = [Int](repeating: 0, count: n + 1)
            for i in 0..<n {
                let row = trans[i]
                for j in 0..<n where row[j] != -.infinity {
                    pOff[j + 1] += 1
                    sOff[i + 1] += 1
                }
            }
            for k in 0..<n {
                pOff[k + 1] += pOff[k]
                sOff[k + 1] += sOff[k]
            }

            let totalEdges = pOff[n]
            var pStates = [Int](repeating: 0, count: totalEdges)
            var pWeights = [Double](repeating: 0, count: totalEdges)
            var sStates = [Int](repeating: 0, count: totalEdges)
            var sWeights = [Double](repeating: 0, count: totalEdges)
            var pCursor = pOff
            var sCursor = sOff

            for i in 0..<n {
                let row = trans[i]
                for j in 0..<n {
                    let w = row[j]
                    if w != -.infinity {
                        let pi = pCursor[j]
                        pStates[pi] = i
                        pWeights[pi] = w
                        pCursor[j] = pi + 1

                        let si = sCursor[i]
                        sStates[si] = j
                        sWeights[si] = w
                        sCursor[i] = si + 1
                    }
                }
            }

            self.predOffsets = pOff
            self.predStates = pStates
            self.predWeights = pWeights
            self.succOffsets = sOff
            self.succStates = sStates
            self.succWeights = sWeights
        }

        func viterbi(_ emissions: [[Float]]) -> [Int] {
            guard !emissions.isEmpty else { return [] }
            let count = emissions.count
            let n = self.n
            var prev = [Double](repeating: -.infinity, count: n)
            var next = [Double](repeating: -.infinity, count: n)
            let row0 = emissions[0]
            for j in 0..<n {
                prev[j] = start[j] + Double(row0[j])
            }
            var back = [Int](repeating: 0, count: count * n)

            for t in 1..<count {
                let row = emissions[t]
                let backBase = t * n
                for j in 0..<n {
                    var bestIndex = 0
                    var bestValue = -Double.infinity
                    let eStart = predOffsets[j]
                    let eEnd = predOffsets[j + 1]
                    for e in eStart..<eEnd {
                        let i = predStates[e]
                        let candidate = prev[i] + predWeights[e]
                        if candidate > bestValue {
                            bestValue = candidate
                            bestIndex = i
                        }
                    }
                    back[backBase + j] = bestIndex
                    next[j] = bestValue + Double(row[j])
                }
                swap(&prev, &next)
            }

            var path = [Int](repeating: 0, count: count)
            let last = count - 1
            var bestLast = 0
            var bestLastValue = -Double.infinity
            for i in 0..<n {
                let candidate = prev[i] + end[i]
                if candidate > bestLastValue {
                    bestLastValue = candidate
                    bestLast = i
                }
            }
            path[last] = bestLast
            for t in stride(from: last, through: 1, by: -1) {
                path[t - 1] = back[t * n + path[t]]
            }
            return path
        }

        func viterbiFlat(_ emissions: [Float], count: Int, maskOpeners: Bool = false) -> [Int] {
            guard count > 0 else { return [] }
            let n = self.n
            var prev = [Double](repeating: -.infinity, count: n)
            var next = [Double](repeating: -.infinity, count: n)
            for j in 0..<n {
                let em = (maskOpeners && (j == 1 || j == 2)) ? -.infinity : Double(emissions[j])
                prev[j] = start[j] + em
            }
            var back = [Int](repeating: 0, count: count * n)

            for t in 1..<count {
                let rowBase = t * n
                let backBase = t * n
                for j in 0..<n {
                    var bestIndex = 0
                    var bestValue = -Double.infinity
                    let eStart = predOffsets[j]
                    let eEnd = predOffsets[j + 1]
                    for e in eStart..<eEnd {
                        let i = predStates[e]
                        let candidate = prev[i] + predWeights[e]
                        if candidate > bestValue {
                            bestValue = candidate
                            bestIndex = i
                        }
                    }
                    back[backBase + j] = bestIndex
                    let em = (maskOpeners && (j == 1 || j == 2)) ? -.infinity : Double(emissions[rowBase + j])
                    next[j] = bestValue + em
                }
                swap(&prev, &next)
            }

            var path = [Int](repeating: 0, count: count)
            let last = count - 1
            var bestLast = 0
            var bestLastValue = -Double.infinity
            for i in 0..<n {
                let candidate = prev[i] + end[i]
                if candidate > bestLastValue {
                    bestLastValue = candidate
                    bestLast = i
                }
            }
            path[last] = bestLast
            for t in stride(from: last, through: 1, by: -1) {
                path[t - 1] = back[t * n + path[t]]
            }
            return path
        }

        @inline(__always)
        private func forwardStepFlat(
            emissions: [Float],
            rowBase: Int,
            prev: [Double],
            prevOffset: Int,
            out: inout [Double],
            outOffset: Int,
            deleted: Bool,
            maskOpeners: Bool
        ) {
            let n = self.n
            for j in 0..<n {
                if (deleted && j == 0) || (maskOpeners && (j == 1 || j == 2)) {
                    out[outOffset + j] = -.infinity
                    continue
                }
                let eStart = predOffsets[j]
                let eEnd = predOffsets[j + 1]
                var m = -Double.infinity
                for e in eStart..<eEnd {
                    let v = prev[prevOffset + predStates[e]] + predWeights[e]
                    if v > m { m = v }
                }
                if m == -.infinity {
                    out[outOffset + j] = -.infinity
                } else {
                    var sum = 0.0
                    for e in eStart..<eEnd {
                        let v = prev[prevOffset + predStates[e]] + predWeights[e]
                        if v != -.infinity {
                            sum += exp(v - m)
                        }
                    }
                    out[outOffset + j] = Double(emissions[rowBase + j]) + m + log(sum)
                }
            }
        }

        func gatedFlat(_ emissions: [Float], count: Int, floor: Double, maskOpeners: Bool = false) -> [Int] {
            guard count > 0 else { return [] }
            let n = self.n
            var path = viterbiFlat(emissions, count: count, maskOpeners: maskOpeners)
            guard !path.isEmpty else { return path }

            // Zero deletions in the Viterbi path ⇒ the posterior-gating loop
            // below never fires (every span is keep) and returns `path`
            // unchanged. Skip the full forward-backward in that common case.
            guard path.contains(where: { $0 != 0 }) else { return path }

            var alpha = [Double](repeating: -.infinity, count: count * n)
            for j in 0..<n {
                let em = (maskOpeners && (j == 1 || j == 2)) ? -.infinity : Double(emissions[j])
                alpha[j] = start[j] + em
            }

            if count == 1 {
                // Single-token sequence: no forward/backward transitions exist.
                var zMax = -Double.infinity
                var mMax = -Double.infinity
                for j in 0..<n {
                    let v = alpha[j] + end[j]
                    if v > zMax { zMax = v }
                    if j >= 1 && v > mMax { mMax = v }
                }
                guard zMax.isFinite else { return [0] }
                var zSum = 0.0
                var mSum = 0.0
                for j in 0..<n {
                    let v = alpha[j] + end[j]
                    if v != -.infinity {
                        let ez = exp(v - zMax)
                        zSum += ez
                        if j >= 1 && mMax != -.infinity {
                            mSum += exp(v - mMax)
                        }
                    }
                }
                let z = zMax + log(zSum)
                guard z.isFinite else { return [0] }
                let mass = mMax == -.infinity ? -.infinity : (mMax + log(mSum))
                if exp(mass - z) < floor {
                    path[0] = 0
                }
                return path
            }

            for t in 1..<count {
                forwardStepFlat(
                    emissions: emissions,
                    rowBase: t * n,
                    prev: alpha,
                    prevOffset: (t - 1) * n,
                    out: &alpha,
                    outOffset: t * n,
                    deleted: false,
                    maskOpeners: maskOpeners
                )
            }

            var beta = [Double](repeating: -.infinity, count: count * n)
            let lastBase = (count - 1) * n
            for i in 0..<n {
                beta[lastBase + i] = end[i]
            }
            var nextTerm = [Double](repeating: -.infinity, count: n)
            for t in stride(from: count - 2, through: 0, by: -1) {
                let nextRowBase = (t + 1) * n
                let nextBetaBase = (t + 1) * n
                for j in 0..<n {
                    let em = (maskOpeners && (j == 1 || j == 2)) ? -.infinity : Double(emissions[nextRowBase + j])
                    nextTerm[j] = em + beta[nextBetaBase + j]
                }
                let currBase = t * n
                for i in 0..<n {
                    let eStart = succOffsets[i]
                    let eEnd = succOffsets[i + 1]
                    var m = -Double.infinity
                    for e in eStart..<eEnd {
                        let v = succWeights[e] + nextTerm[succStates[e]]
                        if v > m { m = v }
                    }
                    if m == -.infinity {
                        beta[currBase + i] = -.infinity
                    } else {
                        var sum = 0.0
                        for e in eStart..<eEnd {
                            let v = succWeights[e] + nextTerm[succStates[e]]
                            if v != -.infinity {
                                sum += exp(v - m)
                            }
                        }
                        beta[currBase + i] = m + log(sum)
                    }
                }
            }

            var zMax = -Double.infinity
            for i in 0..<n {
                let v = alpha[lastBase + i] + end[i]
                if v > zMax { zMax = v }
            }
            guard zMax.isFinite else {
                return [Int](repeating: 0, count: count)
            }
            var zSum = 0.0
            for i in 0..<n {
                let v = alpha[lastBase + i] + end[i]
                if v != -.infinity { zSum += exp(v - zMax) }
            }
            let z = zMax + log(zSum)
            guard z.isFinite else {
                return [Int](repeating: 0, count: count)
            }

            var restricted = [Double](repeating: -.infinity, count: n)
            var restrictedNext = [Double](repeating: -.infinity, count: n)
            var a = 0
            while a < count {
                if path[a] == 0 {
                    a += 1
                    continue
                }
                var b = a
                while b < count && path[b] != 0 {
                    b += 1
                }
                let aBase = a * n
                let bBase = (b - 1) * n
                var mMax = -Double.infinity
                var mSum = 0.0

                if b == a + 1 {
                    // Single-token deleted span: read directly from `alpha` without copying.
                    for j in 1..<n {
                        let v = alpha[aBase + j] + beta[bBase + j]
                        if v > mMax { mMax = v }
                    }
                    if mMax != -.infinity {
                        for j in 1..<n {
                            let v = alpha[aBase + j] + beta[bBase + j]
                            if v != -.infinity { mSum += exp(v - mMax) }
                        }
                    }
                } else {
                    for j in 0..<n { restricted[j] = alpha[aBase + j] }
                    restricted[0] = -.infinity
                    for t in (a + 1)..<b {
                        forwardStepFlat(
                            emissions: emissions,
                            rowBase: t * n,
                            prev: restricted,
                            prevOffset: 0,
                            out: &restrictedNext,
                            outOffset: 0,
                            deleted: true,
                            maskOpeners: maskOpeners
                        )
                        swap(&restricted, &restrictedNext)
                    }
                    for j in 1..<n {
                        let v = restricted[j] + beta[bBase + j]
                        if v > mMax { mMax = v }
                    }
                    if mMax != -.infinity {
                        for j in 1..<n {
                            let v = restricted[j] + beta[bBase + j]
                            if v != -.infinity { mSum += exp(v - mMax) }
                        }
                    }
                }

                let mass = mMax == -.infinity ? -.infinity : (mMax + log(mSum))
                if exp(mass - z) < floor {
                    for index in a..<b {
                        path[index] = 0
                    }
                }
                a = b
            }
            return path
        }
    }

    func compiled() -> CompiledCRF {
        CompiledCRF(start: start, end: end, trans: trans)
    }

    /// Process-wide edge cache keyed by the transition matrix (for standalone
    /// CRF calls outside `CleanupV3Config`'s precompiled CRFs).
    private static let edgesCache = Mutex<Dictionary<[[Double]], CompiledCRF>>([:])

    private func cachedCompiled() -> CompiledCRF {
        if let hit = Self.edgesCache.withLock({ $0[trans] }) { return hit }
        let built = CompiledCRF(start: start, end: end, trans: trans)
        Self.edgesCache.withLock { cache in
            if cache.count >= 8 { cache.removeAll(keepingCapacity: true) }
            cache[trans] = built
        }
        return built
    }

    /// Exact specialized Viterbi for `sharedSpanCRF`'s 0 / -inf structure:
    /// - Start: `0` for `O` (0) and `B_*` (1, 3, 5, 7, 9); `-inf` for `I_*` (2, 4, 6, 8, 10).
    /// - End: `0` for all 11 states.
    /// - Transitions: `0` from all states to `O`/`B_*`; `0` from `{j-1, j}` to `I_*`; `-inf` elsewhere.
    /// ~15 comparisons/token instead of 121 additions, with identical tie-breaking.
    static func viterbiSpanFlat(_ emissions: [Float], count: Int) -> [Int] {
        guard count > 0 else { return [] }
        let n = 11
        var prev = [Double](repeating: -.infinity, count: n)
        var next = [Double](repeating: -.infinity, count: n)
        prev[0] = Double(emissions[0])
        prev[1] = Double(emissions[1])
        prev[3] = Double(emissions[3])
        prev[5] = Double(emissions[5])
        prev[7] = Double(emissions[7])
        prev[9] = Double(emissions[9])

        var back = [Int](repeating: 0, count: count * n)
        for t in 1..<count {
            let rowBase = t * n
            let backBase = t * n

            var bestIdx = 0
            var bestVal = -Double.infinity
            for i in 0..<n {
                let v = prev[i]
                if v > bestVal {
                    bestVal = v
                    bestIdx = i
                }
            }

            // O (0) and B_* (1, 3, 5, 7, 9) share the exact same predecessor argmax.
            back[backBase + 0] = bestIdx; next[0] = bestVal + Double(emissions[rowBase + 0])
            back[backBase + 1] = bestIdx; next[1] = bestVal + Double(emissions[rowBase + 1])
            back[backBase + 3] = bestIdx; next[3] = bestVal + Double(emissions[rowBase + 3])
            back[backBase + 5] = bestIdx; next[5] = bestVal + Double(emissions[rowBase + 5])
            back[backBase + 7] = bestIdx; next[7] = bestVal + Double(emissions[rowBase + 7])
            back[backBase + 9] = bestIdx; next[9] = bestVal + Double(emissions[rowBase + 9])

            // I_* (2, 4, 6, 8, 10) allow only {j - 1, j} with weight 0.
            var j = 2
            while j < n {
                let pPrev = prev[j - 1]
                let pSelf = prev[j]
                if pSelf > pPrev {
                    back[backBase + j] = j
                    next[j] = pSelf + Double(emissions[rowBase + j])
                } else if pPrev > -.infinity {
                    back[backBase + j] = j - 1
                    next[j] = pPrev + Double(emissions[rowBase + j])
                } else {
                    back[backBase + j] = 0
                    next[j] = -.infinity
                }
                j += 2
            }
            swap(&prev, &next)
        }

        var path = [Int](repeating: 0, count: count)
        let last = count - 1
        var bestLast = 0
        var bestLastValue = -Double.infinity
        for i in 0..<n {
            let v = prev[i]
            if v > bestLastValue {
                bestLastValue = v
                bestLast = i
            }
        }
        path[last] = bestLast
        for t in stride(from: last, through: 1, by: -1) {
            path[t - 1] = back[t * n + path[t]]
        }
        return path
    }

    static func viterbiSpan(_ emissions: [[Float]]) -> [Int] {
        guard !emissions.isEmpty else { return [] }
        let count = emissions.count
        var flat = [Float]()
        flat.reserveCapacity(count * 11)
        for row in emissions {
            flat.append(contentsOf: row)
        }
        return viterbiSpanFlat(flat, count: count)
    }

    func viterbi(_ emissions: [[Float]]) -> [Int] {
        guard !emissions.isEmpty else { return [] }
        return cachedCompiled().viterbi(emissions)
    }

    func gated(_ emissions: [[Float]], floor: Double) -> [Int] {
        guard !emissions.isEmpty else { return [] }
        let count = emissions.count
        let n = start.count
        var flat = [Float]()
        flat.reserveCapacity(count * n)
        for row in emissions {
            flat.append(contentsOf: row)
        }
        return cachedCompiled().gatedFlat(flat, count: count, floor: floor, maskOpeners: false)
    }

    private static func begins(_ j: Int) -> Bool {
        j == 0 || j == 1 || j == 3 || j == 4 || j == 7 || j == 8 || j == 11
    }

    static func actionAllowed(_ i: Int, _ j: Int) -> Bool {
        switch i {
        case 4, 5:
            j == 5 || j == 6
        case 8, 9:
            j == 9 || j == 10
        case 11, 12:
            j == 12 || j == 13
        case 1, 2:
            j == 2 || begins(j)
        case 13, 14:
            j == 14 || begins(j)
        default:
            begins(j)
        }
    }

    static func actionCRF(_ weights: CleanupV3CRF, keepBias: Double) -> CleanupV3CRF {
        var crf = weights
        for j in 0..<15 {
            crf.start[j] = begins(j) ? (crf.start[j] - (j != 0 ? keepBias : 0)) : -.infinity
            if j == 4 || j == 5 || j == 8 || j == 9 || j == 11 || j == 12 {
                crf.end[j] = -.infinity
            }
            for i in 0..<15 {
                crf.trans[i][j] = actionAllowed(i, j)
                    ? (crf.trans[i][j] - (i == 0 && j != 0 ? keepBias : 0))
                    : -.infinity
            }
        }
        return crf
    }

    static func spanCRF() -> CleanupV3CRF {
        var crf = CleanupV3CRF.zeros(size: 11)
        for j in stride(from: 2, to: 11, by: 2) {
            crf.start[j] = -.infinity
            for i in 0..<11 where i != j && i != j - 1 {
                crf.trans[i][j] = -.infinity
            }
        }
        return crf
    }
}