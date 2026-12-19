//
//  AppleSpeechService.swift
//  Oto
//
//  Created by Daniel Girma on 19/09/2026.
//

import AVFoundation
import Foundation
import Speech
import Synchronization
import os

/// Runtime failures from the live speech path. `prepare()` throws
/// `SpeechReadiness` (never downloads); `finish()` may throw this.
enum SpeechSessionError: Error, Sendable {
    case excessiveAudioLoss(dropped: Int)
    case engineFailure(String)
    /// Zero buffers reached the feeder all session (dead/zombie mic):
    /// fail loud instead of completing empty (bt-sco-flap.md).
    case noAudioCaptured
}

extension SpeechSessionError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .excessiveAudioLoss(let dropped):
            return "Too much audio was lost (\(dropped) buffers dropped)."
        case .engineFailure(let detail):
            return "Speech engine failed (\(detail))."
        case .noAudioCaptured:
            return "No audio reached the microphone."
        }
    }
}

/// Realtime feeder: the ONLY object the audio thread touches. Converter +
/// continuation live behind one `Synchronization.Mutex`; session state stays
/// on the actor. `feed` drops (never blocks) when no session is configured.
nonisolated final class AudioFeedBox: Sendable {
    private struct State {
        var continuation: AsyncStream<AnalyzerInput>.Continuation?
        var format: AVAudioFormat?
        var conversionFailures = 0
        let converter = BufferConverter()
    }

    private struct BufferBox: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
    }

    private let state = Mutex(State())

    init() {}

    func createStream() -> AsyncStream<AnalyzerInput> {
        state.withLock { s in
            s.converter.reset()
            let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
            s.continuation = continuation
            s.conversionFailures = 0
            return stream
        }
    }

    func configure(format: AVAudioFormat) {
        state.withLock { s in
            s.format = format
        }
    }

    func feed(_ buffer: AVAudioPCMBuffer) {
        let boxed = BufferBox(buffer: buffer)
        let deliverable: (AsyncStream<AnalyzerInput>.Continuation, AnalyzerInput)? = state.withLock { s in
            guard let continuation = s.continuation, let format = s.format else {
                return nil
            }
            let converted: AVAudioPCMBuffer
            do {
                converted = try s.converter.convertBuffer(boxed.buffer, to: format)
            } catch {
                // Counted, never logged per-buffer (realtime thread): surfaced
                // once per session at finish (bt-sco-flap.md). Silence with a
                // number beats silence with a shrug.
                s.conversionFailures += 1
                return nil
            }
            guard converted.frameLength > 0 else { return nil }
            return (continuation, AnalyzerInput(buffer: converted))
        }
        if let (continuation, input) = deliverable {
            continuation.yield(input)
        }
    }

    func conversionFailureCount() -> Int {
        state.withLock { $0.conversionFailures }
    }

    func finishInput() {
        let pending: (AsyncStream<AnalyzerInput>.Continuation, AnalyzerInput?)? = state.withLock { s in
            guard let continuation = s.continuation else {
                s.format = nil
                s.converter.reset()
                return nil
            }
            var trailing: AnalyzerInput?
            if let format = s.format,
               let flushed = try? s.converter.flush(to: format),
               flushed.frameLength > 0
            {
                trailing = AnalyzerInput(buffer: flushed)
            }
            s.continuation = nil
            s.format = nil
            s.converter.reset()
            return (continuation, trailing)
        }
        if let (continuation, trailing) = pending {
            if let trailing {
                continuation.yield(trailing)
            }
            continuation.finish()
        }
    }
}

/// Real `SpeechServing` over `SpeechAnalyzer` + `SpeechTranscriber`
/// (fixed module choice per build, 07 §3.3 — not selectable, no fallback).
/// Short-lived analyzer per session, released at every terminal path
/// (07 §3.2). Session ordering follows 07 §4.3 tactics 5–9 and the
/// Yap-proven finish sequence; the download-during-dictation behavior is
/// deliberately NOT adopted (locked Oto rule).
/// Short-TTL cache for the press-path probes (installed locales, asset
/// status, best audio format) keyed by resolved locale + streaming mode.
/// These change at human speed (language download/delete in Settings); the
/// TTL bounds staleness, and a stale miss still fails honestly downstream
/// (`prepareToAnalyze` throws) rather than completing empty. Lock-boxed
/// (AudioFeedBox precedent); the format is stored BY PARAMETERS because
/// AVAudioFormat is non-Sendable — PCM formats reconstruct exactly from
/// commonFormat + sampleRate + channels + interleaved.
nonisolated final class SpeechProbeCache: Sendable {
    /// Sendable mirror of the (non-Sendable) AssetInventory.Status cases the
    /// readiness mapper distinguishes; unknown future cases collapse to
    /// `.unsupported`, matching the mapper's `@unknown default`.
    enum StatusKind: Sendable {
        case downloading, installed, supported, unsupported

        init(_ status: AssetInventory.Status) {
            switch status {
            case .downloading: self = .downloading
            case .installed: self = .installed
            case .supported: self = .supported
            case .unsupported: self = .unsupported
            @unknown default: self = .unsupported
            }
        }

        var assetInventoryStatus: AssetInventory.Status {
            switch self {
            case .downloading: .downloading
            case .installed: .installed
            case .supported: .supported
            case .unsupported: .unsupported
            }
        }
    }

    struct Entry: Sendable {
        var resolved: Locale
        var streamingActive: Bool
        var installed: [Locale]
        var statusKind: StatusKind
        var formatSampleRate: Double
        var formatChannels: AVAudioChannelCount
        var formatCommon: AVAudioCommonFormat
        var formatInterleaved: Bool
        var takenAt: ContinuousClock.Instant

        var format: AVAudioFormat? {
            AVAudioFormat(
                commonFormat: formatCommon, sampleRate: formatSampleRate,
                channels: formatChannels, interleaved: formatInterleaved)
        }
    }

    static let lifetime: Duration = .seconds(120)

    private struct ObserverBox: @unchecked Sendable {
        let token: NSObjectProtocol
    }

    private let notificationCenter: NotificationCenter
    private let slot = Mutex<Entry?>(nil)
    private let observer = Mutex<ObserverBox?>(nil)

    init(notificationCenter: NotificationCenter = .default) {
        self.notificationCenter = notificationCenter
        let box = ObserverBox(token: notificationCenter.addObserver(
            forName: .otoSpeechLocaleInvalidated,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.invalidate()
        })
        observer.withLock { $0 = box }
    }

    deinit {
        if let box = observer.withLock({ let b = $0; $0 = nil; return b }) {
            notificationCenter.removeObserver(box.token)
        }
    }

    func entry(resolved: Locale, streamingActive: Bool) -> Entry? {
        slot.withLock { entry in
            guard let entry, entry.resolved == resolved,
                  entry.streamingActive == streamingActive,
                  entry.takenAt.duration(to: .now) <= Self.lifetime
            else { return nil }
            return entry
        }
    }

    func store(_ entry: Entry) {
        slot.withLock { $0 = entry }
    }

    func invalidate() {
        slot.withLock { $0 = nil }
    }
}

actor AppleSpeechService: SpeechServing {
    /// Display-only live partials (structured updates only — the legacy
    /// String `onPartial` was never wired by any caller and double-emitted
    /// alongside every update, so it is gone). Finals remain the only path
    /// to insertion, history, and recovery.
    private var partialUpdateHandler: (@Sendable (SpeechPartialUpdate) -> Void)?
    private let streamingEnabledProvider: @Sendable () -> Bool

    private let relay: AudioBufferRelay
    private let feedBox = AudioFeedBox()
    private let log = Logger(subsystem: "app.Oto", category: "speech")

    private var transcriber: SpeechTranscriber?
    private var analyzer: SpeechAnalyzer?
    private var resultTask: Task<Void, Never>?
    private var finalizedText = ""
    private var contextualTerms: [String] = []
    private var sessionGeneration: UInt64 = 0

    /// Short-TTL probe cache box (see SpeechProbeCache below): (installed,
    /// status, bestFormat) for one resolved locale + streaming config.
    private let probeCache = SpeechProbeCache()

    init(
        relay: AudioBufferRelay,
        streamingEnabledProvider: @escaping @Sendable () -> Bool = { LiveStreamingSettings.isEnabled() }
    ) {
        self.relay = relay
        self.streamingEnabledProvider = streamingEnabledProvider
    }

    func setContextualStrings(_ terms: [String]) async {
        contextualTerms = terms
    }

    func setPartialHandler(_ handler: (@Sendable (SpeechPartialUpdate) -> Void)?) async {
        partialUpdateHandler = handler
    }

    /// Resolve locale → verify assets → build session. Inspects readiness
    /// ONLY: anything but ready throws a specific `SpeechReadiness` with a
    /// recovery message. This method never downloads.
    func prepare() async throws {
        // Defensively tear down any stale active session so a leaked analyzer
        // or relay sink can never corrupt a new dictation.
        if analyzer != nil || transcriber != nil || resultTask != nil {
            await cancel()
        }
        sessionGeneration &+= 1
        let gen = sessionGeneration

        var prepared = false
        defer {
            if !prepared, sessionGeneration == gen {
                relay.reset()
            }
        }

        // Microphone access is gated by DictationCoordinator before prepare()
        // runs, so no duplicate TCC check is needed here.
        guard SpeechTranscriber.isAvailable else {
            throw SpeechReadiness.unsupportedLocale
        }

        // 2. Resolve the effective dictation locale (explicit preference or
        // system) against what Apple supports. P3: flag-gated snapshot (zero
        // awaits on hit); the requery path reads per session, so a language
        // change without relaunch still dictates (audit N3 — the snapshot
        // invalidates on locale change, Settings prepare, and age cap, so the
        // guarantee survives the cache).
        let tLocale = PerfTrace.begin(.localeResolve)
        let requestedLocale = SpeechLocalePreference.effectiveLocale()
        let resolved: Locale
        var pendingSnapshotSupported: [Locale]?
        if LocaleCacheExperiment.current().enabled,
           case .use(let cached) = LocaleSnapshotCache.shared.resolve(current: requestedLocale)
        {
            resolved = cached
        } else {
            let supported = await SpeechTranscriber.supportedLocales
            guard let match = SpeechLocaleMatching.bestMatch(for: requestedLocale, in: supported) else {
                PerfTrace.end(.localeResolve, tLocale)
                throw SpeechReadiness.unsupportedLocale
            }
            resolved = match
            pendingSnapshotSupported = supported
        }
        PerfTrace.end(.localeResolve, tLocale)

        // 3. Readiness inspection — probe module for the status call.
        // Enable volatile + fast results (Apple's `progressiveTranscription`
        // preset) whenever live streaming is active so words stream at speaking
        // cadence (~100 ms) and give the display stabilizer rapid consensus.
        let streamingActive = partialUpdateHandler != nil && streamingEnabledProvider()
        let reportingOptions: Set<SpeechTranscriber.ReportingOption> = streamingActive
            ? [.volatileResults, .fastResults]
            : []
        let transcriber = SpeechTranscriber(
            locale: resolved,
            transcriptionOptions: [],
            reportingOptions: reportingOptions,
            attributeOptions: []
        )
        let tProbe = PerfTrace.begin(.assetProbe)
        let cacheHit = probeCache.entry(resolved: resolved, streamingActive: streamingActive)
        let installed: [Locale]
        let status: AssetInventory.Status
        if let cacheHit {
            installed = cacheHit.installed
            status = cacheHit.statusKind.assetInventoryStatus
        } else {
            async let installedProbe = SpeechTranscriber.installedLocales
            async let statusProbe = AssetInventory.status(forModules: [transcriber])
            (installed, status) = await (installedProbe, statusProbe)
        }
        let readiness = SpeechReadinessMapper.map(
            microphoneGranted: true,
            resolvedLocale: resolved,
            installedLocales: installed,
            assetStatus: status
        )
        PerfTrace.end(.assetProbe, tProbe)
        // P3: refresh the snapshot from the values just read (requery path
        // only — a cache hit already resolved from these). Stored even when
        // readiness is not ready: the snapshot reflects system state, and
        // the next press re-probes, so the honest failure recurs; a
        // successful Settings prepare invalidates anyway.
        if let supported = pendingSnapshotSupported {
            LocaleSnapshotCache.shared.store(supported: supported, installed: installed)
        }
        guard readiness == .ready else { throw readiness }
        guard sessionGeneration == gen else { throw CancellationError() }

        // 4. Build the single-analyzer session with lingering model retention
        // and user-initiated priority for responsive consecutive dictations.
        let tWarm = PerfTrace.begin(.engineWarm)
        let options = SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .lingering)
        let analyzer = SpeechAnalyzer(modules: [transcriber], options: options)
        let terms = contextualTerms
        let logRef = log
        async let contextSetup: Void = {
            guard !terms.isEmpty else { return }
            let context = AnalysisContext()
            context.contextualStrings[.general] = terms
            do {
                try await analyzer.setContext(context)
            } catch {
                logRef.notice("failed to set contextual strings: \(error.localizedDescription, privacy: .public)")
            }
        }()
        let format: AVAudioFormat?
        if let cacheHit {
            format = cacheHit.format
        } else {
            format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
        }
        guard let format else {
            if cacheHit != nil { probeCache.invalidate() }
            await contextSetup
            PerfTrace.end(.engineWarm, tWarm)
            throw SpeechSessionError.engineFailure("no compatible audio format")
        }
        await contextSetup
        do {
            try await analyzer.prepareToAnalyze(in: format)
        } catch {
            if cacheHit != nil { probeCache.invalidate() }
            PerfTrace.end(.engineWarm, tWarm)
            throw SpeechSessionError.engineFailure(error.localizedDescription)
        }
        guard sessionGeneration == gen else {
            PerfTrace.end(.engineWarm, tWarm)
            throw CancellationError()
        }
        if cacheHit == nil {
            probeCache.store(SpeechProbeCache.Entry(
                resolved: resolved, streamingActive: streamingActive,
                installed: installed, statusKind: SpeechProbeCache.StatusKind(status),
                formatSampleRate: format.sampleRate,
                formatChannels: format.channelCount,
                formatCommon: format.commonFormat,
                formatInterleaved: format.isInterleaved,
                takenAt: .now))
        }

        let stream = feedBox.createStream()
        feedBox.configure(format: format)
        self.transcriber = transcriber
        self.analyzer = analyzer
        finalizedText = ""

        resultTask = Task { [weak self] in
            await self?.consumeResults(for: transcriber)
        }

        do {
            try await analyzer.start(inputSequence: stream)
        } catch {
            PerfTrace.end(.engineWarm, tWarm)
            if sessionGeneration == gen {
                feedBox.finishInput()
                await analyzer.cancelAndFinishNow()
                let task = resultTask
                resultTask = nil
                task?.cancel()
                await task?.value
                teardown()
            } else {
                await analyzer.cancelAndFinishNow()
            }
            throw SpeechSessionError.engineFailure(error.localizedDescription)
        }
        guard sessionGeneration == gen else {
            PerfTrace.end(.engineWarm, tWarm)
            await analyzer.cancelAndFinishNow()
            throw CancellationError()
        }

        // Attach AFTER the stream exists: pre-attach audio buffered in the
        // relay flushes here in order (capture-first, no lost first words).
        let feedBox = self.feedBox
        relay.attach { buffer in feedBox.feed(buffer) }
        prepared = true
        PerfTrace.end(.engineWarm, tWarm)
        log.info("speech prepared")
    }

    /// Close input → flush trailing frames → finalize through end of input →
    /// drain all final results → release. Then the drop counter decides: past
    /// threshold the transcript is untrustworthy and this throws instead.
    func finish() async throws -> String {
        let gen = sessionGeneration
        feedBox.finishInput()
        let task = resultTask
        let tFinal = PerfTrace.begin(.finalizeAwait)
        do {
            try await analyzer?.finalizeAndFinishThroughEndOfInput()
            PerfTrace.end(.finalizeAwait, tFinal)
            // Await natural completion of `consumeResults` so every final
            // result emitted during finalization drains into `finalizedText`.
            await task?.value
        } catch {
            PerfTrace.end(.finalizeAwait, tFinal)
            // Non-fatal by itself (Yap-proven): finals collected so far
            // still count; cancel and await the consumer before teardown.
            log.error("finalize failed, keeping collected finals")
            task?.cancel()
            await task?.value
        }
        // If cancel() or a newer prepare() superseded this session while
        // finalization was awaiting, do not clobber the newer session's state.
        guard sessionGeneration == gen else {
            throw CancellationError()
        }
        resultTask = nil

        let text = finalizedText
        let dropped = relay.droppedBufferCount()
        let delivered = relay.deliveredBufferCount()
        let convFail = feedBox.conversionFailureCount()
        teardown()
        log.info("speech finished delivered=\(delivered, privacy: .public) dropped=\(dropped, privacy: .public) convFail=\(convFail, privacy: .public) chars=\(text.count, privacy: .public)")

        // Dead/zombie mic: zero buffers all session. Fail loud with an
        // honest reason instead of completing empty (bt-sco-flap.md).
        if delivered == 0 {
            throw SpeechSessionError.noAudioCaptured
        }
        // Conversion failures are lost audio too (see CohereSpeechService):
        // without this, total conversion failure completes as empty success
        // (including short sessions where delivered <= maximumDroppedBeforeFailure).
        let lostTotal = dropped + convFail
        if lostTotal > AudioBufferRelay.maximumDroppedBeforeFailure
            || (delivered > 0 && convFail >= delivered)
        {
            throw SpeechSessionError.excessiveAudioLoss(dropped: lostTotal)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Serialized teardown: stop delivery, end analysis now, release refs.
    /// Never runs concurrently with finalization (coordinator guarantees
    /// finish/cancel mutual exclusion).
    func cancel() async {
        sessionGeneration &+= 1
        feedBox.finishInput()
        await analyzer?.cancelAndFinishNow()
        let task = resultTask
        resultTask = nil
        task?.cancel()
        await task?.value
        teardown()
        log.info("speech cancelled")
    }

    // MARK: - Private

    private func consumeResults(for transcriber: SpeechTranscriber) async {
        var lastVolatileText = ""
        do {
            for try await result in transcriber.results {
                guard !Task.isCancelled, self.transcriber === transcriber else { break }
                let text = String(result.text.characters)
                if result.isFinal {
                    finalizedText += text
                    let remainingVolatile = Self.remainingVolatileSuffix(
                        previousVolatile: lastVolatileText,
                        finalizedChunk: text
                    )
                    lastVolatileText = remainingVolatile
                    partialUpdateHandler?(SpeechPartialUpdate(
                        committedText: finalizedText,
                        volatileText: remainingVolatile
                    ))
                } else {
                    lastVolatileText = text
                    partialUpdateHandler?(SpeechPartialUpdate(
                        committedText: finalizedText,
                        volatileText: text
                    ))
                }
            }
        } catch {
            // Stream ended or task cancelled — teardown owns the outcome.
        }
    }

    /// When `SpeechTranscriber` finalizes an earlier time range while the user
    /// is mid-sentence, preserves any trailing unfinalized words from the prior
    /// volatile hypothesis instead of emitting `volatileText: ""` (which would
    /// briefly blink those words off screen until the next volatile result).
    nonisolated static func remainingVolatileSuffix(
        previousVolatile: String,
        finalizedChunk: String
    ) -> String {
        let prevTrimmed = previousVolatile.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prevTrimmed.isEmpty else { return "" }
        let finTrimmed = finalizedChunk.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !finTrimmed.isEmpty else { return prevTrimmed }

        let prevWords = prevTrimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        let finWords = finTrimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        guard prevWords.count > finWords.count else { return "" }

        // Exact normalized word-prefix match (handles punctuation/casing edits on finalization).
        var allMatch = true
        for i in 0..<finWords.count {
            if !LiveTranscriptStabilizer.wordsMatch(prevWords[i], finWords[i]) {
                allMatch = false
                break
            }
        }
        if allMatch {
            return prevWords.dropFirst(finWords.count).joined(separator: " ")
        }

        // Tolerance for a single mid-prefix word revision when the final word
        // of the finalized chunk aligns near the expected boundary.
        if finWords.count >= 2, let finLast = finWords.last {
            let searchStart = max(0, finWords.count - 2)
            let searchEnd = min(prevWords.count - 1, finWords.count)
            for idx in searchStart...searchEnd where LiveTranscriptStabilizer.wordsMatch(prevWords[idx], finLast) {
                let tailStart = idx + 1
                if tailStart < prevWords.count {
                    return prevWords.dropFirst(tailStart).joined(separator: " ")
                }
                return ""
            }
        }
        return ""
    }

    private func teardown() {
        relay.reset()
        transcriber = nil
        analyzer = nil
        finalizedText = ""
    }
}
