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

import Accelerate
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
    private var idleUnloadGeneration: UInt64 = 0
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private static let compilingFolders = Mutex<Set<String>>([])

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
            do {
                _ = try self.loadedOnQueue(from: dir, warmUp: true)
            } catch EngineError.notInstalled {
                self.log.debug("cleanup v3 prewarm skipped: model not yet compiled/installed")
            } catch EngineError.deadlineExpired {
                self.log.debug("cleanup v3 prewarm deadline expired")
            } catch {
                self.log.error("cleanup v3 prewarm failed: \(error.localizedDescription, privacy: .public)")
            }
            self.scheduleIdleUnloadOnQueue()
        }
    }

    func unload() {
        queue.async {
            self.idleUnloadGeneration &+= 1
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
                    let cleaned: String?
                    do {
                        cleaned = try self.cleanOnQueue(
                            text,
                            directory: resolvedDir,
                            asr: asr,
                            casual: casual,
                            protectedTerms: protectedTerms,
                            deadline: deadline,
                            isCancelled: { gate.isSettled }
                        )
                        let ms = PerfTrace.ms(t0.duration(to: .now))
                        self.log.debug("cleanup v3 ran in \(ms, privacy: .public)ms asr=\(asr.name, privacy: .public)")
                    } catch EngineError.deadlineExpired {
                        self.log.debug("cleanup v3 deadline expired asr=\(asr.name, privacy: .public)")
                        cleaned = nil
                    } catch EngineError.notInstalled {
                        self.log.debug("cleanup v3 skipped: compiled model not ready asr=\(asr.name, privacy: .public)")
                        cleaned = nil
                    } catch {
                        self.log.error("cleanup v3 failed: \(error.localizedDescription, privacy: .public)")
                        cleaned = nil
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
        isCancelled: () -> Bool = { false },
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
            if isCancelled() {
                throw EngineError.deadlineExpired
            }
            if let deadline, ContinuousClock.now >= deadline {
                throw EngineError.deadlineExpired
            }
            let heads = try runWindow(window.inputIDs)
            if isCancelled() {
                throw EngineError.deadlineExpired
            }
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

    /// Flat contiguous variant of `scoreWords` that writes directly into
    /// `ScoredWindowLogits` (5 contiguous `[Float]` buffers), avoiding
    /// `5 * words.count` small heap allocations on the Core ML hot path.
    static func scoreWordsFlat(
        _ words: [String],
        tokenizer: BpeTokenizer,
        config: CleanupV3Config,
        asr: CleanupV3Asr,
        casual: Bool,
        deadline: ContinuousClock.Instant? = nil,
        isCancelled: () -> Bool = { false },
        headsAlreadyValidated: Bool = false,
        runWindow: ([Int32]) throws -> [[Float]]
    ) throws -> ScoredWindowLogits {
        guard !words.isEmpty else { return ScoredWindowLogits(count: 0) }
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
        var logits = ScoredWindowLogits(count: words.count)
        var margins = [Int](repeating: 0, count: words.count)

        for window in tokenizer.overlapping(words: words, maxTokens: maxTokens, prefix: prefix, overlap: 16) {
            if isCancelled() {
                throw EngineError.deadlineExpired
            }
            if let deadline, ContinuousClock.now >= deadline {
                throw EngineError.deadlineExpired
            }
            let heads = try runWindow(window.inputIDs)
            if isCancelled() {
                throw EngineError.deadlineExpired
            }
            if let deadline, ContinuousClock.now >= deadline {
                throw EngineError.deadlineExpired
            }
            let tokenCount = window.inputIDs.count
            guard heads.count == 5 else {
                throw CleanupV3Config.ConfigError.invalid("cleanup v3 head dimensions or values are invalid")
            }
            if !headsAlreadyValidated {
                for (head, width) in zip(heads, CleanupV3Config.widths) {
                    if head.count != tokenCount * width || head.contains(where: { !$0.isFinite }) {
                        throw CleanupV3Config.ConfigError.invalid("cleanup v3 head dimensions or values are invalid")
                    }
                }
            }
            let windowCount = window.firstTokenPositions.count
            for local in 0..<windowCount {
                let tokenIndex = window.firstTokenPositions[local]
                guard tokenIndex >= 0 && tokenIndex < tokenCount else {
                    throw CleanupV3Config.ConfigError.invalid("cleanup v3 head token position out of bounds")
                }
                let wordIndex = window.wordRange.lowerBound + local
                let margin = min(local, windowCount - 1 - local) + 1
                if margin > margins[wordIndex] {
                    logits.writeWord(at: wordIndex, from: heads, tokenIndex: tokenIndex)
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
            self?.idleUnloadGeneration &+= 1
            self?.idleUnloadTask?.cancel()
            self?.idleUnloadTask = nil
        }
        source.resume()
        memoryPressureSource = source
    }

    private func scheduleIdleUnloadOnQueue() {
        guard injectedScorer == nil, loaded != nil else { return }
        idleUnloadTask?.cancel()
        idleUnloadGeneration &+= 1
        let generation = idleUnloadGeneration
        idleUnloadTask = Task { [weak self] in
            do {
                try await Task.sleep(for: Self.idleUnloadInterval)
            } catch {
                return
            }
            self?.unloadIfGenerationMatches(generation)
        }
    }

    private func unloadIfGenerationMatches(_ generation: UInt64) {
        queue.async {
            guard self.idleUnloadGeneration == generation else { return }
            self.idleUnloadTask = nil
            if self.loaded != nil {
                self.loaded = nil
                self.loadedFlag.withLock { $0 = false }
                self.log.info("cleanup v3 Core ML model unloaded")
            }
        }
    }

    private func cleanOnQueue(
        _ text: String,
        directory: URL?,
        asr: CleanupV3Asr,
        casual: Bool,
        protectedTerms: [String],
        deadline: ContinuousClock.Instant,
        isCancelled: () -> Bool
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
            if isCancelled() || ContinuousClock.now >= deadline {
                throw EngineError.deadlineExpired
            }
            let atoms = CleanupV3Atoms(line)
            if atoms.items.isEmpty {
                cleanedLines.append(line)
                continue
            }
            let modelWords = atoms.modelWords()
            let rendered: String
            if let injectedScorer {
                let (logits, config) = try injectedScorer(modelWords, asr, casual)
                if isCancelled() || ContinuousClock.now >= deadline {
                    throw EngineError.deadlineExpired
                }
                (rendered, _, _) = try CleanupV3Decoder.decode(
                    atoms: atoms,
                    logits: logits,
                    config: config,
                    asr: asr,
                    protectedTerms: protected
                )
            } else {
                guard let directory else { throw EngineError.notInstalled }
                let state = try loadedOnQueue(from: directory, warmUp: false)
                if isCancelled() || ContinuousClock.now >= deadline {
                    throw EngineError.deadlineExpired
                }
                let flatLogits = try Self.scoreWordsFlat(
                    modelWords,
                    tokenizer: state.tokenizer,
                    config: state.config,
                    asr: asr,
                    casual: casual,
                    deadline: deadline,
                    isCancelled: isCancelled,
                    headsAlreadyValidated: true
                ) { inputIDs in
                    try Self.runCoreML(model: state.model, inputIDs: inputIDs)
                }
                if isCancelled() || ContinuousClock.now >= deadline {
                    throw EngineError.deadlineExpired
                }
                (rendered, _, _) = try CleanupV3Decoder.decode(
                    atoms: atoms,
                    flatLogits: flatLogits,
                    config: state.config,
                    asr: asr,
                    protectedTerms: protected
                )
            }
            cleanedLines.append(compounds.join(rendered))
        }

        let joined = cleanedLines.joined(separator: "\n")
        return CleanupV3Post.finish(joined)
    }

    private nonisolated final class LoadSlot<Value>: @unchecked Sendable {
        var result: Result<Value, Error>?
    }

    private func loadedOnQueue(from directory: URL, warmUp: Bool) throws -> Loaded {
        if let loaded { return loaded }

        // Resolve compiled `.mlmodelc` without blocking the serial queue.
        // If missing, kicks off deduplicated async compilation and throws `notInstalled`.
        let compiledURL = try Self.findCompiledModelSync(in: directory)

        // Load runtime.json, tokenizer.json, and MLModel concurrently.
        // `DispatchGroup.wait()` establishes the happens-before edge before reading each slot.
        let modelSlot = LoadSlot<MLModel>()
        let configSlot = LoadSlot<CleanupV3Config>()
        let tokSlot = LoadSlot<BpeTokenizer>()

        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let configuration = MLModelConfiguration()
            // Weight-only INT8 ModernBERT/GeGLU gives only 44% fixture agreement on
            // GPU/ANE versus 100% on CPU_ONLY. This is a correctness lock, not a preference.
            configuration.computeUnits = .cpuOnly
            do {
                let m = try MLModel(contentsOf: compiledURL, configuration: configuration)
                modelSlot.result = .success(m)
            } catch {
                modelSlot.result = .failure(error)
            }
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let runtimeData = try Data(contentsOf: directory.appendingPathComponent(CleanupV3ModelArtifact.runtimeName))
                let cfg = try CleanupV3Config.parse(runtimeData)
                configSlot.result = .success(cfg)
            } catch {
                configSlot.result = .failure(error)
            }
            group.leave()
        }
        do {
            let tokenizerData = try Data(contentsOf: directory.appendingPathComponent(CleanupV3ModelArtifact.tokenizerName))
            let tok = try BpeTokenizer.fromJSON(tokenizerData)
            tokSlot.result = .success(tok)
        } catch {
            tokSlot.result = .failure(error)
        }
        group.wait()

        let config = try configSlot.result!.get()
        let tokenizer = try tokSlot.result!.get()
        let model = try modelSlot.result!.get()

        if config.prefixTokens {
            for token in CleanupV3Config.requiredPrefixTokens {
                _ = try tokenizer.prefixID(token)
            }
        }

        // Warm one short sentence so the first real dictation pays zero cold
        // start — only when the load happens off the live path (prewarm).
        // A live-load's first real run warms the same caches for free.
        if warmUp {
            let warmWords = CleanupV3Atoms(Self.warmUpLine).modelWords()
            _ = try Self.scoreWordsFlat(
                warmWords,
                tokenizer: tokenizer,
                config: config,
                asr: .qwen3,
                casual: false,
                headsAlreadyValidated: true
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
        // Cache missing: kick off deduplicated background compilation and fail open
        // for the current utterance rather than blocking the serial queue.
        let package = folder.appendingPathComponent(CleanupV3ModelArtifact.packageName, isDirectory: true)
        guard fm.fileExists(atPath: package.path, isDirectory: &isDir), isDir.boolValue else {
            throw EngineError.notInstalled
        }
        let path = folder.path
        let shouldStart = compilingFolders.withLock { $0.insert(path).inserted }
        if shouldStart {
            Task.detached(priority: .utility) {
                defer { _ = compilingFolders.withLock { $0.remove(path) } }
                do {
                    _ = try await CleanupV3ModelManager.resolveCompiledModelURL(in: folder)
                } catch {
                    Logger(subsystem: "app.Oto", category: "cleanup-v3")
                        .error("cleanup v3 background compile failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
        throw EngineError.notInstalled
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
        guard length > 0, classes > 0,
              let scores = output.featureValue(for: name)?.multiArrayValue,
              scores.shape.count == 3,
              scores.strides.count == 3,
              scores.shape[0].intValue == 1,
              scores.shape[1].intValue == length,
              scores.shape[2].intValue == classes else {
            throw EngineError.badOutputShape(name)
        }
        let rowStride = scores.strides[1].intValue
        let classStride = scores.strides[2].intValue
        guard rowStride >= 0, classStride >= 0 else {
            throw EngineError.badOutputShape(name)
        }
        let (totalCount, totalOv) = length.multipliedReportingOverflow(by: classes)
        let (rOff, rOv) = (length - 1).multipliedReportingOverflow(by: rowStride)
        let (cOff, cOv) = (classes - 1).multipliedReportingOverflow(by: classStride)
        let (lastIdx, lOv) = rOff.addingReportingOverflow(cOff)
        let (requiredCount, reqOv) = lastIdx.addingReportingOverflow(1)
        guard !totalOv, !rOv, !cOv, !lOv, !reqOv, requiredCount > 0 else {
            throw EngineError.badOutputShape(name)
        }

        let isContiguous = classStride == 1 && rowStride == classes
        var flat = [Float](repeating: 0, count: totalCount)

        if scores.dataType == .float32 {
            let valid: Bool = scores.withUnsafeBytes { raw in
                let byteStride = MemoryLayout<Float>.stride
                let (reqBytes, byteOv) = requiredCount.multipliedReportingOverflow(by: byteStride)
                guard !byteOv, reqBytes <= raw.count, let srcBase = raw.baseAddress else {
                    return false
                }
                if isContiguous {
                    return flat.withUnsafeMutableBufferPointer { dstBuf in
                        let dstBase = dstBuf.baseAddress!
                        memcpy(dstBase, srcBase, reqBytes)
                        for i in 0..<totalCount {
                            if !dstBase[i].isFinite { return false }
                        }
                        return true
                    }
                }
                return flat.withUnsafeMutableBufferPointer { dstBuf in
                    let dstBase = dstBuf.baseAddress!
                    for row in 0..<length {
                        let dstRow = row * classes
                        let srcRow = row * rowStride
                        for col in 0..<classes {
                            let v = raw.loadUnaligned(
                                fromByteOffset: (srcRow + col * classStride) * byteStride,
                                as: Float.self
                            )
                            if !v.isFinite { return false }
                            dstBase[dstRow + col] = v
                        }
                    }
                    return true
                }
            }
            guard valid else {
                throw EngineError.badOutputShape(name)
            }
        } else if scores.dataType == .float16 {
            let valid: Bool = scores.withUnsafeBytes { raw in
                let byteStride = MemoryLayout<UInt16>.stride
                let (reqBytes, byteOv) = requiredCount.multipliedReportingOverflow(by: byteStride)
                guard !byteOv, reqBytes <= raw.count, let srcBase = raw.baseAddress else {
                    return false
                }
                if isContiguous {
                    let converted = flat.withUnsafeMutableBufferPointer { dstBuf -> Bool in
                        var srcImg = vImage_Buffer(
                            data: UnsafeMutableRawPointer(mutating: srcBase),
                            height: 1,
                            width: vImagePixelCount(totalCount),
                            rowBytes: totalCount * byteStride
                        )
                        var dstImg = vImage_Buffer(
                            data: dstBuf.baseAddress!,
                            height: 1,
                            width: vImagePixelCount(totalCount),
                            rowBytes: totalCount * MemoryLayout<Float>.stride
                        )
                        let err = vImageConvert_Planar16FtoPlanarF(&srcImg, &dstImg, vImage_Flags(kvImageNoFlags))
                        guard err == kvImageNoError else { return false }
                        return true
                    }
                    if converted {
                        return flat.withUnsafeBufferPointer { dstBuf in
                            let ptr = dstBuf.baseAddress!
                            for i in 0..<totalCount {
                                if !ptr[i].isFinite { return false }
                            }
                            return true
                        }
                    }
                }
                return flat.withUnsafeMutableBufferPointer { dstBuf in
                    let dstBase = dstBuf.baseAddress!
                    for row in 0..<length {
                        let dstRow = row * classes
                        let srcRow = row * rowStride
                        for col in 0..<classes {
                            let bits = raw.loadUnaligned(
                                fromByteOffset: (srcRow + col * classStride) * byteStride,
                                as: UInt16.self
                            )
                            let v = Float(Float16(bitPattern: bits))
                            if !v.isFinite { return false }
                            dstBase[dstRow + col] = v
                        }
                    }
                    return true
                }
            }
            guard valid else {
                throw EngineError.badOutputShape(name)
            }
        } else {
            for row in 0..<length {
                let dstBase = row * classes
                for col in 0..<classes {
                    let v = scores[[0, NSNumber(value: row), NSNumber(value: col)]].floatValue
                    guard v.isFinite else {
                        throw EngineError.badOutputShape(name)
                    }
                    flat[dstBase + col] = v
                }
            }
        }
        return flat
    }
}
