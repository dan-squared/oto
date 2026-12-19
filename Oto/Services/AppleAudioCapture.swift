//
//  AppleAudioCapture.swift
//  Oto
//
//  Created by Daniel Girma on 19/09/2026.
//

import AVFoundation
import Foundation
import Synchronization
import os

/// Real `AudioCaptureServing` over `AVAudioEngine`. Graph lessons adopted
/// from the Yap reference (`AudioCaptureService.swift`, MIT) as Oto-owned
/// code — each one guards a real crash/failure class:
///
/// - Fresh engine per start: a reused engine keeps the last device's format,
///   so `installTap` can receive a mismatched format and throw an
///   uncatchable Objective-C exception. A fresh engine always reads the
///   current device's format.
/// - Degenerate-format guard: mid-switch the node can briefly report 0 Hz /
///   0 channels; installing a tap then throws. Fail fast instead.
/// - Drop-and-rebuild engine on stop: stopping halts rendering but leaves
///   the HAL unit instantiated, holding BT headsets in low-quality
///   call mode. A fresh engine releases the device.
/// - Config-change rebuild with re-entrancy guard; teardown (not a
///   half-running graph) when the new device won't start.
///
/// Tap the input's hardware format; never assume a sample rate. The tap
/// callback only forwards to the injected handler (the relay) — no UI,
/// no logging, no conversion on the realtime thread.
/// Coalesces input-device config flurries (notably Bluetooth SCO link
/// bring-up, which renegotiates in bursts) into at most one rebuild per
/// quiet window. Pure decision function — exhaustively unit-tested; the
/// actor owns timestamps and pending work.
nonisolated struct RebuildDebouncePolicy: Sendable {
    /// Minimum quiet between rebuilds (300 ms trailing coalesce so Bluetooth
    /// or USB config bursts settle without dropping 1.5 s of speech).
    var quietNanoseconds: UInt64 = 300_000_000

    func shouldRebuildNow(now: Date, lastRebuild: Date?) -> Bool {
        guard let lastRebuild else { return true }
        return now.timeIntervalSince(lastRebuild) * 1_000_000_000 >= Double(quietNanoseconds)
    }

    func shouldRebuildNow(
        now: ContinuousClock.Instant,
        lastRebuild: ContinuousClock.Instant?
    ) -> Bool {
        guard let lastRebuild else { return true }
        return lastRebuild.duration(to: now) >= .nanoseconds(Int64(quietNanoseconds))
    }
}

actor AppleAudioCapture: AudioCaptureServing {
    struct EngineError: Error, Sendable {}

    private let bufferHandler: (@Sendable (AVAudioPCMBuffer) -> Void)?
    private let debounce: RebuildDebouncePolicy
    private let log = Logger(subsystem: "app.Oto", category: "audio")

    private var engine: AVAudioEngine?
    private var isRunning = false
    private var configObserver: NSObjectProtocol?
    private var handlingConfigChange = false
    private var lastRebuild: ContinuousClock.Instant?
    private var pendingRebuild: Task<Void, Never>?
    /// Voice-presence signal (silent-skip workstream) + adaptive post-release
    /// tail tracker. Guarded by `Synchronization.Mutex` so the realtime tap
    /// thread never touches actor state or allocates.
    private let sessionPeak = Mutex<(peak: Float, received: Bool, tail: ReleaseTailTracker)>(
        (0, false, ReleaseTailTracker())
    )
    private var rebuildFailureCount = 0

    init(
        bufferHandler: (@Sendable (AVAudioPCMBuffer) -> Void)? = nil,
        debounce: RebuildDebouncePolicy = RebuildDebouncePolicy()
    ) {
        self.bufferHandler = bufferHandler
        self.debounce = debounce
    }

    func start() async throws {
        lastRebuild = nil
        rebuildFailureCount = 0
        resetSessionPeak()
        try restart()
        isRunning = true
    }

    func stop() async {
        teardown()
    }

    func drainReleaseTail() async {
        guard isRunning else { return }
        sessionPeak.withLock { $0.tail.markReleased() }
        let releaseStart = ContinuousClock.now
        while isRunning && !Task.isCancelled {
            let elapsedMs = PerfTrace.ms(releaseStart.duration(to: .now))
            let decision = sessionPeak.withLock { $0.tail.decision(elapsedSinceReleaseMs: elapsedMs) }
            if decision == .stopNow {
                break
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
    }

    func cancel() async {
        teardown()
    }

    func sessionPeakAmplitude() async -> Float {
        sessionPeak.withLock { $0.peak }
    }

    func hasReceivedAudio() async -> Bool {
        sessionPeak.withLock { $0.received }
    }

    /// Realtime-safe peak note (tap thread only touches the `Mutex` + Float).
    /// Stride-4 scan of every channel: ~1k samples per 4096-frame buffer,
    /// microseconds — no conversion, no allocation, no logging. Supports
    /// Float32, Int16, and Int32 in both interleaved and non-interleaved
    /// layouts; unrecognized PCM formats fail open (`1.0`) so valid speech is
    /// never silently skipped.
    nonisolated func noteBufferPeak(_ buffer: AVAudioPCMBuffer) {
        let frames = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        guard frames > 0, channelCount > 0 else { return }
        let isInterleaved = buffer.format.isInterleaved
        var peak: Float = 0

        switch buffer.format.commonFormat {
        case .pcmFormatFloat32:
            guard let channels = buffer.floatChannelData else {
                peak = 1.0
                break
            }
            if isInterleaved {
                let samples = channels[0]
                var f = 0
                while f < frames {
                    let base = f * channelCount
                    for ch in 0..<channelCount {
                        let v = abs(samples[base + ch])
                        if v > peak { peak = v }
                    }
                    f += 4
                }
            } else {
                for ch in 0..<channelCount {
                    let samples = channels[ch]
                    var f = 0
                    while f < frames {
                        let v = abs(samples[f])
                        if v > peak { peak = v }
                        f += 4
                    }
                }
            }

        case .pcmFormatInt16:
            guard let channels = buffer.int16ChannelData else {
                peak = 1.0
                break
            }
            if isInterleaved {
                let samples = channels[0]
                var f = 0
                while f < frames {
                    let base = f * channelCount
                    for ch in 0..<channelCount {
                        // Float-first: abs(Int16.min) overflows; normalized to 0..1.
                        let v = abs(Float(samples[base + ch])) / 32768.0
                        if v > peak { peak = v }
                    }
                    f += 4
                }
            } else {
                for ch in 0..<channelCount {
                    let samples = channels[ch]
                    var f = 0
                    while f < frames {
                        let v = abs(Float(samples[f])) / 32768.0
                        if v > peak { peak = v }
                        f += 4
                    }
                }
            }

        case .pcmFormatInt32:
            guard let channels = buffer.int32ChannelData else {
                peak = 1.0
                break
            }
            if isInterleaved {
                let samples = channels[0]
                var f = 0
                while f < frames {
                    let base = f * channelCount
                    for ch in 0..<channelCount {
                        let v = abs(Float(samples[base + ch])) / 2_147_483_648.0
                        if v > peak { peak = v }
                    }
                    f += 4
                }
            } else {
                for ch in 0..<channelCount {
                    let samples = channels[ch]
                    var f = 0
                    while f < frames {
                        let v = abs(Float(samples[f])) / 2_147_483_648.0
                        if v > peak { peak = v }
                        f += 4
                    }
                }
            }

        default:
            // Fail open for unrecognized PCM formats so valid speech is never
            // silently discarded by silent-skip.
            peak = 1.0
        }

        let sampleRate = buffer.format.sampleRate
        let durationMs = sampleRate > 0
            ? max(1, Int((Double(frames) / sampleRate * 1000.0).rounded()))
            : 20

        sessionPeak.withLock { state in
            state.received = true
            if peak > state.peak { state.peak = peak }
            state.tail.observeBuffer(peak: peak, durationMs: durationMs)
        }
    }

    nonisolated func resetSessionPeak() {
        sessionPeak.withLock { state in
            state.peak = 0
            state.received = false
            state.tail.reset()
        }
    }

    // MARK: - Private

    private func restart() throws {
        // A leftover observer would stack listeners that race to rebuild.
        removeConfigObserver()
        if let old = engine {
            old.stop()
            old.inputNode.removeTap(onBus: 0)
            engine = nil
        }
        let fresh = AVAudioEngine()
        engine = fresh

        // Observer FIRST: if installTap/start fails transiently, the retry
        // scheduling in rebuildForDeviceChange re-adds it below, but a
        // config change during THIS attempt stays observed either way.
        addConfigObserver()
        do {
            try installTap(on: fresh)
        } catch {
            removeConfigObserver()
            engine = nil
            throw error
        }

        fresh.prepare()
        do {
            try fresh.start()
        } catch {
            // Never leave observer or tap behind a non-running engine.
            removeConfigObserver()
            fresh.inputNode.removeTap(onBus: 0)
            engine = nil
            throw error
        }
    }

    private func teardown() {
        pendingRebuild?.cancel()
        pendingRebuild = nil
        lastRebuild = nil
        removeConfigObserver()
        if let existing = engine {
            if isRunning {
                existing.inputNode.removeTap(onBus: 0)
                existing.stop()
            }
            engine = nil
        }
        isRunning = false
    }

    /// Degenerate-node predicate: a formatless input (device gone) must
    /// throw before `installTap`, never reach it. Pure — unit-tested.
    nonisolated static func tapFormatUsable(_ format: AVAudioFormat) -> Bool {
        format.sampleRate > 0 && format.channelCount > 0
    }

    private func installTap(on engine: AVAudioEngine) throws {
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        let format = input.outputFormat(forBus: 0)

        guard Self.tapFormatUsable(format) else {
            throw EngineError()
        }

        // Capture the handler (not self): the tap closure runs on the
        // realtime thread and must not touch actor state.
        // format: nil — the tap uses the node's LIVE format. Passing our
        // just-read format risks crashing on a flapping device where the read
        // is stale by install time and installTap raises an uncatchable
        // NSException on mismatch. Nil has zero behavioral delta when
        // stable (it IS the hardware format); the downstream converter
        // adapts arbitrary input by design.
        // Throwing installAudioTap: the block receives a Sendable read-only
        // struct, bridged to an owned buffer via init(copying:). One small
        // copy per block; the relay owns it from here, and the realtime thread
        // never touches it again.
        let handler = bufferHandler
        // bufferSize 4096: power-of-2 inside the documented [100, 400] ms
        // request range for the BT rate (256 ms @16 kHz; 85 ms @48 kHz).
        try input.installAudioTap(onBus: 0, bufferSize: 4096, format: nil) { [weak self] readOnly, _ in
            let owned = AVAudioPCMBuffer(copying: readOnly)
            // Peak/tail FIRST: downstream delivery can synchronously reach
            // drainReleaseTail decisions that must already include this
            // buffer's peak (silent-skip + tail tracker read it).
            self?.noteBufferPeak(owned)
            handler?(owned)
        }
    }

    private func addConfigObserver() {
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            Task { await self?.handleConfigurationChange() }
        }
    }

    private func removeConfigObserver() {
        guard let configObserver else { return }
        NotificationCenter.default.removeObserver(configObserver)
        self.configObserver = nil
    }

    /// Default input reconfigured (device unplugged/switched): rebuild on a
    /// fresh engine so recording continues without inheriting the old
    /// device's format. Delivered on the main queue.
    ///
    /// Flurries (Bluetooth SCO bring-up renegotiates in bursts) coalesce:
    /// at most one rebuild per quiet window, scheduled after the link
    /// settles — tearing down on every flutter is how gaps multiply.
    private func handleConfigurationChange() {
        // Rebuilding can itself emit another change; never re-enter, and
        // ignore changes once stopped.
        guard isRunning, !handlingConfigChange else { return }
        if debounce.shouldRebuildNow(now: ContinuousClock.now, lastRebuild: lastRebuild) {
            pendingRebuild?.cancel()
            pendingRebuild = nil
            rebuildForDeviceChange()
        } else {
            // Inside the window: collapse into one scheduled rebuild after
            // quiet. A newer change re-arms the timer (never stacks).
            pendingRebuild?.cancel()
            let quiet = debounce.quietNanoseconds
            pendingRebuild = Task { [weak self] in
                try? await Task.sleep(for: .nanoseconds(Int64(quiet)))
                guard !Task.isCancelled else { return }
                await self?.rebuildForDeviceChange()
            }
        }
    }

    /// Single rebuild path for device changes (immediate and scheduled).
    /// Re-guards: a stop racing the timer must not resurrect the engine.
    private func rebuildForDeviceChange() {
        pendingRebuild = nil
        guard isRunning, !handlingConfigChange else { return }
        handlingConfigChange = true
        defer { handlingConfigChange = false }
        lastRebuild = ContinuousClock.now

        do {
            try restart()
            rebuildFailureCount = 0
            if let format = engine?.inputNode.outputFormat(forBus: 0) {
                log.info("audio rebuilt after device change rate=\(Int(format.sampleRate), privacy: .public) ch=\(format.channelCount, privacy: .public)")
            }
        } catch {
            rebuildFailureCount += 1
            if rebuildFailureCount == 1 {
                // Transient device-switch error (e.g. Bluetooth SCO bring-up
                // reporting 0 Hz): keep the observer alive and retry once after
                // the quiet window instead of abandoning the session.
                // restart() removed the observer on its way out — re-add it
                // so changes during the retry window are still observed.
                addConfigObserver()
                log.info("audio rebuild transient failure; scheduling retry after quiet window")
                let quiet = debounce.quietNanoseconds
                pendingRebuild?.cancel()
                pendingRebuild = Task { [weak self] in
                    try? await Task.sleep(for: .nanoseconds(Int64(quiet)))
                    guard !Task.isCancelled else { return }
                    await self?.rebuildForDeviceChange()
                }
                return
            }
            // The new device won't start after retry: tear down and drop the
            // engine so the HAL input unit is released cleanly.
            log.error("audio engine could not restart after device change")
            removeConfigObserver()
            if let existing = engine {
                existing.inputNode.removeTap(onBus: 0)
                existing.stop()
                engine = nil
            }
            isRunning = false
        }
    }
}
