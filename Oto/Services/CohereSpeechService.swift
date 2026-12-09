//
//  CohereSpeechService.swift
//  Oto
//
//  `SpeechServing` implementation backed by Cohere Transcribe 2 Nano on
//  Apple Neural Engine (CoreML, q8 encoder + fp16 4-layer GQA decoder).
//
//  Memory & performance discipline:
//  - `prepare()` never blocks on CoreML model loading — it verifies disk
//    readiness synchronously, attaches the 16 kHz collector to `AudioBufferRelay`
//    in <1 ms, and pre-warms the CoreML models asynchronously while the user speaks.
//  - Pins both encoder and decoder to `.cpuAndNeuralEngine` (0% Metal GPU usage).
//  - Releases `CoherePipeline` automatically after 5 minutes of inactivity and
//    under macOS memory pressure so idle footprint returns to baseline with
//    zero memory leaks.
//  - Always transcribes in `.verbatim` mode so Oto's `TranscriptPipeline` and
//    `WritingPolishService` (Auto Cleanup / Transforms) behave identically across
//    Apple Speech and Cohere.
//

import AVFoundation
import CoreML
import Foundation
import Synchronization
import os

/// Realtime-safe 16 kHz mono Float32 collector touched by the audio tap thread.
nonisolated final class CohereAudioCollector: Sendable {
    /// 10-minute ceiling at 16 kHz (~38 MB max) so a forgotten hands-free session
    /// can never exhaust RAM.
    static let maximumSamples = 16_000 * 60 * 10

    private static let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: Double(CohereAsrConfig.sampleRate),
        channels: 1,
        interleaved: false
    )!

    private struct State {
        var active = false
        var samples: [Float] = []
        var conversionFailures = 0
        let converter = BufferConverter()
    }

    private struct BufferBox: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
    }

    private let state = Mutex(State())

    init() {}

    func begin() {
        state.withLock { s in
            s.converter.reset()
            s.samples.removeAll(keepingCapacity: false)
            s.samples.reserveCapacity(16_000 * 10) // 10 s initial reservation
            s.conversionFailures = 0
            s.active = true
        }
    }

    func feed(_ buffer: AVAudioPCMBuffer) {
        let boxed = BufferBox(buffer: buffer)
        state.withLock { s in
            guard s.active else { return }
            let converted: AVAudioPCMBuffer
            do {
                converted = try s.converter.convertBuffer(boxed.buffer, to: Self.targetFormat)
            } catch {
                s.conversionFailures += 1
                return
            }
            Self.append(converted, to: &s.samples)
        }
    }

    func finishAndDrain() -> (samples: [Float], conversionFailures: Int) {
        state.withLock { s in
            if s.active, let trailing = try? s.converter.flush(to: Self.targetFormat) {
                Self.append(trailing, to: &s.samples)
            }
            s.active = false
            s.converter.reset()
            let out = s.samples
            s.samples.removeAll(keepingCapacity: false)
            let failures = s.conversionFailures
            s.conversionFailures = 0
            return (out, failures)
        }
    }

    func cancelAndDiscard() {
        state.withLock { s in
            s.active = false
            s.converter.reset()
            s.samples.removeAll(keepingCapacity: false)
            s.conversionFailures = 0
        }
    }

    private static func append(_ buffer: AVAudioPCMBuffer, to samples: inout [Float]) {
        let count = Int(buffer.frameLength)
        guard count > 0, let channel = buffer.floatChannelData?[0] else { return }
        let remaining = maximumSamples - samples.count
        guard remaining > 0 else { return }
        let take = min(count, remaining)
        samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: take))
    }
}

actor CohereSpeechService: SpeechServing {
    /// Release loaded CoreML models after 15 minutes without a dictation so
    /// consecutive dictations stay instant (~40–50 MB ANE RSS) while long-idle
    /// app memory returns to baseline.
    static let idleUnloadInterval: Duration = .seconds(900)

    private let relay: AudioBufferRelay
    private let modelManager: CohereModelManager
    private let permissions: PermissionsManager
    private let languageProvider: @Sendable () -> CohereLanguagePreference
    private let collector = CohereAudioCollector()
    private let log = Logger(subsystem: "app.Oto", category: "cohere-speech")

    private let pipeline = CoherePipeline()
    private var loadedModels: CoherePipeline.LoadedModels?
    private var loadedDirectory: URL?
    private var loadTask: Task<CoherePipeline.LoadedModels, Error>?
    private var loadGeneration: UInt64 = 0
    private var sessionGeneration: UInt64 = 0
    private var isSessionActive = false
    private var transcribeTask: Task<CoherePipeline.TranscriptionResult, Error>?
    private var idleUnloadTask: Task<Void, Never>?
    private var memoryPressureSource: DispatchSourceMemoryPressure?

    init(
        relay: AudioBufferRelay,
        modelManager: CohereModelManager,
        permissions: PermissionsManager = PermissionsManager(),
        languageProvider: @escaping @Sendable () -> CohereLanguagePreference = { CohereLanguagePreference.current() }
    ) {
        self.relay = relay
        self.modelManager = modelManager
        self.permissions = permissions
        self.languageProvider = languageProvider
    }

    func startMemoryPressureObserver() {
        guard memoryPressureSource == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: .global(qos: .utility)
        )
        source.setEventHandler { [weak self] in
            guard let self else { return }
            Task { await self.handleMemoryPressure() }
        }
        source.resume()
        memoryPressureSource = source
    }

    private func handleMemoryPressure() {
        guard !isSessionActive else { return }
        unloadModels(reason: "memory pressure")
    }

    /// Inspects mic permission and local model availability ONLY (never downloads),
    /// attaches the audio collector in <1 ms, and pre-warms CoreML while the user speaks.
    func prepare() async throws {
        startMemoryPressureObserver()
        cancelIdleUnload()
        sessionGeneration &+= 1
        let gen = sessionGeneration
        isSessionActive = true

        var prepared = false
        defer {
            if !prepared, sessionGeneration == gen {
                isSessionActive = false
                relay.reset()
                scheduleIdleUnload()
            }
        }

        guard await permissions.ensureMicrophone() else {
            throw SpeechReadiness.microphoneDenied
        }
        guard sessionGeneration == gen else { throw CancellationError() }

        guard let modelDir = modelManager.installedModelDirectoryIfReady() else {
            let modelState = await modelManager.state
            guard sessionGeneration == gen else { throw CancellationError() }
            if modelState.isBusy {
                throw SpeechSessionError.engineFailure("Cohere model is downloading — wait for it to finish in Settings.")
            }
            throw SpeechSessionError.engineFailure("Cohere model not downloaded — download it in Settings.")
        }

        collector.begin()
        let collector = self.collector
        relay.attach { buffer in
            collector.feed(buffer)
        }

        // Warm CoreML on ANE asynchronously while the user speaks ("free seconds").
        ensureLoading(from: modelDir)
        prepared = true
        log.info("cohere speech prepared (press->ready instant, ANE warming in background)")
    }

    func finish() async throws -> String {
        let gen = sessionGeneration
        let (samples, convFail) = collector.finishAndDrain()
        let dropped = relay.droppedBufferCount()
        let delivered = relay.deliveredBufferCount()
        relay.reset()

        defer {
            if sessionGeneration == gen {
                isSessionActive = false
                scheduleIdleUnload()
            }
        }

        if delivered == 0 {
            throw SpeechSessionError.noAudioCaptured
        }
        if dropped > AudioBufferRelay.maximumDroppedBeforeFailure {
            throw SpeechSessionError.excessiveAudioLoss(dropped: dropped)
        }
        // Cohere rejects clips shorter than 20 ms (320 samples at 16 kHz).
        guard samples.count >= 320 else {
            log.info("cohere audio shorter than 20ms (\(samples.count, privacy: .public) samples); returning empty")
            return ""
        }

        let tFinal = PerfTrace.begin(.finalizeAwait)
        defer { PerfTrace.end(.finalizeAwait, tFinal) }

        let models: CoherePipeline.LoadedModels
        do {
            models = try await resolveModels()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw SpeechSessionError.engineFailure(error.localizedDescription)
        }
        guard sessionGeneration == gen else {
            throw CancellationError()
        }

        let language: CohereAsrConfig.Language? = languageProvider().cohereCode.flatMap {
            CohereAsrConfig.Language(rawValue: $0)
        }
        let pipeline = self.pipeline
        let task = Task {
            try await pipeline.transcribeLong(
                audio: samples,
                models: models,
                language: language,
                transcriptMode: .verbatim
            )
        }
        transcribeTask?.cancel()
        transcribeTask = task
        defer {
            if transcribeTask == task {
                transcribeTask = nil
            }
        }
        do {
            let result = try await task.value

            let trimmed = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            log.info("cohere finished delivered=\(delivered, privacy: .public) dropped=\(dropped, privacy: .public) convFail=\(convFail, privacy: .public) samples=\(samples.count, privacy: .public) chars=\(trimmed.count, privacy: .public) encMs=\(Int(result.encoderSeconds * 1000), privacy: .public) decMs=\(Int(result.decoderSeconds * 1000), privacy: .public) totalMs=\(Int(result.totalSeconds * 1000), privacy: .public)")
            return trimmed
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            log.error("cohere transcription failed: \(error.localizedDescription, privacy: .public)")
            throw SpeechSessionError.engineFailure(error.localizedDescription)
        }
    }

    func cancel() async {
        sessionGeneration &+= 1
        isSessionActive = false
        transcribeTask?.cancel()
        transcribeTask = nil
        collector.cancelAndDiscard()
        relay.reset()
        scheduleIdleUnload()
        log.info("cohere speech cancelled")
    }

    /// One-time ANE compilation pass invoked right after model download so
    /// macOS populates its persistent ANE cache before the user's first dictation.
    /// Leaves the models warm for immediate first use, with the normal idle
    /// unload timer active.
    func optimizeAndWarm(modelDir: URL) async {
        startMemoryPressureObserver()
        cancelIdleUnload()
        ensureLoading(from: modelDir)
        do {
            _ = try await resolveModels()
            log.info("cohere ANE one-time optimization complete")
        } catch {
            log.notice("cohere ANE optimization skipped: \(error.localizedDescription, privacy: .public)")
        }
        scheduleIdleUnload()
    }

    /// Silent background pre-warm for app launch or switching to Cohere in Settings.
    /// Never downloads, never blocks UI, and automatically unloads after idle timeout.
    func prewarmIfInstalled() {
        guard let modelDir = modelManager.installedModelDirectoryIfReady() else { return }
        startMemoryPressureObserver()
        cancelIdleUnload()
        ensureLoading(from: modelDir, priority: .utility)
        scheduleIdleUnload()
    }

    func unloadModels(reason: String = "manual") {
        loadGeneration &+= 1
        cancelIdleUnload()
        loadTask?.cancel()
        loadTask = nil
        if loadedModels != nil {
            loadedModels = nil
            loadedDirectory = nil
            log.info("cohere CoreML models unloaded (\(reason, privacy: .public))")
        }
    }

    // MARK: - Private

    private func ensureLoading(from modelDir: URL, priority: TaskPriority = .userInitiated) {
        if loadedModels != nil, loadedDirectory == modelDir {
            return
        }
        if loadTask != nil, loadedDirectory == modelDir {
            return
        }
        loadedModels = nil
        loadedDirectory = modelDir
        loadTask?.cancel()

        loadTask = Task(priority: priority) {
            try await CoherePipeline.loadModels(
                encoderDir: modelDir,
                decoderDir: modelDir,
                vocabDir: modelDir,
                model: .transcribe2Nano,
                encoderComputeUnits: .cpuAndNeuralEngine,
                decoderComputeUnits: .cpuAndNeuralEngine
            )
        }
    }

    private func resolveModels() async throws -> CoherePipeline.LoadedModels {
        if let loadedModels {
            return loadedModels
        }
        if let loadTask {
            let gen = loadGeneration
            do {
                let models = try await loadTask.value
                guard self.loadGeneration == gen, !Task.isCancelled else {
                    throw CancellationError()
                }
                self.loadedModels = models
                self.loadTask = nil
                return models
            } catch {
                if self.loadGeneration == gen {
                    self.loadTask = nil
                }
                throw error
            }
        }
        guard let modelDir = modelManager.installedModelDirectoryIfReady() else {
            let modelState = await modelManager.state
            if modelState.isBusy {
                throw SpeechSessionError.engineFailure("Cohere model is downloading — wait for it to finish in Settings.")
            }
            throw SpeechSessionError.engineFailure("Cohere model not downloaded — download it in Settings.")
        }
        ensureLoading(from: modelDir)
        let gen = loadGeneration
        guard let task = loadTask else {
            throw SpeechSessionError.engineFailure("Could not initialize Cohere model loader.")
        }
        do {
            let models = try await task.value
            guard self.loadGeneration == gen, !Task.isCancelled else {
                throw CancellationError()
            }
            self.loadedModels = models
            self.loadTask = nil
            return models
        } catch {
            if self.loadGeneration == gen {
                self.loadTask = nil
            }
            throw error
        }
    }

    private func cancelIdleUnload() {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
    }

    private func scheduleIdleUnload() {
        cancelIdleUnload()
        idleUnloadTask = Task { [weak self] in
            do {
                try await Task.sleep(for: Self.idleUnloadInterval)
            } catch {
                return
            }
            await self?.unloadModels(reason: "idle timeout")
        }
    }
}
