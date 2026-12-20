//
//  CleanupV3Config.swift
//  Oto
//
//  Ported from anomalyco/hex CleanupV3 (MIT License, Copyright 2026 Christopher Langton).
//

import Foundation

/// ASR family policy for schema-3 decoding (`src/dictation/cleanup/v2/v3/config.rs`).
nonisolated enum CleanupV3Asr: String, CaseIterable, Equatable, Sendable {
    case qwen3
    case parakeet
    case apple

    init(engine: SpeechEngine) {
        switch engine {
        case .appleSpeech:
            self = .apple
        case .cohereNano:
            self = .qwen3
        }
    }

    var name: String { rawValue }

    var punctuated: Bool {
        self != .parakeet
    }
}

/// App-aware style policy for `CleanupV3Engine`: messaging/chat apps receive
/// `<style:casual>` (natural conversational punctuation without over-formalizing
/// short chat messages), while documents, mail, notes, browsers, and editors
/// receive `<style:prose>`.
nonisolated enum CleanupStylePolicy: Sendable {
    private static let casualBundleIdentifiers: Set<String> = [
        "com.apple.mobilesms",                  // Messages
        "com.tinyspeck.slackmacgap",            // Slack
        "com.hnc.discord",                      // Discord
        "net.whatsapp.whatsapp",                // WhatsApp
        "ru.keepcoder.telegram",                // Telegram (App Store)
        "org.telegram.desktop",                 // Telegram Desktop
        "org.whispersystems.signal-desktop",    // Signal
        "com.microsoft.teams2",                 // Microsoft Teams (v2)
        "com.microsoft.teams",                  // Microsoft Teams (classic)
        "com.facebook.archon",                  // Messenger
        "com.facebook.archon.developerid",      // Messenger (direct)
        "com.beeper.beeper",                    // Beeper
        "im.riot.app",                          // Element
        "com.texts.texts",                      // Texts
        "com.skype.skype",                      // Skype
        "com.tencent.xinwechat",                // WeChat
        "jp.naver.line.mac",                    // LINE
    ]

    static func isCasual(bundleIdentifier: String?) -> Bool {
        guard let raw = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty
        else { return false }
        return casualBundleIdentifiers.contains(raw.lowercased())
    }
}

/// Per-ASR decode thresholds (`v3::config::Decode`).
nonisolated struct CleanupV3Decode: Equatable, Sendable, Decodable {
    var keepBias: Double
    var minSpanProb: Double
    var minPunctEditProb: Double
    var minNonseamPunctEditProb: Float
    var minCaseEditProb: Double
    var deleteOpeners: Bool
    var useItn: Bool

    static let defaultMinNonseamPunctEditProb: Float = 0.85

    static let `default` = CleanupV3Decode(
        keepBias: 0.2,
        minSpanProb: 0.5,
        minPunctEditProb: 0.95,
        minNonseamPunctEditProb: defaultMinNonseamPunctEditProb,
        minCaseEditProb: 0.95,
        deleteOpeners: false,
        useItn: true
    )

    init(
        keepBias: Double = 0.2,
        minSpanProb: Double = 0.5,
        minPunctEditProb: Double = 0.95,
        minNonseamPunctEditProb: Float = defaultMinNonseamPunctEditProb,
        minCaseEditProb: Double = 0.95,
        deleteOpeners: Bool = false,
        useItn: Bool = true
    ) {
        self.keepBias = keepBias
        self.minSpanProb = minSpanProb
        self.minPunctEditProb = minPunctEditProb
        self.minNonseamPunctEditProb = minNonseamPunctEditProb
        self.minCaseEditProb = minCaseEditProb
        self.deleteOpeners = deleteOpeners
        self.useItn = useItn
    }

    private enum CodingKeys: String, CodingKey {
        case keep_bias
        case min_span_prob
        case min_punct_edit_prob
        case min_nonseam_punct_edit_prob
        case min_case_edit_prob
        case delete_openers
        case use_itn
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self.default
        self.keepBias = try c.decodeIfPresent(Double.self, forKey: .keep_bias) ?? d.keepBias
        self.minSpanProb = try c.decodeIfPresent(Double.self, forKey: .min_span_prob) ?? d.minSpanProb
        self.minPunctEditProb = try c.decodeIfPresent(Double.self, forKey: .min_punct_edit_prob) ?? d.minPunctEditProb
        self.minNonseamPunctEditProb = try c.decodeIfPresent(Float.self, forKey: .min_nonseam_punct_edit_prob) ?? d.minNonseamPunctEditProb
        self.minCaseEditProb = try c.decodeIfPresent(Double.self, forKey: .min_case_edit_prob) ?? d.minCaseEditProb
        self.deleteOpeners = try c.decodeIfPresent(Bool.self, forKey: .delete_openers) ?? d.deleteOpeners
        self.useItn = try c.decodeIfPresent(Bool.self, forKey: .use_itn) ?? d.useItn
    }

    var isValid: Bool {
        guard keepBias.isFinite else { return false }
        let probs = [
            minSpanProb,
            minPunctEditProb,
            minCaseEditProb,
            Double(minNonseamPunctEditProb),
        ]
        return probs.allSatisfy { $0.isFinite && (0.0...1.0).contains($0) }
    }
}

/// Surviving-pair punctuation readout weights `[9, 131]` + `bias[9]`.
nonisolated struct CleanupV3PairReadout: Equatable, Sendable, Decodable {
    static let rows = 9
    static let cols = 131

    var weight: [[Float]] {
        didSet {
            flatWeight = Self.flatten(weight)
        }
    }
    var bias: [Float]
    private(set) var flatWeight: [Float]

    private enum CodingKeys: String, CodingKey {
        case weight
        case bias
    }

    init(weight: [[Float]], bias: [Float]) {
        self.weight = weight
        self.bias = bias
        self.flatWeight = Self.flatten(weight)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let weight = try c.decode([[Float]].self, forKey: .weight)
        let bias = try c.decode([Float].self, forKey: .bias)
        self.weight = weight
        self.bias = bias
        self.flatWeight = Self.flatten(weight)
    }

    static func == (lhs: CleanupV3PairReadout, rhs: CleanupV3PairReadout) -> Bool {
        lhs.weight == rhs.weight && lhs.bias == rhs.bias
    }

    var isValid: Bool {
        weight.count == Self.rows
            && bias.count == Self.rows
            && weight.allSatisfy { row in row.count == Self.cols && row.allSatisfy(\.isFinite) }
            && bias.allSatisfy(\.isFinite)
    }

    private static func flatten(_ weight: [[Float]]) -> [Float] {
        guard weight.count == Self.rows, weight.allSatisfy({ $0.count == Self.cols }) else {
            return []
        }
        var flat = [Float]()
        flat.reserveCapacity(Self.rows * Self.cols)
        for row in weight {
            flat.append(contentsOf: row)
        }
        return flat
    }
}

/// Schema-3 `runtime.json` validation (`src/dictation/cleanup/v2/v3/config.rs`).
nonisolated struct CleanupV3Config: Equatable, Sendable {
    static let outputs = [
        "action_logits",
        "left_punct_proj",
        "right_punct_proj",
        "case_logits",
        "span_logits",
    ]
    static let widths = [15, 64, 64, 4, 11]
    static let punctNames = [
        "KEEP_RAW",
        "STRIP_PUNCT",
        "SET_COMMA",
        "SET_PERIOD",
        "SET_QUESTION",
        "SET_EXCLAMATION",
        "SET_COLON",
        "SET_NEWLINE",
        "SET_BULLET",
    ]
    static let caseNames = ["KEEP_RAW", "CAP_FIRST", "LOWER_FIRST", "ALL_CAPS"]
    static let spanNames = [
        "O", "B_NUMBER", "I_NUMBER", "B_EMAIL", "I_EMAIL",
        "B_URL", "I_URL", "B_CODE", "I_CODE", "B_UNIT", "I_UNIT",
    ]
    static let requiredPrefixTokens = [
        "<asr:qwen3>",
        "<asr:parakeet>",
        "<asr:apple>",
        "<style:prose>",
        "<style:casual>",
    ]

    enum ConfigError: Error, Equatable, LocalizedError {
        case invalid(String)

        var errorDescription: String? {
            switch self {
            case .invalid(let message): message
            }
        }
    }

    private struct RawConfig: Decodable {
        let schema_version: UInt32
        let max_seq_len: Int
        let expected_folded_matmuls: Int
        let action_crf: CleanupV3CRF
        let punct_pair: CleanupV3PairReadout
        let prefix_tokens: Bool?
        let decode: CleanupV3Decode?
        let decode_by_asr: [String: CleanupV3Decode]?
        let schema: RawSchema
    }

    private struct RawSchema: Decodable {
        let heads: [String: [String]]
    }

    struct CompiledActionCRFs: Sendable {
        let qwen3: CleanupV3CRF.CompiledCRF
        let parakeet: CleanupV3CRF.CompiledCRF
        let apple: CleanupV3CRF.CompiledCRF

        func crf(for asr: CleanupV3Asr) -> CleanupV3CRF.CompiledCRF {
            switch asr {
            case .qwen3: qwen3
            case .parakeet: parakeet
            case .apple: apple
            }
        }
    }

    var schemaVersion: UInt32
    var maxSeqLen: Int
    var expectedFoldedMatmuls: Int
    var actionCRF: CleanupV3CRF {
        didSet { compiledActionCRFs = Self.compileCRFs(base: actionCRF, decode: decode, byAsr: decodeByAsr) }
    }
    var punctPair: CleanupV3PairReadout
    var prefixTokens: Bool
    var decode: CleanupV3Decode {
        didSet { compiledActionCRFs = Self.compileCRFs(base: actionCRF, decode: decode, byAsr: decodeByAsr) }
    }
    var decodeByAsr: [String: CleanupV3Decode] {
        didSet { compiledActionCRFs = Self.compileCRFs(base: actionCRF, decode: decode, byAsr: decodeByAsr) }
    }
    private(set) var compiledActionCRFs: CompiledActionCRFs

    init(
        schemaVersion: UInt32,
        maxSeqLen: Int,
        expectedFoldedMatmuls: Int,
        actionCRF: CleanupV3CRF,
        punctPair: CleanupV3PairReadout,
        prefixTokens: Bool,
        decode: CleanupV3Decode,
        decodeByAsr: [String: CleanupV3Decode]
    ) {
        self.schemaVersion = schemaVersion
        self.maxSeqLen = maxSeqLen
        self.expectedFoldedMatmuls = expectedFoldedMatmuls
        self.actionCRF = actionCRF
        self.punctPair = punctPair
        self.prefixTokens = prefixTokens
        self.decode = decode
        self.decodeByAsr = decodeByAsr
        self.compiledActionCRFs = Self.compileCRFs(base: actionCRF, decode: decode, byAsr: decodeByAsr)
    }

    static func == (lhs: CleanupV3Config, rhs: CleanupV3Config) -> Bool {
        lhs.schemaVersion == rhs.schemaVersion
            && lhs.maxSeqLen == rhs.maxSeqLen
            && lhs.expectedFoldedMatmuls == rhs.expectedFoldedMatmuls
            && lhs.actionCRF == rhs.actionCRF
            && lhs.punctPair == rhs.punctPair
            && lhs.prefixTokens == rhs.prefixTokens
            && lhs.decode == rhs.decode
            && lhs.decodeByAsr == rhs.decodeByAsr
    }

    private static func compileCRFs(
        base: CleanupV3CRF,
        decode: CleanupV3Decode,
        byAsr: [String: CleanupV3Decode]
    ) -> CompiledActionCRFs {
        let canCompile = base.start.count == 15
            && base.end.count == 15
            && base.trans.count == 15
            && base.trans.allSatisfy { $0.count == 15 }
        guard canCompile else {
            let empty = CleanupV3CRF.zeros(size: 15).compiled()
            return CompiledActionCRFs(qwen3: empty, parakeet: empty, apple: empty)
        }
        return CompiledActionCRFs(
            qwen3: CleanupV3CRF.actionCRF(base, keepBias: (byAsr[CleanupV3Asr.qwen3.name] ?? decode).keepBias).compiled(),
            parakeet: CleanupV3CRF.actionCRF(base, keepBias: (byAsr[CleanupV3Asr.parakeet.name] ?? decode).keepBias).compiled(),
            apple: CleanupV3CRF.actionCRF(base, keepBias: (byAsr[CleanupV3Asr.apple.name] ?? decode).keepBias).compiled()
        )
    }

    static func parse(_ json: String) throws -> CleanupV3Config {
        try parse(Data(json.utf8))
    }

    static func parse(_ data: Data) throws -> CleanupV3Config {
        let raw: RawConfig
        do {
            raw = try JSONDecoder().decode(RawConfig.self, from: data)
        } catch {
            throw ConfigError.invalid("cleanup v3 runtime: \(error.localizedDescription)")
        }
        guard raw.schema_version == 3, (5...512).contains(raw.max_seq_len) else {
            throw ConfigError.invalid("cleanup v3 requires schema_version 3 and max_seq_len 5..512")
        }
        try raw.action_crf.validate(expectedSize: 15)
        guard raw.punct_pair.isValid else {
            throw ConfigError.invalid("cleanup v3 punct_pair must have finite weight[9,131] and bias[9]")
        }
        let baseDecode = raw.decode ?? .default
        let byAsr = raw.decode_by_asr ?? [:]
        guard baseDecode.isValid, byAsr.values.allSatisfy(\.isValid) else {
            throw ConfigError.invalid("cleanup v3 thresholds must be finite probabilities")
        }
        let expectedHeads: [(String, [String])] = [
            ("action", CleanupV3CRF.actionNames),
            ("punct_edit", punctNames),
            ("case_edit", caseNames),
            ("span", spanNames),
        ]
        for (name, labels) in expectedHeads {
            guard raw.schema.heads[name] == labels else {
                throw ConfigError.invalid("cleanup v3 \(name) labels do not match decoder")
            }
        }
        return CleanupV3Config(
            schemaVersion: raw.schema_version,
            maxSeqLen: raw.max_seq_len,
            expectedFoldedMatmuls: raw.expected_folded_matmuls,
            actionCRF: raw.action_crf,
            punctPair: raw.punct_pair,
            prefixTokens: raw.prefix_tokens ?? false,
            decode: baseDecode,
            decodeByAsr: byAsr
        )
    }

    func decode(for asr: CleanupV3Asr) -> CleanupV3Decode {
        decodeByAsr[asr.name] ?? decode
    }
}

/// One atom's five schema-3 heads (`src/dictation/cleanup/v2/v3.rs::Logits`).
nonisolated struct CleanupV3Logits: Equatable, Sendable {
    var action: [Float]
    var left: [Float]
    var right: [Float]
    var casing: [Float]
    var span: [Float]

    init(
        action: [Float] = [Float](repeating: 0, count: 15),
        left: [Float] = [Float](repeating: 0, count: 64),
        right: [Float] = [Float](repeating: 0, count: 64),
        casing: [Float] = [Float](repeating: 0, count: 4),
        span: [Float] = [Float](repeating: 0, count: 11)
    ) {
        self.action = action
        self.left = left
        self.right = right
        self.casing = casing
        self.span = span
    }

    static func fromHeads(_ heads: [[Float]], count: Int) throws -> [CleanupV3Logits] {
        try fromHeads(heads, count: count, at: Array(0..<count))
    }

    /// Decode only the requested token positions (e.g. word-first tokens) while
    /// still validating the full head buffers exactly as `fromHeads` does.
    static func fromHeads(
        _ heads: [[Float]], count: Int, at positions: [Int]
    ) throws -> [CleanupV3Logits] {
        guard heads.count == 5 else {
            throw CleanupV3Config.ConfigError.invalid("cleanup v3 head dimensions or values are invalid")
        }
        for (head, width) in zip(heads, CleanupV3Config.widths) {
            if head.count != count * width || head.contains(where: { !$0.isFinite }) {
                throw CleanupV3Config.ConfigError.invalid("cleanup v3 head dimensions or values are invalid")
            }
        }
        guard positions.allSatisfy({ $0 >= 0 && $0 < count }) else {
            throw CleanupV3Config.ConfigError.invalid("cleanup v3 head token position out of bounds")
        }
        func row(_ head: [Float], _ i: Int, _ width: Int) -> [Float] {
            Array(head[(i * width)..<((i + 1) * width)])
        }
        return positions.map { i in
            CleanupV3Logits(
                action: row(heads[0], i, 15),
                left: row(heads[1], i, 64),
                right: row(heads[2], i, 64),
                casing: row(heads[3], i, 4),
                span: row(heads[4], i, 11)
            )
        }
    }
}

/// Contiguous flat representation of all five schema-3 heads for a full line of words.
/// Eliminates allocating `5 * wordCount` tiny `[Float]` arrays on the Core ML hot path.
nonisolated struct ScoredWindowLogits: Sendable {
    let count: Int
    var action: [Float]  // count * 15
    var left: [Float]    // count * 64
    var right: [Float]   // count * 64
    var casing: [Float]  // count * 4
    var span: [Float]    // count * 11

    init(count: Int) {
        self.count = count
        self.action = [Float](repeating: 0, count: count * 15)
        self.left = [Float](repeating: 0, count: count * 64)
        self.right = [Float](repeating: 0, count: count * 64)
        self.casing = [Float](repeating: 0, count: count * 4)
        self.span = [Float](repeating: 0, count: count * 11)
    }

    init(from logits: [CleanupV3Logits]) {
        let count = logits.count
        self.count = count
        var action = [Float]()
        var left = [Float]()
        var right = [Float]()
        var casing = [Float]()
        var span = [Float]()
        action.reserveCapacity(count * 15)
        left.reserveCapacity(count * 64)
        right.reserveCapacity(count * 64)
        casing.reserveCapacity(count * 4)
        span.reserveCapacity(count * 11)
        for item in logits {
            action.append(contentsOf: item.action)
            left.append(contentsOf: item.left)
            right.append(contentsOf: item.right)
            casing.append(contentsOf: item.casing)
            span.append(contentsOf: item.span)
        }
        self.action = action
        self.left = left
        self.right = right
        self.casing = casing
        self.span = span
    }

    mutating func writeWord(at wordIndex: Int, from heads: [[Float]], tokenIndex: Int) {
        Self.copyRow(src: heads[0], srcIndex: tokenIndex, dst: &action, dstIndex: wordIndex, width: 15)
        Self.copyRow(src: heads[1], srcIndex: tokenIndex, dst: &left, dstIndex: wordIndex, width: 64)
        Self.copyRow(src: heads[2], srcIndex: tokenIndex, dst: &right, dstIndex: wordIndex, width: 64)
        Self.copyRow(src: heads[3], srcIndex: tokenIndex, dst: &casing, dstIndex: wordIndex, width: 4)
        Self.copyRow(src: heads[4], srcIndex: tokenIndex, dst: &span, dstIndex: wordIndex, width: 11)
    }

    @inline(__always)
    private static func copyRow(src: [Float], srcIndex: Int, dst: inout [Float], dstIndex: Int, width: Int) {
        let srcOffset = srcIndex * width
        let dstOffset = dstIndex * width
        src.withUnsafeBufferPointer { srcBuf in
            dst.withUnsafeMutableBufferPointer { dstBuf in
                (dstBuf.baseAddress! + dstOffset).update(from: srcBuf.baseAddress! + srcOffset, count: width)
            }
        }
    }
}