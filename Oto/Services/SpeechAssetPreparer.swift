//
//  SpeechAssetPreparer.swift
//  Oto
//
//  Created by Daniel Girma on 19/09/2026.
//

import Foundation
import Network
import Speech
import Synchronization
import os

nonisolated private final class ProgressThrottle: Sendable {
    private let state = Mutex<(lastValue: Double?, lastEmit: ContinuousClock.Instant?)>((nil, nil))

    func shouldEmit(_ value: Double?) -> Bool {
        let now = ContinuousClock.now
        return state.withLock { s in
            if s.lastEmit == nil {
                s = (value, now)
                return true
            }
            if let v = value, v >= 1.0, s.lastValue != v {
                s = (v, now)
                return true
            }
            if (value == nil) != (s.lastValue == nil) {
                s = (value, now)
                return true
            }
            if let v = value, let prev = s.lastValue, abs(v - prev) >= 0.01 {
                s = (v, now)
                return true
            }
            if let last = s.lastEmit, last.duration(to: now) >= .milliseconds(100) {
                s = (value, now)
                return true
            }
            return false
        }
    }
}

/// Snapshot of the current network path for speech asset downloads.
nonisolated enum NetworkPathCondition: Equatable, Sendable {
    case online
    case constrained
    case offline
}

/// Outcome of explicit offline-speech asset preparation.
nonisolated enum PrepareOutcome: Equatable, Sendable {
    case prepared(String)
    case alreadyPrepared(String)
    case cancelled
    case failed(String)

    var summary: String {
        switch self {
        case .prepared(let tag):
            "Prepared (\(tag))."
        case .alreadyPrepared(let tag):
            "Already prepared (\(tag))."
        case .cancelled:
            "Preparation cancelled."
        case .failed(let message):
            message
        }
    }
}

/// Explicit offline-speech preparation for Settings use. This is the ONLY caller of `downloadAndInstall()`
/// in the codebase — enforce with the `downloadAndInstall` grep gate.
/// The shortcut/dictation path (`AppleSpeechService.prepare()`) inspects
/// readiness only and never downloads.
nonisolated struct SpeechAssetPreparer: Sendable {
    private let log = Logger(subsystem: "app.Oto", category: "assets")
    private let permissions = PermissionsManager()

    /// Combined read-only inspection returning supported/installed locales plus
    /// the resolved locale and readiness state in one `SpeechTranscriber` probe.
    func inspect(
        locale: Locale = SpeechLocalePreference.effectiveLocale()
    ) async -> (supported: [Locale], installed: [Locale], resolved: Locale?, readiness: SpeechReadiness) {
        let micGranted: Bool
        if case .granted = permissions.microphoneStatus() {
            micGranted = true
        } else {
            micGranted = false
        }
        guard SpeechTranscriber.isAvailable else {
            return ([], [], nil, micGranted ? .unsupportedLocale : .microphoneDenied)
        }
        async let supportedProbe = SpeechTranscriber.supportedLocales
        async let installedProbe = SpeechTranscriber.installedLocales
        let (supported, installed) = await (supportedProbe, installedProbe)
        guard let resolved = SpeechLocaleMatching.bestMatch(for: locale, in: supported) else {
            return (supported, installed, nil, micGranted ? .unsupportedLocale : .microphoneDenied)
        }
        let probe = SpeechTranscriber(
            locale: resolved,
            transcriptionOptions: [],
            reportingOptions: [],
            attributeOptions: []
        )
        let assetStatus = await AssetInventory.status(forModules: [probe])
        let readiness = SpeechReadinessMapper.map(
            microphoneGranted: micGranted,
            resolvedLocale: resolved,
            installedLocales: installed,
            assetStatus: assetStatus
        )
        return (supported, installed, resolved, readiness)
    }

    /// Readiness inspection for the Settings status row. Mirrors the
    /// inspection half of `AppleSpeechService.prepare()` (same mapper, same
    /// order) without building a session and WITHOUT prompting: the mic
    /// check reads current permission only — a status row must never
    /// trigger a system prompt. No download (grep gate holds). The live
    /// Apple calls make this device-verified; the mapping itself is
    /// unit-tested via `SpeechReadinessMapper`.
    func status(locale: Locale = SpeechLocalePreference.effectiveLocale()) async -> (resolved: Locale?, readiness: SpeechReadiness) {
        let result = await inspect(locale: locale)
        return (result.resolved, result.readiness)
    }

    /// Prepare the effective dictation locale (selected preference or system).
    /// Returns a human-readable summary for the Settings prepare row.
    func prepareDefault(
        onProgress: (@Sendable (Double?) -> Void)? = nil
    ) async -> String {
        await prepare(locale: SpeechLocalePreference.effectiveLocale(), onProgress: onProgress)
    }

    /// Prepare the effective dictation locale and return a typed outcome so
    /// callers can distinguish user cancellation from failure.
    func prepareDefaultWithOutcome(
        onProgress: (@Sendable (Double?) -> Void)? = nil
    ) async -> PrepareOutcome {
        await prepareWithOutcome(locale: SpeechLocalePreference.effectiveLocale(), onProgress: onProgress)
    }

    /// Read-only inspection of Apple Speech's supported and currently installed
    /// locales for the Settings language picker. Never downloads.
    func availableLocales() async -> (supported: [Locale], installed: [Locale]) {
        guard SpeechTranscriber.isAvailable else {
            return ([], [])
        }
        async let supportedProbe = SpeechTranscriber.supportedLocales
        async let installedProbe = SpeechTranscriber.installedLocales
        let supported = await supportedProbe
        let installed = await installedProbe
        return (supported: supported, installed: installed)
    }

    func prepare(
        locale: Locale,
        onProgress: (@Sendable (Double?) -> Void)? = nil
    ) async -> String {
        await prepareWithOutcome(locale: locale, onProgress: onProgress).summary
    }

    func prepareWithOutcome(
        locale: Locale,
        networkCondition: NetworkPathCondition? = nil,
        onProgress: (@Sendable (Double?) -> Void)? = nil
    ) async -> PrepareOutcome {
        guard SpeechTranscriber.isAvailable else {
            return .failed("Unsupported language — unavailable offline.")
        }
        let supported = await SpeechTranscriber.supportedLocales
        guard let resolved = SpeechLocaleMatching.bestMatch(for: locale, in: supported) else {
            return .failed("Unsupported language — unavailable offline.")
        }
        let tag = resolved.identifier(.bcp47)

        let probe = SpeechTranscriber(
            locale: resolved,
            transcriptionOptions: [],
            reportingOptions: [],
            attributeOptions: []
        )
        async let installedProbe = SpeechTranscriber.installedLocales
        async let statusProbe = AssetInventory.status(forModules: [probe])
        let (installedLocales, assetStatus) = await (installedProbe, statusProbe)
        let installed = Set(installedLocales.map { $0.identifier(.bcp47) })
        if installed.contains(tag) && assetStatus == .installed {
            do {
                try await reserveLocale(resolved)
            } catch {
                log.error("reserve failed after installed check")
                return .failed("Installed but could not be reserved: \(error.localizedDescription)")
            }
            log.info("already prepared")
            return .alreadyPrepared(tag)
        }

        do {
            try Task.checkCancellation()
            let resolvedNetwork: NetworkPathCondition
            if let networkCondition {
                resolvedNetwork = networkCondition
            } else {
                resolvedNetwork = await currentNetworkCondition()
            }
            if resolvedNetwork == .offline {
                return .failed("No internet connection — connect to download this language.")
            }
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [probe]) {
                var observation: NSKeyValueObservation?
                if let onProgress {
                    let throttle = ProgressThrottle()
                    let reportProgress: @Sendable (Progress) -> Void = { progress in
                        guard !progress.isCancelled else { return }
                        let value: Double? = (progress.isIndeterminate || progress.fractionCompleted <= 0)
                            ? nil
                            : min(1, max(0, progress.fractionCompleted))
                        if throttle.shouldEmit(value) {
                            onProgress(value)
                        }
                    }
                    observation = request.progress.observe(\.fractionCompleted, options: [.initial, .new]) { progress, _ in
                        reportProgress(progress)
                    }
                }
                defer { observation?.invalidate() }

                try await withTaskCancellationHandler {
                    try await request.downloadAndInstall()
                } onCancel: {
                    request.progress.cancel()
                }
            }
            try Task.checkCancellation()
            try await reserveLocale(resolved)
            log.info("prepared language assets")
            return .prepared(tag)
        } catch is CancellationError {
            return .cancelled
        } catch {
            let nsError = error as NSError
            if Task.isCancelled
                || (nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError)
            {
                return .cancelled
            }
            log.error("preparation failed")
            return .failed("Preparation failed: \(error.localizedDescription)")
        }
    }

    /// One-shot inspection of the active network path so Settings can explain
    /// offline or Low Data Mode stalls honestly. Falls back to `.online` after
    /// 500 ms so it can never block or falsely refuse a download.
    func currentNetworkCondition() async -> NetworkPathCondition {
        if Task.isCancelled { return .online }
        let monitor = NWPathMonitor()
        let queue = DispatchQueue(label: "app.Oto.network-path-probe")
        let settled = OSAllocatedUnfairLock(initialState: false)
        let continuationSlot = OSAllocatedUnfairLock<CheckedContinuation<NetworkPathCondition, Never>?>(initialState: nil)

        @Sendable func finish(_ condition: NetworkPathCondition) {
            let continuation: CheckedContinuation<NetworkPathCondition, Never>? = settled.withLock { done in
                guard !done else { return nil }
                done = true
                return continuationSlot.withLock { slot in
                    let cont = slot
                    slot = nil
                    return cont
                }
            }
            monitor.cancel()
            continuation?.resume(returning: condition)
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let shouldStart = settled.withLock { done -> Bool in
                    guard !done else { return false }
                    continuationSlot.withLock { $0 = continuation }
                    return true
                }
                guard shouldStart else {
                    continuation.resume(returning: .online)
                    return
                }
                monitor.pathUpdateHandler = { path in
                    if path.status != .satisfied {
                        finish(.offline)
                    } else if path.isConstrained {
                        finish(.constrained)
                    } else {
                        finish(.online)
                    }
                }
                monitor.start(queue: queue)
                queue.asyncAfter(deadline: .now() + .milliseconds(500)) {
                    finish(.online)
                }
            }
        } onCancel: {
            finish(.online)
        }
    }

    /// Reserves `locale` in `AssetInventory`, evicting excess previously
    /// reserved locales if `AssetInventory.maximumReservedLocales` is reached.
    private func reserveLocale(_ locale: Locale) async throws {
        let tag = locale.identifier(.bcp47)
        let reserved = await AssetInventory.reservedLocales
        if reserved.contains(where: { $0.identifier(.bcp47) == tag }) {
            return
        }
        let maxReserved = AssetInventory.maximumReservedLocales
        if maxReserved > 0, reserved.count >= maxReserved {
            let excess = reserved.count - maxReserved + 1
            for candidate in reserved.prefix(excess) {
                _ = await AssetInventory.release(reservedLocale: candidate)
            }
        }
        _ = try await AssetInventory.reserve(locale: locale)
    }
}
