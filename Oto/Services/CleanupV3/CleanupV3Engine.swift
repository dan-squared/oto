//
//  CleanupV3Engine.swift
//  Oto
//
//  macOS Core ML runtime for Hex CleanupTaggerV3.1 (MIT License, Copyright 2026
//  Christopher Langton, adapted for Oto).
//
//  Key guarantees:
//  - Runs strictly on `.cpuOnly` (correctness lock: INT8 ModernBERT/GeGLU gives
//    100% fixture agreement on CPU vs 44% on GPU/ANE, keeps weights memory-mapped,
//    takes ~10–30 ms per utterance, and adds 0% GPU/ANE contention with ASR).
//  - Never downloads on shortcut press: `isInstalled` / `prewarmIfInstalled()`
//    only load an already-verified on-disk bundle.
//  - Releases memory automatically after 15 minutes idle and on macOS memory
//    pressure (`DispatchSource.makeMemoryPressureSource`).
//  - Bounded per-request deadline: fails open (`nil`) so `DictationCoordinator`
//    falls back seamlessly to `SpeechCleanupEngine`.
//

import CoreML
import Foundation
import Synchronization
import os

/// Per-dictation deadline calculation (`src/dictation/cleanup/v2/budget.rs`).
nonisolated enum CleanupV3Budget: Equatable, Sendable {
    case warm(TimeInterval)
    case loading

    static let warmFirstWindow: TimeInterval = 0.350
    static let perAdditionalWindow: TimeInterval = 0.250
    static let loadingCap: TimeInterval = 1.000
    static let wordsPerWindow = 300

    static func forText(_ text: String, loaded: Bool) -> CleanupV3Budget {
        guard loaded else { return .loading }
        let windows = text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .reduce(0) { acc, line in
                let wordCount = line.split(whereSeparator: \.isWhitespace).count
                let lineWindows = wordCount == 0 ? 0 : ((wordCount + wordsPerWindow - 1) / wordsPerWindow)
                return acc + lineWindows
            }
        let extra = Double(max(0, windows - 1)) * perAdditionalWindow
        return .warm(min(loadingCap, warmFirstWindow + extra))
    }

    var duration: TimeInterval {
        switch self {
        case .warm(let seconds): seconds
        case .loading: Self.loadingCap
        }
    }
}

/// Protocol seam for neural token-tagger cleanup; tests inject deterministic
/// scorers or fakes without touching disk or Core ML weights.
nonisolated protocol CleanupV3Cleaning: Sendable {
    var isInstalled: Bool { get }
    func prewarmIfInstalled()
    func unload()
    func clean(
        _ text: String,
        engine: SpeechEngine,
        casual: Bool,
        protectedTerms: [String]
    ) async -> String?
}

/// One-shot race gate for bounding blocking Core ML prediction against a deadline.
private nonisolated final class CleanupV3OnceGate: Sendable {
    private enum Resolution {
        case open
        case claimed
        case cancelled
    }

    private struct State {
        var resolution: Resolution = .open
        var timeout: Task<Void, Never>?
        var onCancel: (@Sendable () -> Void)?
    }

    private let state = Mutex(State())

    var isSettled: Bool {
        state.withLock { $0.resolution != .open }
    }

    func claim() -> Bool {
        let toCancel: (Task<Void, Never>?)? = state.withLock { s in
            guard s.resolution == .open else { return nil }
            s.resolution = .claimed
            let t = s.timeout
            s.timeout = nil
            s.onCancel = nil
            return t
        }
        guard let timeoutTask = toCancel else { return false }
        timeoutTask?.cancel()
        return true
    }

    func attach(
        timeout: Task<Void, Never>,
        onCancel: @escaping @Sendable () -> Void
    ) {
        let existingResolution = state.withLock { s -> Resolution in
            if s.resolution != .open { return s.resolution }
            s.timeout = timeout
            s.onCancel = onCancel
            return .open
        }
        switch existingResolution {
        case .open:
            break
        case .cancelled:
            // Cancel won before attach: nobody else will fire onCancel, so
            // resume the continuation once here or the caller hangs forever.
            timeout.cancel()
            onCancel()
        case .claimed:
            // Timeout or worker already claimed & resumed the continuation:
            // cancel the timeout task only — NEVER invoke onCancel (would
            // double-resume the CheckedContinuation and trap).
            timeout.cancel()
        }
    }

    func cancel() {
        let payload: (Task<Void, Never>?, (@Sendable () -> Void)?)? = state.withLock { s in
            guard s.resolution == .open else { return nil }
            s.resolution = .cancelled
            let t = s.timeout
            let c = s.onCancel
            s.timeout = nil
            s.onCancel = nil
            return (t, c)
        }
        guard let (t, onCancel) = payload else { return }
        t?.cancel()
        onCancel?()
    }
}

nonisolated final class CleanupV3Engine: CleanupV3Cleaning, @unchecked Sendable {
    static let idleUnloadInterval: Duration = .seconds(900) // 15 minutes
    private static let warmUpLine =
        "Um, so I was going to send the notes at two thirty, actually let's meet tomorrow."

    enum EngineError: Error, Equatable, LocalizedError {
        case emptyInput
        case deadlineExpired
        case badOutputShape(String)
        case missingAtomScores
        case notInstalled

        var errorDescription: String? {
            switch self {
            case .emptyInput: "the cleanup v3 model was given no words"
            case .deadlineExpired: "cleanup deadline expired"
            case .badOutputShape(let name): "the cleanup v3 model's \(name) has the wrong shape"
            case .missingAtomScores: "cleanup v3 missing atom scores"
            case .notInstalled: "cleanup v3 model is not installed"
            }
        }
    }

    typealias LineScorer = @Sendable (
        _ words: [String],
        _ asr: CleanupV3Asr,
        _ casual: Bool
    ) throws -> ([CleanupV3Logits], CleanupV3Config)

    private struct Loaded {
        let model: MLModel
        let tokenizer: BpeTokenizer
        let config: CleanupV3Config
    }

    private let queue = DispatchQueue(label: "app.Oto.cleanup-tagger-v3", qos: .userInitiated)
    private let log = Logger(subsystem: "app.Oto", category: "cleanup-v3")
    private let modelDirectoryProvider: @Sendable () -> URL?
    private let injectedScorer: LineScorer?
    private let defaultBudgetOverride: TimeInterval?

    private var loaded: Loaded?
    private let loadedFlag = Mutex<Bool>(false)
    private var idleUnloadTask: Task<Void, Never>?
    private var memoryPressureSource: DispatchSourceMemoryPressure?

    init(
        modelManager: CleanupV3ModelManager,
        observeMemoryPressure: Bool = true
    ) {
        self.modelDirectoryProvider = { modelManager.installedModelDirectoryIfReady() }
        self.injectedScorer = nil
        self.defaultBudgetOverride = nil
        if observeMemoryPressure {
            startMemoryPressureObserver()
        }
    }

    /// Deterministic test initializer that exercises multi-line splitting, atomization,
    /// Span-CRF decoding, permanent safety, ITN, and post-processing without Core ML weights.
    init(scorer: @escaping LineScorer, budget: TimeInterval? = nil) {
        self.modelDirectoryProvider = { nil }
        self.injectedScorer = scorer
        self.defaultBudgetOverride = budget
    }

    deinit {
        idleUnloadTask?.cancel()
        memoryPressureSource?.cancel()
    }

    var isInstalled: Bool {
        if injectedScorer != nil { return true }
        return modelDirectoryProvider() != nil
    }

    var isLoaded: Bool {
        loadedFlag.withLock { $0 }
    }

    /// Pre-warms the already-installed Core ML model on a background serial queue
    /// while the user speaks ("free seconds"). Never downloads.
    func prewarmIfInstalled() {
        guard injectedScorer == nil, let dir = modelDirectoryProvider() else { return }
        queue.async {
            _ = try? self.loadedOnQueue(from: dir, warmUp: true)
            self.scheduleIdleUnloadOnQueue()
        }
    }

    func unload() {
        queue.async {
            self.idleUnloadTask?.cancel()
            self.idleUnloadTask = nil
            if self.loaded != nil {
                self.loaded = nil
                self.loadedFlag.withLock { $0 = false }
                self.log.info("cleanup v3 Core ML model unloaded")
            }
        }
    }

    func clean(
        _ text: String,
        engine: SpeechEngine = .appleSpeech,
        casual: Bool = false,
        protectedTerms: [String] = []
    ) async -> String? {
        let budget = defaultBudgetOverride
            ?? CleanupV3Budget.forText(text, loaded: isLoaded).duration
        return await clean(
            text,
            engine: engine,
            casual: casual,
            protectedTerms: protectedTerms,
            within: budget
        )
    }

    func clean(
        _ text: String,
        engine: SpeechEngine = .appleSpeech,
        casual: Bool = false,
        protectedTerms: [String] = [],
        within budget: TimeInterval
    ) async -> String? {
        guard !Task.isCancelled else { return nil }
        let resolvedDir = modelDirectoryProvider()
        if injectedScorer == nil && resolvedDir == nil {
            return nil
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return text
        }

        let asr = CleanupV3Asr(engine: engine)
        let nanos = Int64(max(1, (budget * 1_000_000_000).rounded()))
        let deadline = ContinuousClock.now.advanced(by: .nanoseconds(nanos))
        let gate = CleanupV3OnceGate()

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
                let timeout = Task.detached(priority: .userInitiated) {
                    try? await Task.sleep(for: .nanoseconds(nanos))
                    if gate.claim() {
                        continuation.resume(returning: nil)
                    }
                }
                gate.attach(timeout: timeout) {
                    continuation.resume(returning: nil)
                }
                self.queue.async { [self] in
                    guard !gate.isSettled, ContinuousClock.now < deadline else {
                        if gate.claim() {
                            continuation.resume(returning: nil)
                        }
                        return
                    }
                    let t0 = ContinuousClock.now
                    let cleaned = try? self.cleanOnQueue(
                        text,
                        directory: resolvedDir,
                        asr: asr,
                        casual: casual,
                        protectedTerms: protectedTerms,
                        deadline: deadline
                    )
                    if cleaned != nil {
                        let ms = PerfTrace.ms(t0.duration(to: .now))
                        self.log.debug("cleanup v3 ran in \(ms, privacy: .public)ms asr=\(asr.name, privacy: .public)")
                    }
                    self.scheduleIdleUnloadOnQueue()
                    if gate.claim() {
                        continuation.resume(returning: cleaned)
                    }
                }
            }
        } onCancel: {
            gate.cancel()
        }
    }

    /// Overlapping whole-word BPE window scoring with central-emission stitching.
    static func scoreWords(
        _ words: [String],
        tokenizer: BpeTokenizer,
        config: CleanupV3Config,
        asr: CleanupV3Asr,
        casual: Bool,
        deadline: ContinuousClock.Instant? = nil,
        runWindow: ([Int32]) throws -> [[Float]]
    ) throws -> [CleanupV3Logits] {
        guard !words.isEmpty else { return [] }
        let prefix: [Int32]
        if config.prefixTokens {
            prefix = [
                try tokenizer.prefixID("<asr:\(asr.name)>"),
                try tokenizer.prefixID(casual ? "<style:casual>" : "<style:prose>"),
            ]
        } else {
            prefix = []
        }
        let maxTokens = min(512, config.maxSeqLen)
        var logits = [CleanupV3Logits](repeating: CleanupV3Logits(), count: words.count)
        var margins = [Int](repeating: 0, count: words.count)

        for window in tokenizer.overlapping(words: words, maxTokens: maxTokens, prefix: prefix, overlap: 16) {
            if let deadline, ContinuousClock.now >= deadline {
                throw EngineError.deadlineExpired
            }
            let heads = try runWindow(window.inputIDs)
            if let deadline, ContinuousClock.now >= deadline {
                throw EngineError.deadlineExpired
            }
            let windowCount = window.firstTokenPositions.count
            let tokenLogits = try CleanupV3Logits.fromHeads(
                heads, count: window.inputIDs.count, at: window.firstTokenPositions)
            for local in 0..<windowCount {
                let wordIndex = window.wordRange.lowerBound + local
                let margin = min(local, windowCount - 1 - local) + 1
                if margin > margins[wordIndex] {
                    logits[wordIndex] = tokenLogits[local]
                    margins[wordIndex] = margin
                }
            }
        }

        if margins.contains(0) {
            throw EngineError.missingAtomScores
        }
        return logits
    }

    // MARK: - Queue-Isolated Pipeline

    private func startMemoryPressureObserver() {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: queue
        )
        source.setEventHandler { [weak self] in
            self?.loaded = nil
            // Keep the public flag honest: without this, isLoaded stays true
            // after pressure dropped the model (unload() clears it).
            self?.loadedFlag.withLock { $0 = false }
            self?.idleUnloadTask?.cancel()
            self?.idleUnloadTask = nil
        }
        source.resume()
        memoryPressureSource = source
    }

    private func scheduleIdleUnloadOnQueue() {
        guard injectedScorer == nil else { return }
        idleUnloadTask?.cancel()
        idleUnloadTask = Task { [weak self] in
            do {
                try await Task.sleep(for: Self.idleUnloadInterval)
            } catch {
                return
            }
            self?.unload()
        }
    }

    private func cleanOnQueue(
        _ text: String,
        directory: URL?,
        asr: CleanupV3Asr,
        casual: Bool,
        protectedTerms: [String],
        deadline: ContinuousClock.Instant
    ) throws -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let hasWords = lines.contains { line in
            line.unicodeScalars.contains { !$0.properties.isWhitespace }
        }
        guard hasWords else { return text }

        let protected = CleanupV3ProtectedTerms.cached(protectedTerms)
        let compounds = CleanupV3Post.CompoundVocabulary.cached(terms: protectedTerms)

        var cleanedLines: [String] = []
        cleanedLines.reserveCapacity(lines.count)
        for line in lines {
            let atoms = CleanupV3Atoms(line)
            if atoms.items.isEmpty {
                cleanedLines.append(line)
                continue
            }
            let modelWords = atoms.modelWords()
            let (logits, config) = try scoreLineOnQueue(
                words: modelWords,
                directory: directory,
                asr: asr,
                casual: casual,
                deadline: deadline
            )
            let (rendered, _, _) = try CleanupV3Decoder.decode(
                atoms: atoms,
                logits: logits,
                config: config,
                asr: asr,
                protectedTerms: protected
            )
            cleanedLines.append(compounds.join(rendered))
        }

        let joined = cleanedLines.joined(separator: "\n")
        return CleanupV3Post.finish(joined)
    }

    private func scoreLineOnQueue(
        words: [String],
        directory: URL?,
        asr: CleanupV3Asr,
        casual: Bool,
        deadline: ContinuousClock.Instant
    ) throws -> ([CleanupV3Logits], CleanupV3Config) {
        if let injectedScorer {
            return try injectedScorer(words, asr, casual)
        }
        guard let directory else { throw EngineError.notInstalled }
        // Live path: no warmup sentence — the real scoreWords run below is
        // itself the warm run; a synthetic one would double the first
        // dictation's CoreML cost for zero benefit.
        let state = try loadedOnQueue(from: directory, warmUp: false)
        let logits = try Self.scoreWords(
            words,
            tokenizer: state.tokenizer,
            config: state.config,
            asr: asr,
            casual: casual,
            deadline: deadline
        ) { inputIDs in
            try Self.runCoreML(model: state.model, inputIDs: inputIDs)
        }
        return (logits, state.config)
    }

    private func loadedOnQueue(from directory: URL, warmUp: Bool) throws -> Loaded {
        if let loaded { return loaded }

        let runtimeData = try Data(contentsOf: directory.appendingPathComponent(CleanupV3ModelArtifact.runtimeName))
        let config = try CleanupV3Config.parse(runtimeData)
        let tokenizerData = try Data(contentsOf: directory.appendingPathComponent(CleanupV3ModelArtifact.tokenizerName))
        let tokenizer = try BpeTokenizer.fromJSON(tokenizerData)

        if config.prefixTokens {
            for token in CleanupV3Config.requiredPrefixTokens {
                _ = try tokenizer.prefixID(token)
            }
        }

        let compiledURL = try Self.findCompiledModelSync(in: directory)
        let configuration = MLModelConfiguration()
        // Weight-only INT8 ModernBERT/GeGLU gives only 44% fixture agreement on
        // GPU/ANE versus 100% on CPU_ONLY. This is a correctness lock, not a preference.
        configuration.computeUnits = .cpuOnly

        let model = try MLModel(contentsOf: compiledURL, configuration: configuration)

        // Warm one short sentence so the first real dictation pays zero cold
        // start — only when the load happens off the live path (prewarm).
        // A live-load's first real run warms the same caches for free.
        if warmUp {
            let warmWords = CleanupV3Atoms(Self.warmUpLine).modelWords()
            _ = try Self.scoreWords(
                warmWords,
                tokenizer: tokenizer,
                config: config,
                asr: .qwen3,
                casual: false
            ) { ids in
                try Self.runCoreML(model: model, inputIDs: ids)
            }
        }

        let state = Loaded(model: model, tokenizer: tokenizer, config: config)
        loaded = state
        loadedFlag.withLock { $0 = true }
        return state
    }

    private static func findCompiledModelSync(in folder: URL) throws -> URL {
        let fm = FileManager.default
        let precompiled = folder.appendingPathComponent(CleanupV3ModelArtifact.precompiledName, isDirectory: true)
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: precompiled.path, isDirectory: &isDir), isDir.boolValue {
            return precompiled
        }
        let hashedName = try CleanupV3ModelManager.compiledModelName(in: folder)
        let hashedURL = folder.appendingPathComponent(hashedName, isDirectory: true)
        if fm.fileExists(atPath: hashedURL.path, isDirectory: &isDir), isDir.boolValue {
            return hashedURL
        }
        // Fallback: compile synchronously once if `.mlmodelc` cache was cleared.
        let package = folder.appendingPathComponent(CleanupV3ModelArtifact.packageName, isDirectory: true)
        guard fm.fileExists(atPath: package.path, isDirectory: &isDir), isDir.boolValue else {
            throw EngineError.notInstalled
        }
        let semaphore = DispatchSemaphore(value: 0)
        let box = Mutex<Result<URL, Error>>(.failure(EngineError.notInstalled))
        Task.detached(priority: .userInitiated) {
            do {
                let resolved = try await CleanupV3ModelManager.resolveCompiledModelURL(in: folder)
                box.withLock { $0 = .success(resolved) }
            } catch {
                box.withLock { $0 = .failure(error) }
            }
            semaphore.signal()
        }
        semaphore.wait()
        return try box.withLock { try $0.get() }
    }

    private static func runCoreML(model: MLModel, inputIDs: [Int32]) throws -> [[Float]] {
        let count = inputIDs.count
        guard count > 0 else { throw EngineError.emptyInput }

        let ids = try MLMultiArray(shape: [1, NSNumber(value: count)], dataType: .int32)
        let mask = try MLMultiArray(shape: [1, NSNumber(value: count)], dataType: .int32)
        ids.withUnsafeMutableBufferPointer(ofType: Int32.self) { buffer, strides in
            let step = strides[1]
            for position in 0..<count {
                buffer[position * step] = inputIDs[position]
            }
        }
        mask.withUnsafeMutableBufferPointer(ofType: Int32.self) { buffer, strides in
            let step = strides[1]
            for position in 0..<count {
                buffer[position * step] = 1
            }
        }

        let input = try MLDictionaryFeatureProvider(dictionary: [
            "input_ids": MLFeatureValue(multiArray: ids),
            "attention_mask": MLFeatureValue(multiArray: mask),
        ])
        let output = try autoreleasepool { try model.prediction(from: input) }

        return try zip(CleanupV3Config.outputs, CleanupV3Config.widths).map { name, width in
            try readHeadFlat(output, name: name, length: count, classes: width)
        }
    }

    private static func readHeadFlat(
        _ output: MLFeatureProvider,
        name: String,
        length: Int,
        classes: Int
    ) throws -> [Float] {
        guard let scores = output.featureValue(for: name)?.multiArrayValue,
              scores.shape.count == 3,
              scores.shape[0].intValue == 1,
              scores.shape[1].intValue == length,
              scores.shape[2].intValue == classes else {
            throw EngineError.badOutputShape(name)
        }
        let rowStride = scores.strides[1].intValue
        let classStride = scores.strides[2].intValue
        var flat = [Float](repeating: 0, count: length * classes)
        if scores.dataType == .float32 {
            scores.withUnsafeBufferPointer(ofType: Float.self) { buffer in
                for row in 0..<length {
                    let dstBase = row * classes
                    let srcBase = row * rowStride
                    for col in 0..<classes {
                        flat[dstBase + col] = buffer[srcBase + col * classStride]
                    }
                }
            }
        } else if scores.dataType == .float16 {
            scores.withUnsafeBytes { raw in
                let halves = raw.bindMemory(to: Float16.self)
                let requiredCount = (length - 1) * rowStride + (classes - 1) * classStride + 1
                guard length > 0, classes > 0, requiredCount <= halves.count else { return }
                for row in 0..<length {
                    let dstBase = row * classes
                    let srcBase = row * rowStride
                    for col in 0..<classes {
                        flat[dstBase + col] = Float(halves[srcBase + col * classStride])
                    }
                }
            }
        } else {
            for row in 0..<length {
                let dstBase = row * classes
                for col in 0..<classes {
                    flat[dstBase + col] = scores[[0, NSNumber(value: row), NSNumber(value: col)]].floatValue
                }
            }
        }
        return flat
    }
}
