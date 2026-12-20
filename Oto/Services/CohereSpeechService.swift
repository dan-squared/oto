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

import Accelerate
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
        /// Immutable chunk list: each converted buffer appends as a small chunk
        /// so `snapshotUncommitted` can copy only the chunk-reference array
        /// under the lock without bumping refcount on a single giant mutable
        /// buffer (which would force a multi-MB CoW copy on the audio tap thread).
        var chunks: [[Float]] = []
        var totalSamples = 0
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
            s.chunks.removeAll(keepingCapacity: false)
            s.chunks.reserveCapacity(128)
            s.totalSamples = 0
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
                converted = try s.converter.convertIntoScratch(boxed.buffer, to: Self.targetFormat)
            } catch {
                s.conversionFailures += 1
                return
            }
            Self.append(converted, to: &s)
        }
    }

    /// Tail activity without copying the window: total count, uncommitted
    /// count, and RMS of the latest ~300 ms via zero-allocation `vDSP_svesq`
    /// accumulation over `chunks.reversed()`.
    func recentActivity(from offset: Int) -> (totalCount: Int, uncommittedCount: Int, recentRMS: Float) {
        let (chunks, total): ([[Float]], Int) = state.withLock { s in (s.chunks, s.totalSamples) }
        let clamped = max(0, min(offset, total))
        let uncommitted = total - clamped
        guard uncommitted > 0 else { return (total, 0, 0) }
        let window = min(4_800, uncommitted)
        var sumSq: Float = 0
        var counted = 0
        var remaining = window
        for chunk in chunks.reversed() where remaining > 0 {
            let take = min(chunk.count, remaining)
            let start = chunk.count - take
            chunk.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                var chunkSumSq: Float = 0
                vDSP_svesq(base.advanced(by: start), 1, &chunkSumSq, vDSP_Length(take))
                sumSq += chunkSumSq
            }
            counted += take
            remaining -= take
        }
        let rms: Float = counted > 0 ? sqrt(sumSq / Float(counted)) : 0
        return (total, uncommitted, rms.isFinite ? rms : 0)
    }

    /// Appends newly arrived samples in `[offset, total)` into `destination`
    /// without re-copying previously snapshotted samples. Returns total count.
    func appendUncommitted(from offset: Int, into destination: inout [Float]) -> Int {
        let (chunks, total, clamped): ([[Float]], Int, Int) = state.withLock { s in
            let total = s.totalSamples
            let clamped = max(0, min(offset, total))
            guard clamped < total else { return ([], total, total) }
            return (s.chunks, total, clamped)
        }
        guard clamped < total else { return total }

        destination.reserveCapacity(destination.count + (total - clamped))
        var cursor = 0
        for chunk in chunks {
            let chunkEnd = cursor + chunk.count
            if chunkEnd > clamped {
                let startInChunk = max(0, clamped - cursor)
                if startInChunk == 0 {
                    destination.append(contentsOf: chunk)
                } else {
                    destination.append(contentsOf: chunk[startInChunk...])
                }
            }
            cursor = chunkEnd
            if cursor >= total { break }
        }
        return total
    }

    /// Non-blocking snapshot of samples captured from `offset` onward, along
    /// with total captured sample count and RMS energy of the latest ~300 ms
    /// (for speech-gated real-time streaming). Never triggers CoW on the audio tap.
    func snapshotUncommitted(from offset: Int) -> (samples: [Float], totalCount: Int, recentRMS: Float) {
        let (chunks, total, clamped): ([[Float]], Int, Int) = state.withLock { s in
            let total = s.totalSamples
            let clamped = max(0, min(offset, total))
            guard clamped < total else { return ([], total, total) }
            return (s.chunks, total, clamped)
        }
        guard clamped < total else {
            return ([], total, 0)
        }

        let needed = total - clamped
        var slice: [Float] = []
        slice.reserveCapacity(needed)
        var cursor = 0
        for chunk in chunks {
            let chunkEnd = cursor + chunk.count
            if chunkEnd > clamped {
                let startInChunk = max(0, clamped - cursor)
                if startInChunk == 0 {
                    slice.append(contentsOf: chunk)
                } else {
                    slice.append(contentsOf: chunk[startInChunk...])
                }
            }
            cursor = chunkEnd
            if cursor >= total { break }
        }

        let rmsWindow = min(4_800, slice.count)
        var rms: Float = 0
        if rmsWindow > 0 {
            slice.withUnsafeBufferPointer { buf in
                if let base = buf.baseAddress {
                    vDSP_rmsqv(base.advanced(by: slice.count - rmsWindow), 1, &rms, vDSP_Length(rmsWindow))
                }
            }
        }
        return (slice, total, rms.isFinite ? rms : 0)
    }

    func finishAndDrain() -> (samples: [Float], conversionFailures: Int) {
        let (chunks, total, failures): ([[Float]], Int, Int) = state.withLock { s in
            if s.active, let trailing = try? s.converter.flush(to: Self.targetFormat) {
                Self.append(trailing, to: &s)
            }
            s.active = false
            s.converter.reset()
            let chunks = s.chunks
            let total = s.totalSamples
            s.chunks.removeAll(keepingCapacity: false)
            s.totalSamples = 0
            let failures = s.conversionFailures
            s.conversionFailures = 0
            return (chunks, total, failures)
        }
        var out: [Float] = []
        out.reserveCapacity(total)
        for chunk in chunks {
            out.append(contentsOf: chunk)
        }
        return (out, failures)
    }

    func cancelAndDiscard() {
        state.withLock { s in
            s.active = false
            s.converter.reset()
            s.chunks.removeAll(keepingCapacity: false)
            s.totalSamples = 0
            s.conversionFailures = 0
        }
    }

    private static func append(_ buffer: AVAudioPCMBuffer, to state: inout State) {
        let count = Int(buffer.frameLength)
        guard count > 0, let channel = buffer.floatChannelData?[0] else { return }
        let remaining = maximumSamples - state.totalSamples
        guard remaining > 0 else { return }
        let take = min(count, remaining)
        state.chunks.append(Array(UnsafeBufferPointer(start: channel, count: take)))
        state.totalSamples += take
    }
}

actor CohereSpeechService: SpeechServing {
    /// Release loaded CoreML models after 15 minutes without a dictation so
    /// consecutive dictations stay instant (~40–50 MB ANE RSS) while long-idle
    /// app memory returns to baseline.
    static let idleUnloadInterval: Duration = .seconds(900)

    /// Cadence between live streaming decode passes while speaking.
    nonisolated static let streamingPollInterval: Duration = .milliseconds(220)
    /// Minimum newly arrived samples (~200 ms at 16 kHz) before triggering a new
    /// streaming decode pass.
    nonisolated static let streamingMinNewSamples = 3_200
    /// Minimum audio duration (~350 ms at 16 kHz) before the very first live partial.
    nonisolated static let streamingMinInitialSamples = 5_600
    /// Recent RMS floor for speech activity gating (~ -44 dBFS).
    nonisolated static let streamingSpeechRMSThreshold: Float = 0.006
    /// Uncommitted window length (24 s) at which a long session commits at the
    /// quietest pause and advances the window offset.
    nonisolated static let streamingWindowAdvanceSamples = 16_000 * 24
    nonisolated static let streamingPauseSearchSamples = 16_000 * 6

    /// Conservative silence peak ceiling for reusing the last streaming decode
    /// when tiny trailing samples arrived between the last poll and key-up.
    nonisolated static let trailingSilenceReusePeak: Float = 0.002

    private let relay: AudioBufferRelay
    private let modelManager: CohereModelManager
    private let languageProvider: @Sendable () -> CohereLanguagePreference
    private let cleanupSettingsProvider: @Sendable () -> SpeechCleanupSettings
    private let streamingEnabledProvider: @Sendable () -> Bool
    /// When true, `CleanupTaggerV3.1` will run on the final transcript — keep
    /// Cohere in `.verbatim` so the Span-CRF sees intact reparandum + cue words.
    private let neuralCleanupActiveProvider: @Sendable () -> Bool
    private let collector = CohereAudioCollector()
    private let log = Logger(subsystem: "app.Oto", category: "cohere-speech")

    private let pipeline = CoherePipeline()
    private var loadedModels: CoherePipeline.LoadedModels?
    private var loadedDirectory: URL?
    private var loadTask: Task<CoherePipeline.LoadedModels, Error>?
    private var loadGeneration: UInt64 = 0
    private var streamTokenCounter: UInt64 = 0
    private var sessionGeneration: UInt64 = 0
    private var isSessionActive = false
    private var transcribeTask: Task<CoherePipeline.TranscriptionResult, Error>?
    private var streamTask: Task<Void, Never>?
    private var partialHandler: (@Sendable (SpeechPartialUpdate) -> Void)?
    private var stabilizer = CohereStreamingStabilizer()
    private var committedSampleOffset = 0
    /// Last successful streaming window decode, keyed by exact sample span:
    /// when key-up lands with no new audio since the last poll, `finish()`
    /// reuses this text instead of re-running mel+encode+decode on
    /// identical samples.
    private var lastStreamingResult: (
        baseOffset: Int, windowCount: Int,
        language: CohereAsrConfig.Language?, mode: CohereAsrConfig.TranscriptMode,
        text: String
    )?
    private var idleUnloadTask: Task<Void, Never>?
    private var memoryPressureSource: DispatchSourceMemoryPressure?

    init(
        relay: AudioBufferRelay,
        modelManager: CohereModelManager,
        permissions: PermissionsManager = PermissionsManager(),
        languageProvider: @escaping @Sendable () -> CohereLanguagePreference = { CohereLanguagePreference.current() },
        cleanupSettingsProvider: @escaping @Sendable () -> SpeechCleanupSettings = { SpeechCleanupSettings.current() },
        streamingEnabledProvider: @escaping @Sendable () -> Bool = { LiveStreamingSettings.isEnabled() },
        neuralCleanupActiveProvider: @escaping @Sendable () -> Bool = { false }
    ) {
        self.relay = relay
        self.modelManager = modelManager
        _ = permissions
        self.languageProvider = languageProvider
        self.cleanupSettingsProvider = cleanupSettingsProvider
        self.streamingEnabledProvider = streamingEnabledProvider
        self.neuralCleanupActiveProvider = neuralCleanupActiveProvider
    }

    func setPartialHandler(_ handler: (@Sendable (SpeechPartialUpdate) -> Void)?) async {
        partialHandler = handler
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

        // Microphone permission is already gated by DictationCoordinator before
        // prepare() runs (matching AppleSpeechService.prepare()).
        guard let modelDir = modelManager.installedModelDirectoryIfReady() else {
            let modelState = await modelManager.state
            guard sessionGeneration == gen else { throw CancellationError() }
            if modelState.isBusy {
                throw SpeechSessionError.engineFailure("Cohere model is downloading — wait for it to finish in Settings.")
            }
            throw SpeechSessionError.engineFailure("Cohere model not downloaded — download it in Settings.")
        }

        streamTask?.cancel()
        streamTask = nil
        transcribeTask?.cancel()
        transcribeTask = nil
        stabilizer.reset()
        committedSampleOffset = 0
        lastStreamingResult = nil

        collector.begin()
        let collector = self.collector
        relay.attach { buffer in
            collector.feed(buffer)
        }

        // Warm CoreML on ANE asynchronously while the user speaks ("free seconds").
        ensureLoading(from: modelDir)
        if partialHandler != nil && streamingEnabledProvider() {
            startStreamingLoop(generation: gen)
        }
        prepared = true
        log.info("cohere speech prepared (press->ready instant, ANE warming in background)")
    }

    /// Key-up stop: signal cancellation to the streaming loop immediately
    /// without blocking the release-tail drain. Any in-flight ANE pass unwinds
    /// concurrently with `drainReleaseTail()`, and `finish()` awaits completion
    /// before launching the authoritative final decode.
    func stopStreaming() async {
        streamTask?.cancel()
    }

    func finish() async throws -> String {
        let gen = sessionGeneration
        // Stop any in-flight streaming decode immediately so CoreML is free for
        // the final authoritative pass.
        if let activeStream = streamTask {
            activeStream.cancel()
            await activeStream.value
            if sessionGeneration == gen {
                streamTask = nil
            }
        }
        guard sessionGeneration == gen else {
            throw CancellationError()
        }

        let (samples, convFail) = collector.finishAndDrain()
        let dropped = relay.droppedBufferCount()
        let delivered = relay.deliveredBufferCount()
        relay.reset()

        let lockedOffset = committedSampleOffset
        let lockedStabilizer = stabilizer
        stabilizer.reset()
        committedSampleOffset = 0

        defer {
            if sessionGeneration == gen {
                isSessionActive = false
                pipeline.clearMelCache()
                scheduleIdleUnload()
            }
        }

        if delivered == 0 {
            throw SpeechSessionError.noAudioCaptured
        }
        // Conversion failures are lost audio too: counting only relay drops
        // let a 100%-conversion-failure session return empty "success"
        // (including short sessions where delivered <= maximumDroppedBeforeFailure).
        let lostTotal = dropped + convFail
        if lostTotal > AudioBufferRelay.maximumDroppedBeforeFailure
            || (delivered > 0 && convFail >= delivered)
        {
            throw SpeechSessionError.excessiveAudioLoss(dropped: lostTotal)
        }
        // Only decode audio captured after any already-committed pause window.
        let tailSamples: [Float]
        if lockedOffset > 0 && lockedOffset < samples.count {
            tailSamples = Array(samples[lockedOffset...])
        } else if lockedOffset >= samples.count && !lockedStabilizer.lockedPrefix.isEmpty {
            return lockedStabilizer.lockedPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            tailSamples = samples
        }

        // Cohere rejects clips shorter than 20 ms (320 samples at 16 kHz).
        guard tailSamples.count >= 320 else {
            if !lockedStabilizer.lockedPrefix.isEmpty {
                return lockedStabilizer.lockedPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            log.info("cohere audio shorter than 20ms (\(samples.count, privacy: .public) samples); returning empty")
            return ""
        }

        let tFinal = PerfTrace.begin(.finalizeAwait)
        defer { PerfTrace.end(.finalizeAwait, tFinal) }

        let language: CohereAsrConfig.Language? = languageProvider().cohereCode.flatMap {
            CohereAsrConfig.Language(rawValue: $0)
        }
        let settings = cleanupSettingsProvider()
        let transcriptMode: CohereAsrConfig.TranscriptMode =
            (settings.removeFillers && !neuralCleanupActiveProvider()) ? .clean : .verbatim

        // Reuse the last streaming decode when the span matches exactly, or
        // when only ultra-quiet trailing samples (|x| < 0.002) arrived after it.
        if let cached = lastStreamingResult,
           cached.baseOffset == lockedOffset,
           cached.language == language,
           cached.mode == transcriptMode,
           Self.canReuseStreamingResult(cachedWindowCount: cached.windowCount, tailSamples: tailSamples)
        {
            lastStreamingResult = nil
            let stitched = lockedStabilizer.finalize(tailText: cached.text)
            let trimmed = stitched.trimmingCharacters(in: .whitespacesAndNewlines)
            log.info("cohere finished (streaming cache hit) samples=\(samples.count, privacy: .public) tail=\(tailSamples.count, privacy: .public) cached=\(cached.windowCount, privacy: .public) chars=\(trimmed.count, privacy: .public)")
            return trimmed
        }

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

        let pipeline = self.pipeline
        let task = Task {
            try await pipeline.transcribeLong(
                audio: tailSamples,
                models: models,
                language: language,
                transcriptMode: transcriptMode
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

            let stitched = lockedStabilizer.finalize(tailText: result.text)
            let trimmed = stitched.trimmingCharacters(in: .whitespacesAndNewlines)
            log.info("cohere finished delivered=\(delivered, privacy: .public) dropped=\(dropped, privacy: .public) convFail=\(convFail, privacy: .public) samples=\(samples.count, privacy: .public) tailSamples=\(tailSamples.count, privacy: .public) chars=\(trimmed.count, privacy: .public) encMs=\(Int(result.encoderSeconds * 1000), privacy: .public) decMs=\(Int(result.decoderSeconds * 1000), privacy: .public) totalMs=\(Int(result.totalSeconds * 1000), privacy: .public)")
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
        streamTask?.cancel()
        streamTask = nil
        transcribeTask?.cancel()
        transcribeTask = nil
        stabilizer.reset()
        committedSampleOffset = 0
        lastStreamingResult = nil
        collector.cancelAndDiscard()
        pipeline.clearMelCache()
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
        pipeline.clearMelCache()
        if loadedModels != nil {
            loadedModels = nil
            loadedDirectory = nil
            log.info("cohere CoreML models unloaded (\(reason, privacy: .public))")
        }
    }

    // MARK: - Private

    /// Speech-activity-gated background streaming loop. Decodes the active
    /// uncommitted window on ANE while the user speaks, emits LocalAgreement-2
    /// committed + volatile updates, and advances past quiet pauses on long
    /// (>24 s) sessions so both memory and finalize latency stay bounded.
    private func startStreamingLoop(generation gen: UInt64) {
        streamTask?.cancel()
        streamTask = Task(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await self.runStreamingLoop(generation: gen)
        }
    }

    private func runStreamingLoop(generation gen: UInt64) async {
        let models: CoherePipeline.LoadedModels
        do {
            models = try await resolveModels()
        } catch {
            return
        }
        guard sessionGeneration == gen, isSessionActive, !Task.isCancelled else { return }

        let language: CohereAsrConfig.Language? = languageProvider().cohereCode.flatMap {
            CohereAsrConfig.Language(rawValue: $0)
        }
        let settings = cleanupSettingsProvider()
        let transcriptMode: CohereAsrConfig.TranscriptMode =
            (settings.removeFillers && !neuralCleanupActiveProvider()) ? .clean : .verbatim

        var lastDecodedTotal = 0
        var lastEmitted = SpeechPartialUpdate(committedText: "", volatileText: "")
        // Reusable append-only window buffer + monotonic stream token so
        // `CohereMelSpectrogram` verifies prefix hits in O(1) without copying
        // the full 2.24 MB window every poll.
        var windowBuffer: [Float] = []
        windowBuffer.reserveCapacity(min(CohereAsrConfig.maxSamples, Self.streamingWindowAdvanceSamples))
        var windowBaseOffset = committedSampleOffset
        streamTokenCounter &+= 1
        var activeStreamToken = streamTokenCounter
        // While the tail is quiet, allow at most one trailing decode after
        // speech so the last syllable lands, then sleep until speech resumes
        // instead of decoding silence every poll on the ANE.
        var pendingTrailingPass = false
        var nextSleep: Duration = Self.streamingPollInterval

        while !Task.isCancelled, sessionGeneration == gen, isSessionActive {
            if nextSleep > .zero {
                do {
                    try await Task.sleep(for: nextSleep)
                } catch {
                    break
                }
            } else {
                await Task.yield()
            }
            guard !Task.isCancelled, sessionGeneration == gen, isSessionActive else { break }
            nextSleep = Self.streamingPollInterval
            let pollStart = ContinuousClock.now

            // Gate on tail activity BEFORE appending the window: silent polls
            // (the common case mid-dictation pauses) pay only for zero-alloc
            // `vDSP_svesq` over the last ~300 ms.
            let activity = collector.recentActivity(from: committedSampleOffset)
            guard activity.uncommittedCount >= Self.streamingMinInitialSamples else { continue }
            guard activity.totalCount - lastDecodedTotal >= Self.streamingMinNewSamples else { continue }
            // Skip silent stretches unless this is the one trailing pass
            // after recent speech.
            let isSpeech = activity.recentRMS >= Self.streamingSpeechRMSThreshold
            if !isSpeech {
                guard pendingTrailingPass else { continue }
                pendingTrailingPass = false
            }

            let decodeBase = committedSampleOffset
            if windowBaseOffset != decodeBase {
                windowBuffer.removeAll(keepingCapacity: true)
                windowBaseOffset = decodeBase
                streamTokenCounter &+= 1
                activeStreamToken = streamTokenCounter
            }
            let snapTotal = collector.appendUncommitted(
                from: windowBaseOffset + windowBuffer.count,
                into: &windowBuffer
            )

            // If uncommitted audio exceeds 24 s, clamp the search ceiling to
            // the 35 s encoder limit FIRST so pause search finds a real quiet
            // boundary inside [windowEnd - 6 s, windowEnd] instead of chopping
            // mid-word at 35.0 s.
            if windowBuffer.count >= Self.streamingWindowAdvanceSamples {
                let windowEnd = min(windowBuffer.count, CohereAsrConfig.maxSamples)
                let searchFrom = max(0, windowEnd - Self.streamingPauseSearchSamples)
                let cutInSlice = CoherePipeline.quietestWindowStart(
                    windowBuffer,
                    from: searchFrom,
                    to: windowEnd,
                    windowSamples: CohereAsrConfig.pauseEnergyWindowSamples
                )
                let cutCount = max(
                    Self.streamingMinInitialSamples,
                    min(cutInSlice, windowEnd)
                )
                let chunkAudio = Array(windowBuffer.prefix(cutCount))
                do {
                    let result = try await pipeline.transcribe(
                        audio: chunkAudio,
                        models: models,
                        language: language,
                        transcriptMode: transcriptMode,
                        streamToken: nil
                    )
                    guard !Task.isCancelled, sessionGeneration == gen, isSessionActive else { break }
                    stabilizer.commitWindow(text: result.text)
                    committedSampleOffset += cutCount
                    windowBuffer.removeFirst(cutCount)
                    windowBaseOffset = committedSampleOffset
                    streamTokenCounter &+= 1
                    activeStreamToken = streamTokenCounter
                    lastDecodedTotal = committedSampleOffset
                    pendingTrailingPass = false
                    let update = SpeechPartialUpdate(
                        committedText: stabilizer.lockedPrefix,
                        volatileText: ""
                    )
                    if update != lastEmitted, !update.isEmpty {
                        lastEmitted = update
                        partialHandler?(update)
                    }
                    let elapsed = pollStart.duration(to: .now)
                    nextSleep = elapsed < Self.streamingPollInterval ? (Self.streamingPollInterval - elapsed) : .zero
                } catch {
                    if Task.isCancelled { break }
                    lastDecodedTotal = snapTotal
                    pendingTrailingPass = false
                    log.error("cohere streaming pause-commit decode failed: \(error.localizedDescription, privacy: .public)")
                }
                continue
            }

            // Normal live decode of the uncommitted tail (capped at 35 s).
            let windowAudio = windowBuffer.count <= CohereAsrConfig.maxSamples
                ? windowBuffer
                : Array(windowBuffer.prefix(CohereAsrConfig.maxSamples))
            let windowToken: UInt64? = windowBuffer.count <= CohereAsrConfig.maxSamples ? activeStreamToken : nil
            do {
                let result = try await pipeline.transcribe(
                    audio: windowAudio,
                    models: models,
                    language: language,
                    transcriptMode: transcriptMode,
                    streamToken: windowToken
                )
                guard !Task.isCancelled, sessionGeneration == gen, isSessionActive else { break }
                lastDecodedTotal = snapTotal
                pendingTrailingPass = isSpeech
                lastStreamingResult = (
                    baseOffset: decodeBase, windowCount: windowAudio.count,
                    language: language, mode: transcriptMode, text: result.text
                )
                let update = stabilizer.ingest(windowText: result.text)
                if update != lastEmitted, !update.isEmpty {
                    lastEmitted = update
                    partialHandler?(update)
                }
                let elapsed = pollStart.duration(to: .now)
                nextSleep = elapsed < Self.streamingPollInterval ? (Self.streamingPollInterval - elapsed) : .zero
            } catch {
                if Task.isCancelled { break }
                lastDecodedTotal = snapTotal
                pendingTrailingPass = false
                log.error("cohere streaming decode failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    nonisolated static func canReuseStreamingResult(
        cachedWindowCount: Int,
        tailSamples: [Float],
        silencePeakThreshold: Float = trailingSilenceReusePeak
    ) -> Bool {
        if cachedWindowCount == tailSamples.count { return true }
        guard tailSamples.count > cachedWindowCount, cachedWindowCount >= 0 else { return false }
        let trailingCount = tailSamples.count - cachedWindowCount
        var peak: Float = 0
        tailSamples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            vDSP_maxmgv(base.advanced(by: cachedWindowCount), 1, &peak, vDSP_Length(trailingCount))
        }
        return peak < silencePeakThreshold
    }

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
                // Cache the loaded 530 MB models BEFORE checking caller
                // cancellation: cancelling `streamTask` on key-up must not
                // discard a completed cold-start load and force `finish()` to
                // reload from scratch.
                if self.loadGeneration == gen {
                    self.loadedModels = models
                    self.loadTask = nil
                }
                guard self.loadGeneration == gen, !Task.isCancelled else {
                    throw CancellationError()
                }
                return models
            } catch {
                if self.loadGeneration == gen, self.loadedModels == nil {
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
            if self.loadGeneration == gen {
                self.loadedModels = models
                self.loadTask = nil
            }
            guard self.loadGeneration == gen, !Task.isCancelled else {
                throw CancellationError()
            }
            return models
        } catch {
            if self.loadGeneration == gen, self.loadedModels == nil {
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
