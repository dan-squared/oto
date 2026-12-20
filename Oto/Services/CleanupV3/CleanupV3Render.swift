import Accelerate
import Foundation

/// Schema-3 structural decoder and delta-only renderer (`src/dictation/cleanup/v2/v3.rs` + `v3/render.rs`).
nonisolated enum CleanupV3Decoder {
    private static let closingWrappers: Set<Unicode.Scalar> = [
        "\"", "'", "\u{201d}", "\u{2019}", ")", "]", "}",
    ]
    private static let trailingClauseMarks: Set<Unicode.Scalar> = [
        ",", ".", "?", "!", ";", ":", "\u{2014}", "\u{2013}",
    ]
    private static let rawPunctMarks: Set<Unicode.Scalar> = [
        ",", ".", "?", "!", ";", ":",
    ]
    private static let terminalMarks: Set<Unicode.Scalar> = [
        ".", "?", "!",
    ]

    static func decode(
        atoms: CleanupV3Atoms,
        logits: [CleanupV3Logits],
        config: CleanupV3Config,
        asr: CleanupV3Asr,
        protectedTerms: CleanupV3ProtectedTerms
    ) throws -> (rendered: String, states: [Int], restored: Int) {
        guard atoms.items.count == logits.count else {
            throw CleanupV3Config.ConfigError.invalid("cleanup v3 atom count mismatch")
        }
        return try decode(
            atoms: atoms,
            flatLogits: ScoredWindowLogits(from: logits),
            config: config,
            asr: asr,
            protectedTerms: protectedTerms
        )
    }

    static func decode(
        atoms: CleanupV3Atoms,
        flatLogits: ScoredWindowLogits,
        config: CleanupV3Config,
        asr: CleanupV3Asr,
        protectedTerms: CleanupV3ProtectedTerms
    ) throws -> (rendered: String, states: [Int], restored: Int) {
        let count = atoms.items.count
        guard count == flatLogits.count else {
            throw CleanupV3Config.ConfigError.invalid("cleanup v3 atom count mismatch")
        }
        let settings = config.decode(for: asr)
        var states = config.compiledActionCRFs.crf(for: asr).gatedFlat(
            flatLogits.action,
            count: count,
            floor: settings.minSpanProb,
            maskOpeners: !settings.deleteOpeners
        )
        let spans = CleanupV3CRF.viterbiSpanFlat(flatLogits.span, count: count)
        var actions = states.map(CleanupV3Action.fromState)
        let paired = states.map { $0 >= 11 }
        let words = atoms.items.map(\.core)
        let restored = CleanupV3Safety.enforce(
            words: words,
            actions: &actions,
            paired: paired,
            terms: protectedTerms
        )
        for index in states.indices where !actions[index].isDelete {
            states[index] = 0
        }
        let rendered = render(
            atoms: atoms,
            flatLogits: flatLogits,
            actions: actions,
            spans: spans,
            pair: config.punctPair,
            decode: settings,
            asr: asr
        )
        return (rendered, states, restored)
    }

    @inline(__always)
    private static func winner(_ logits: UnsafePointer<Float>, count: Int, floor: Double) -> Int {
        var peak: Float = -.infinity
        var best = 0
        for i in 0..<count {
            let value = logits[i]
            if value > peak {
                peak = value
                best = i
            }
        }
        guard peak.isFinite else { return 0 }
        var total = 0.0
        for i in 0..<count {
            total += exp(Double(logits[i] - peak))
        }
        return (1.0 / total) >= floor ? best : 0
    }

    static func casing(_ raw: String, edit: Int) -> String {
        if edit == 0 { return raw }
        let scalars = Array(raw.unicodeScalars)
        guard let first = scalars.first else { return "" }
        switch edit {
        case 1:
            var out = String(first).uppercased()
            var tail = String.UnicodeScalarView()
            tail.append(contentsOf: scalars.dropFirst())
            out.append(String(tail))
            return out
        case 2:
            var out = String(first).lowercased()
            var tail = String.UnicodeScalarView()
            tail.append(contentsOf: scalars.dropFirst())
            out.append(String(tail))
            return out
        case 3:
            return raw.uppercased()
        default:
            return raw
        }
    }

    static func punctuation(core: String, sep: String, edit: Int, next: String?) -> (String, String) {
        if edit == 0 || (next == nil && (edit == 7 || edit == 8)) {
            return (core, sep)
        }
        let scalars = Array(core.unicodeScalars)
        var end = scalars.count
        while end > 0 && closingWrappers.contains(scalars[end - 1]) {
            end -= 1
        }
        var bareEnd = end
        while bareEnd > 0 && trailingClauseMarks.contains(scalars[bareEnd - 1]) {
            bareEnd -= 1
        }
        let bare = string(scalars[0..<bareEnd])
        let suffix = string(scalars[end..<scalars.count])
        let mark: String = switch edit {
        case 2: ","
        case 3: "."
        case 4: "?"
        case 5: "!"
        case 6: ":"
        default: ""
        }
        let out = "\(bare)\(mark)\(suffix)"

        var gapScalars = String.UnicodeScalarView()
        for ch in sep.unicodeScalars where ch != "\u{2014}" && ch != "\u{2013}" && ch != "-" {
            gapScalars.append(ch)
        }
        var gap = String(gapScalars)
        switch edit {
        case 7:
            gap = "\n"
        case 8:
            gap = "\n- "
        default:
            if gap.isEmpty,
               !sep.isEmpty,
               let right = next {
                let rightFirstCJK = right.unicodeScalars.first.map(CleanupV3Atoms.cjk) ?? false
                let bareLastCJK = bare.unicodeScalars.last.map(CleanupV3Atoms.cjk) ?? false
                if !rightFirstCJK && !bareLastCJK {
                    gap.append(" ")
                }
            }
        }
        return (out, gap)
    }

    static func render(
        atoms: CleanupV3Atoms,
        logits: [CleanupV3Logits],
        actions: [CleanupV3Action],
        spans: [Int],
        pair: CleanupV3PairReadout,
        decode: CleanupV3Decode,
        asr: CleanupV3Asr
    ) -> String {
        render(
            atoms: atoms,
            flatLogits: ScoredWindowLogits(from: logits),
            actions: actions,
            spans: spans,
            pair: pair,
            decode: decode,
            asr: asr
        )
    }

    static func render(
        atoms: CleanupV3Atoms,
        flatLogits: ScoredWindowLogits,
        actions: [CleanupV3Action],
        spans: [Int],
        pair: CleanupV3PairReadout,
        decode: CleanupV3Decode,
        asr: CleanupV3Asr
    ) -> String {
        let kept = actions.enumerated().compactMap { index, action in
            action.isDelete ? nil : index
        }
        var out = atoms.leading
        let spanKinds: [CleanupV3SpanKind] = [.number, .email, .url, .code, .unit]
        let flatW = pair.flatWeight
        let useFlatWeights = flatW.count == CleanupV3PairReadout.rows * CleanupV3PairReadout.cols
        var punctScores = [Float](repeating: -.infinity, count: CleanupV3PairReadout.rows)

        var m = 0
        while m < kept.count {
            let start = kept[m]
            var i = start
            var core = atoms.items[i].core
            var consumed = 1
            var itnReplaced = false

            if decode.useItn && spans[i] % 2 == 1 {
                var end = i + 1
                while end < actions.count && spans[end] == spans[i] + 1 {
                    end += 1
                }
                let kind = spanKinds[(spans[i] - 1) / 2]
                let spanWords = atoms.items[i..<end].map(\.core)
                if actions[i..<end].allSatisfy({ !$0.isDelete }),
                   let formatted = CleanupV3ITN.formatWithPunctuation(kind, tokens: spanWords) {
                    core = formatted
                    consumed = end - i
                    i = end - 1
                    itnReplaced = true
                }
            }

            let atom = atoms.items[i]
            let next = (m + consumed < kept.count) ? kept[m + consumed] : nil
            let right = next ?? actions.count
            let seam = right > i + 1

            let surfaceLocked = (itnReplaced && CleanupV3Safety.surfaceLocked(core))
                || atoms.items[start...i].contains { CleanupV3Safety.surfaceLocked($0.core) }

            let punctEdit: Int
            if surfaceLocked {
                punctEdit = 0
            } else {
                let rawPunct = endsWithScalar(in: rawPunctMarks, strippingClosingWrappersFrom: atom.core)
                    || atom.trailingSep.contains("\u{2014}")
                    || atom.trailingSep.contains("\u{2013}")
                    || atom.trailingSep.contains("--")
                // For punctuated ASR (Apple Speech / Cohere Nano), edits 1..<9
                // are all masked to -inf whenever `!seam && !rawPunct`, so
                // punctEdit is guaranteed 0 — skip the 9×131 MatVec completely.
                if asr.punctuated && !seam && !rawPunct {
                    punctEdit = 0
                } else {
                    let hasCommaOrDash = atom.core.hasSuffix(",")
                        || atom.trailingSep.contains("\u{2014}")
                        || atom.trailingSep.contains("\u{2013}")
                        || atom.trailingSep.contains("--")
                    let hadDeletedTerminal = ((i + 1) < right) && atoms.items[(i + 1)..<right].contains { deleted in
                        endsWithScalar(in: terminalMarks, strippingClosingWrappersFrom: deleted.core)
                    }
                    let rowLimit = asr.punctuated ? 5 : 9
                    let leftOffset = i * 64
                    let rightOffset = next.map { $0 * 64 }

                    if useFlatWeights {
                        flatW.withUnsafeBufferPointer { wBuf in
                            flatLogits.left.withUnsafeBufferPointer { lBuf in
                                flatLogits.right.withUnsafeBufferPointer { rBuf in
                                    let wBase = wBuf.baseAddress!
                                    let leftPtr = lBuf.baseAddress! + leftOffset
                                    let rightPtr = rightOffset.map { rBuf.baseAddress! + $0 }
                                    for row in 0..<rowLimit {
                                        if row >= 1 {
                                            let allowed: Bool
                                            if asr.punctuated {
                                                allowed = (seam || rawPunct) && (1...4).contains(row)
                                            } else {
                                                allowed = seam || (!rawPunct && (2...4).contains(row))
                                            }
                                            if !allowed || (next == nil && (row == 7 || row == 8)) {
                                                punctScores[row] = -.infinity
                                                continue
                                            }
                                        }
                                        let rowPtr = wBase + row * CleanupV3PairReadout.cols
                                        var leftDot: Float = 0
                                        vDSP_dotpr(rowPtr, 1, leftPtr, 1, &leftDot, 64)
                                        var sum = pair.bias[row] + leftDot
                                        if let rightPtr {
                                            var rightDot: Float = 0
                                            vDSP_dotpr(rowPtr + 64, 1, rightPtr, 1, &rightDot, 64)
                                            sum += rightDot
                                        }
                                        if seam { sum += rowPtr[128] }
                                        if hasCommaOrDash { sum += rowPtr[129] }
                                        if hadDeletedTerminal { sum += rowPtr[130] }
                                        punctScores[row] = sum
                                    }
                                    for row in rowLimit..<CleanupV3PairReadout.rows {
                                        punctScores[row] = -.infinity
                                    }
                                }
                            }
                        }
                    } else {
                        for row in 0..<rowLimit {
                            if row >= 1 {
                                let allowed: Bool
                                if asr.punctuated {
                                    allowed = (seam || rawPunct) && (1...4).contains(row)
                                } else {
                                    allowed = seam || (!rawPunct && (2...4).contains(row))
                                }
                                if !allowed || (next == nil && (row == 7 || row == 8)) {
                                    punctScores[row] = -.infinity
                                    continue
                                }
                            }
                            var sum = pair.bias[row]
                            let weights = pair.weight[row]
                            for k in 0..<64 {
                                sum += weights[k] * flatLogits.left[leftOffset + k]
                            }
                            if let rightOffset {
                                for k in 0..<64 {
                                    sum += weights[64 + k] * flatLogits.right[rightOffset + k]
                                }
                            }
                            if seam { sum += weights[128] }
                            if hasCommaOrDash { sum += weights[129] }
                            if hadDeletedTerminal { sum += weights[130] }
                            punctScores[row] = sum
                        }
                        for row in rowLimit..<CleanupV3PairReadout.rows {
                            punctScores[row] = -.infinity
                        }
                    }

                    let punctFloor = (asr.punctuated && !seam)
                        ? Double(decode.minNonseamPunctEditProb)
                        : decode.minPunctEditProb
                    punctEdit = punctScores.withUnsafeBufferPointer { buf in
                        winner(buf.baseAddress!, count: CleanupV3PairReadout.rows, floor: punctFloor)
                    }
                }
            }

            let caseLocked = surfaceLocked
                || (itnReplaced && CleanupV3Safety.hasNumericScalar(core))
                || atoms.items[start...i].contains { CleanupV3Safety.hasNumericScalar($0.core) }
            let caseEdit: Int
            if caseLocked {
                caseEdit = 0
            } else {
                caseEdit = flatLogits.casing.withUnsafeBufferPointer { buf in
                    winner(buf.baseAddress! + start * 4, count: 4, floor: decode.minCaseEditProb)
                }
            }

            let casedCore = casing(core, edit: caseEdit)
            let trailing = (next == nil && seam)
                ? (atoms.items.last?.trailingSep ?? atom.trailingSep)
                : atom.trailingSep
            let (finalCore, sep) = punctuation(
                core: casedCore,
                sep: trailing,
                edit: punctEdit,
                next: next.map { atoms.items[$0].core }
            )
            out.append(finalCore)
            out.append(sep)
            m += consumed
        }

        return decode.useItn ? CleanupV3Clock.formatText(out) : out
    }

    private static func endsWithScalar(
        in set: Set<Unicode.Scalar>,
        strippingClosingWrappersFrom text: String
    ) -> Bool {
        let view = text.unicodeScalars
        var idx = view.endIndex
        while idx > view.startIndex {
            let prev = view.index(before: idx)
            if !closingWrappers.contains(view[prev]) {
                return set.contains(view[prev])
            }
            idx = prev
        }
        return false
    }

    private static func string(_ slice: ArraySlice<Unicode.Scalar>) -> String {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: slice)
        return String(view)
    }
}