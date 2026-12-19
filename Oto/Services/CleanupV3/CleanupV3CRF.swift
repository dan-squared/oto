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

    /// Process-wide edge cache keyed by the transition matrix (≤2 live
    /// CRFs in practice: the shared span CRF + derived action CRFs).
    /// Rebuilding per decode allocated ~30 small arrays every call.
    private static let edgesCache = Mutex<Dictionary<[[Double]], SparseEdges>>([:])

    private func cachedEdges() -> SparseEdges {
        if let hit = Self.edgesCache.withLock({ $0[trans] }) { return hit }
        let built = SparseEdges(trans: trans, n: start.count)
        Self.edgesCache.withLock { cache in
            if cache.count >= 8 { cache.removeAll(keepingCapacity: true) }
            cache[trans] = built
        }
        return built
    }

    /// Precomputed sparse finite-edge table (flat contiguous arrays,
    /// zero inner-loop heap allocations), cached per transition matrix.
    private struct SparseEdges: Sendable {
        let n: Int
        let flatTrans: [Double]
        /// For each target state `j`, the list of predecessor states `i` with finite `trans[i][j]`.
        let preds: [[Int]]
        /// For each source state `i`, the list of successor states `j` with finite `trans[i][j]`.
        let succs: [[Int]]

        init(trans: [[Double]], n: Int) {
            self.n = n
            var flat = [Double](repeating: -.infinity, count: n * n)
            var preds = [[Int]](repeating: [], count: n)
            var succs = [[Int]](repeating: [], count: n)
            for i in 0..<n {
                let row = trans[i]
                let rowBase = i * n
                for j in 0..<n {
                    let w = row[j]
                    flat[rowBase + j] = w
                    if w != -.infinity {
                        preds[j].append(i)
                        succs[i].append(j)
                    }
                }
            }
            self.flatTrans = flat
            self.preds = preds
            self.succs = succs
        }
    }

    func viterbi(_ emissions: [[Float]]) -> [Int] {
        guard !emissions.isEmpty else { return [] }
        return viterbi(emissions, edges: cachedEdges())
    }

    private func viterbi(_ emissions: [[Float]], edges: SparseEdges) -> [Int] {
        let count = emissions.count
        let n = edges.n
        var prev = [Double](repeating: -.infinity, count: n)
        var next = [Double](repeating: -.infinity, count: n)
        let row0 = emissions[0]
        for j in 0..<n {
            prev[j] = start[j] + Double(row0[j])
        }
        var back = [Int](repeating: 0, count: count * n)

        let flatTrans = edges.flatTrans
        let preds = edges.preds
        for t in 1..<count {
            let row = emissions[t]
            let backBase = t * n
            for j in 0..<n {
                var bestIndex = 0
                var bestValue = -Double.infinity
                for i in preds[j] {
                    let candidate = prev[i] + flatTrans[i * n + j]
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

    @inline(__always)
    private func forwardStep(
        _ row: [Float],
        prev: [Double],
        prevOffset: Int,
        out: inout [Double],
        outOffset: Int,
        edges: SparseEdges,
        deleted: Bool
    ) {
        let n = edges.n
        let flatTrans = edges.flatTrans
        let preds = edges.preds
        for j in 0..<n {
            if deleted && j == 0 {
                out[outOffset + j] = -.infinity
                continue
            }
            let predList = preds[j]
            var m = -Double.infinity
            for i in predList {
                let v = prev[prevOffset + i] + flatTrans[i * n + j]
                if v > m { m = v }
            }
            if m == -.infinity {
                out[outOffset + j] = -.infinity
            } else {
                var sum = 0.0
                for i in predList {
                    let v = prev[prevOffset + i] + flatTrans[i * n + j]
                    if v != -.infinity {
                        sum += exp(v - m)
                    }
                }
                out[outOffset + j] = Double(row[j]) + m + log(sum)
            }
        }
    }

    func gated(_ emissions: [[Float]], floor: Double) -> [Int] {
        guard !emissions.isEmpty else { return [] }
        let count = emissions.count
        let n = start.count
        let edges = cachedEdges()
        var path = viterbi(emissions, edges: edges)
        guard !path.isEmpty else { return path }

        // Zero deletions in the Viterbi path ⇒ the posterior-gating loop
        // below never fires (every span is keep) and returns `path`
        // unchanged. Skip the full forward-backward in that common case
        // (clean text) — exactly equivalent, 5–8x cheaper on clean input.
        guard path.contains(where: { $0 != 0 }) else { return path }

        var alpha = [Double](repeating: -.infinity, count: count * n)
        let row0 = emissions[0]
        for j in 0..<n {
            alpha[j] = start[j] + Double(row0[j])
        }
        for t in 1..<count {
            forwardStep(
                emissions[t],
                prev: alpha,
                prevOffset: (t - 1) * n,
                out: &alpha,
                outOffset: t * n,
                edges: edges,
                deleted: false
            )
        }

        var beta = [Double](repeating: -.infinity, count: count * n)
        let lastBase = (count - 1) * n
        for i in 0..<n {
            beta[lastBase + i] = end[i]
        }
        let flatTrans = edges.flatTrans
        let succs = edges.succs
        if count >= 2 {
            var nextTerm = [Double](repeating: -.infinity, count: n)
            for t in stride(from: count - 2, through: 0, by: -1) {
                let nextRow = emissions[t + 1]
                let nextBetaBase = (t + 1) * n
                for j in 0..<n {
                    nextTerm[j] = Double(nextRow[j]) + beta[nextBetaBase + j]
                }
                let currBase = t * n
                for i in 0..<n {
                    let succList = succs[i]
                    let rowBase = i * n
                    var m = -Double.infinity
                    for j in succList {
                        let v = flatTrans[rowBase + j] + nextTerm[j]
                        if v > m { m = v }
                    }
                    if m == -.infinity {
                        beta[currBase + i] = -.infinity
                    } else {
                        var sum = 0.0
                        for j in succList {
                            let v = flatTrans[rowBase + j] + nextTerm[j]
                            if v != -.infinity {
                                sum += exp(v - m)
                            }
                        }
                        beta[currBase + i] = m + log(sum)
                    }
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
            for j in 0..<n { restricted[j] = alpha[aBase + j] }
            restricted[0] = -.infinity
            if a + 1 < b {
                for t in (a + 1)..<b {
                    forwardStep(
                        emissions[t],
                        prev: restricted,
                        prevOffset: 0,
                        out: &restrictedNext,
                        outOffset: 0,
                        edges: edges,
                        deleted: true
                    )
                    swap(&restricted, &restrictedNext)
                }
            }
            let bBase = (b - 1) * n
            var mMax = -Double.infinity
            for j in 1..<n {
                let v = restricted[j] + beta[bBase + j]
                if v > mMax { mMax = v }
            }
            let mass: Double
            if mMax == -.infinity {
                mass = -.infinity
            } else {
                var mSum = 0.0
                for j in 1..<n {
                    let v = restricted[j] + beta[bBase + j]
                    if v != -.infinity { mSum += exp(v - mMax) }
                }
                mass = mMax + log(mSum)
            }
            if exp(mass - z) < floor {
                for index in a..<b {
                    path[index] = 0
                }
            }
            a = b
        }
        return path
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