//
//  MediaDuck.swift
//  Oto
//
//  Phase 7 (behind the sandbox spike, GREEN 2026-09-22): mute media
//  output while dictating so speaker bleed cannot ruin transcripts,
//  then restore the exact prior volume on every terminal path.
//  (Spike-era notes below predate the unsandboxing — kept as history:
//  the API choice stands either way; the sandbox verdict is moot now.)
//
//  API choice (spike-mandated): AudioObjectGet/SetPropertyData from
//  CoreAudio — current. AudioHardwareService* is API_DEPRECATED("no
//  longer supported", macos(10.5, 10.11)) and must not back new code,
//  even though it still works at runtime. The 'vmvc' selector constant
//  itself is current (only the ancient VirtualMaster* aliases are
//  deprecated); it is just a fourcc usable with either spelling.
//  Sandbox verdict (spike, ad-hoc-signed .app with app-sandbox +
//  audio-input): full duck+restore cycle green, restore verified by
//  read-back. BT absolute-volume devices may ignore 'vmvc' — degrade
//  is an honest log line, never a failure state.
//
//  Safety: volume-save/restore (not a mute-flag) coexists with the
//  user pressing mute mid-duck. A crash-recovery flag in UserDefaults
//  guarantees a kill mid-dictation can never leave the user muted:
//  launch restores + clears. Toggle default ON (absent key = ON).
//

import CoreAudio
import AudioToolbox
import Foundation
import os

/// Kill-switch setting. Default ON (speaker bleed ruins transcripts;
/// resume is automatic; the toggle is one tap away). Absent key means
/// ON so a fresh install gets the protection.
enum MediaDuckSettings {
    nonisolated static let key = "app.Oto.muteMediaWhileDictating"
    nonisolated static let crashedKey = "app.Oto.mediaDuckedByOto"
    nonisolated static let savedVolumeKey = "app.Oto.mediaDuckSavedVolume"
    nonisolated static let savedDeviceKey = "app.Oto.mediaDuckSavedDevice"
    nonisolated static let savedDeviceUIDKey = "app.Oto.mediaDuckSavedDeviceUID"

    nonisolated static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: key) != nil else { return true }
        return defaults.bool(forKey: key)
    }
}

/// Thin HAL seam: volume I/O on output devices. Synchronous syscalls;
/// the live implementation re-resolves the default output on every
/// call (devices can flap mid-session — this repo's BT history).
protocol MediaVolumeHAL: Sendable {
    /// (device, volume) for the current default output, or nil when the
    /// device exposes no 'vmvc' control (e.g. absolute-volume BT sets).
    nonisolated func currentVolume() -> (device: AudioObjectID, volume: Float32)?
    /// True when the device still exposes a settable 'vmvc'.
    nonisolated func deviceHasVolumeControl(_ device: AudioObjectID) -> Bool
    /// Set 'vmvc' on the given device. False on any failure.
    nonisolated func setVolume(_ volume: Float32, onDevice device: AudioObjectID) -> Bool
    /// Stable device UID (`kAudioDevicePropertyDeviceUID`) for crash recovery.
    nonisolated func deviceUID(for device: AudioObjectID) -> String?
    /// Resolves a persisted device UID back to a live `AudioObjectID`.
    nonisolated func deviceID(forUID uid: String) -> AudioObjectID?
    /// Current 'vmvc' volume for a specific device, if readable.
    nonisolated func volume(onDevice device: AudioObjectID) -> Float32?
    /// True when audio is actively playing on the device (or status is unreadable).
    nonisolated func isOutputActive(onDevice device: AudioObjectID) -> Bool
}

extension MediaVolumeHAL {
    nonisolated func deviceUID(for device: AudioObjectID) -> String? { nil }
    nonisolated func deviceID(forUID uid: String) -> AudioObjectID? { nil }
    nonisolated func isOutputActive(onDevice device: AudioObjectID) -> Bool { true }
    nonisolated func volume(onDevice device: AudioObjectID) -> Float32? {
        guard let current = currentVolume(), current.device == device else { return nil }
        return current.volume
    }
}

struct LiveMediaVolumeHAL: MediaVolumeHAL {
    private nonisolated static let vmvc = AudioObjectPropertyAddress(
        mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
        mScope: kAudioDevicePropertyScopeOutput,
        mElement: kAudioObjectPropertyElementMain)

    private nonisolated func defaultOutputDevice() -> AudioObjectID? {
        var device = AudioObjectID(kAudioObjectUnknown)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &device)
        return status == noErr && device != AudioObjectID(kAudioObjectUnknown) ? device : nil
    }

    nonisolated func currentVolume() -> (device: AudioObjectID, volume: Float32)? {
        guard let device = defaultOutputDevice(), deviceHasVolumeControl(device),
              let volume = volume(onDevice: device)
        else { return nil }
        return (device, volume)
    }

    nonisolated func volume(onDevice device: AudioObjectID) -> Float32? {
        guard device != AudioObjectID(kAudioObjectUnknown) else { return nil }
        var volume: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        var addr = Self.vmvc
        let status = AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &volume)
        return status == noErr ? volume : nil
    }

    nonisolated func isOutputActive(onDevice device: AudioObjectID) -> Bool {
        guard device != AudioObjectID(kAudioObjectUnknown) else { return true }
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &running)
        // Fail open (true) if unreadable so ducking still works when HAL omits it.
        return status == noErr ? running != 0 : true
    }

    nonisolated func deviceHasVolumeControl(_ device: AudioObjectID) -> Bool {
        guard device != AudioObjectID(kAudioObjectUnknown) else { return false }
        var addr = Self.vmvc
        guard AudioObjectHasProperty(device, &addr) else { return false }
        // Presence ≠ settability: a read-only `vmvc` must not be chosen
        // (restore would fail where the fallback succeeds).
        var settable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(device, &addr, &settable) == noErr else { return false }
        return settable.boolValue
    }

    nonisolated func setVolume(_ volume: Float32, onDevice device: AudioObjectID) -> Bool {
        guard device != AudioObjectID(kAudioObjectUnknown) else { return false }
        var addr = Self.vmvc
        var value = volume
        let size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectSetPropertyData(device, &addr, 0, nil, size, &value) == noErr
    }

    nonisolated func deviceUID(for device: AudioObjectID) -> String? {
        guard device != AudioObjectID(kAudioObjectUnknown) else { return nil }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<UnsafeRawPointer>.size)
        var raw: UnsafeRawPointer?
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &raw) == noErr,
              let raw
        else { return nil }
        return Unmanaged<CFString>.fromOpaque(raw).takeRetainedValue() as String
    }

    nonisolated func deviceID(forUID uid: String) -> AudioObjectID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size
        ) == noErr, size > 0 else { return nil }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var ids = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids
        ) == noErr else { return nil }
        let actualCount = min(count, Int(size) / MemoryLayout<AudioObjectID>.size)
        return ids.prefix(actualCount).first { deviceUID(for: $0) == uid }
    }
}

/// Coordinator-facing seam. Session-ID threading makes duck/restore
/// idempotent per session; tests inject a recording fake.
///
/// Explicitly MainActor (the compiler infers this anyway under the
/// project's default isolation + InferIsolatedConformances, and an
/// actor fake is rejected — made explicit so the next reader doesn't
/// re-derive it): duck/restore serialize on the main actor, which is
/// exactly where the live implementation keeps its slot.
@MainActor
protocol MediaDucking: Sendable {
    func duck(sessionID: UUID) async
    func restore(sessionID: UUID) async
    /// Sample output activity BEFORE the start tone plays (the tone itself
    /// activates the output, which defeated duck's inactive-skip gate).
    /// The sample is consumed by the next `duck()` call.
    func outputIsActive() -> Bool
    /// Non-blocking press-path hook: records when Oto's start tone will ring
    /// (preventing double-tap Tap 2 from mistaking Tap 1's tone for media) and
    /// samples CoreAudio output activity off `@MainActor`.
    func prepareForPress(toneDuration: Duration)
}

extension MediaDucking {
    func outputIsActive() -> Bool { false }
    func prepareForPress(toneDuration: Duration) {}
}

/// Mutes media on `.recording`, restores on every terminal state.
/// State is MainActor-isolated; the HAL call SEQUENCES run detached
/// (utility queue) so synchronous AudioObject calls never block the
/// MainActor — callers still await completion, preserving ordering
/// (duck lands before recording opens; restore lands before the stop tone).
@MainActor
final class MediaDuck: MediaDucking {
    private let defaults: UserDefaults
    private let hal: any MediaVolumeHAL
    private let isEnabledOverride: (@Sendable () -> Bool)?
    private let log = Logger(subsystem: "app.Oto", category: "mediaduck")

    /// Pre-tone activity sample consumed by the next `duck()` (see
    /// `outputIsActive()` / `prepareForPress(toneDuration:)`).
    private var preToneActiveSample: Bool?
    private var pendingSampleTask: Task<Bool, Never>?
    /// Deadline until which Oto's own `begin_record.caf` start tone may still
    /// be ringing on the output device (so double-tap Tap 2 never mistakes
    /// Tap 1's start tone for playing media and falsely mutes volume).
    private var ownToneActiveUntil: ContinuousClock.Instant?
    /// Monotonic generation guarding async `duck()` / `restore()` suspensions
    /// so a rapid cancel + new session can never race or corrupt state.
    private var operationGeneration: UInt64 = 0
    /// Single FIFO serialization chain for ALL CoreAudio HAL duck / restore /
    /// rollback operations so detached HAL writes never race each other and a
    /// stale cancelled session can never unmute a newer active session.
    private var halChain: Task<Void, Never>?

    private enum DuckReadOutcome: Sendable {
        case noControl, silent, inactive
        case ready(volume: Float32, device: AudioObjectID, uid: String?)
    }

    private enum RestoreOutcome {
        case noControl, userRaised(Float32), setFailed, restored
    }

    /// The ducked session + what to put back. Nil = not ducked, so
    /// restore is a no-op (double-restore safe by construction).
    private var duckedSessionID: UUID?
    private var savedVolume: Float32?
    private var savedDevice: AudioObjectID?
    /// No restore grace. `restore` returns only after the HAL set lands (or
    /// fails), because the stop tone plays immediately after it: a parked
    /// restore left the output muted and swallowed the 0.43 s cue. A
    /// follow-on session re-ducks instead — a brief media resume, which is
    /// the honest shape.

    init(
        defaults: UserDefaults = .standard,
        hal: any MediaVolumeHAL = LiveMediaVolumeHAL(),
        isEnabledOverride: (@Sendable () -> Bool)? = nil
    ) {
        self.defaults = defaults
        self.hal = hal
        self.isEnabledOverride = isEnabledOverride
    }

    private var isEnabled: Bool {
        isEnabledOverride?() ?? MediaDuckSettings.isEnabled(defaults: defaults)
    }

    /// Samples output activity synchronously (test seam / legacy callers).
    /// Press path uses `prepareForPress(toneDuration:)` to stay off MainActor.
    func outputIsActive() -> Bool {
        let now = ContinuousClock.now
        if let toneUntil = ownToneActiveUntil, now < toneUntil {
            // Our own start tone is still ringing; keep the previous pre-tone
            // sample (false if none) rather than mistaking our cue for media.
            let carried = preToneActiveSample ?? false
            preToneActiveSample = carried
            return carried
        }
        let active: Bool
        if let current = hal.currentVolume() {
            active = hal.isOutputActive(onDevice: current.device)
        } else {
            active = false
        }
        preToneActiveSample = active
        return active
    }

    /// Non-blocking press-path sampler: kicks off CoreAudio HAL activity
    /// inspection off `@MainActor` before the start tone rings, and marks the
    /// tone's duration so a rapid double-tap doesn't sample Tap 1's own tone.
    func prepareForPress(toneDuration: Duration) {
        let now = ContinuousClock.now
        let toneStillRinging = ownToneActiveUntil.map { now < $0 } ?? false
        if toneDuration > .zero {
            // Add small audio buffer drain margin (80 ms) beyond file length.
            ownToneActiveUntil = now.advanced(by: toneDuration + .milliseconds(80))
        }
        guard isEnabled else {
            pendingSampleTask?.cancel()
            pendingSampleTask = nil
            preToneActiveSample = nil
            return
        }
        if toneStillRinging {
            // Keep the already-sampled pre-tone result from Tap 1.
            return
        }
        pendingSampleTask?.cancel()
        preToneActiveSample = nil
        let hal = self.hal
        pendingSampleTask = Task.detached(priority: .userInitiated) {
            if let current = hal.currentVolume() {
                return hal.isOutputActive(onDevice: current.device)
            }
            return false
        }
    }

    private func runSerializedHAL(_ work: @escaping @MainActor () async -> Void) async {
        let prior = halChain
        let task = Task { @MainActor in
            await prior?.value
            await work()
        }
        halChain = task
        await task.value
        if halChain == task {
            halChain = nil
        }
    }

    func duck(sessionID: UUID) async {
        guard isEnabled else {
            pendingSampleTask?.cancel()
            pendingSampleTask = nil
            preToneActiveSample = nil
            // Heal any stranded slot left behind by a prior failed restore
            // even if the user subsequently toggled MediaDuck off.
            if let stranded = duckedSessionID {
                await runSerializedHAL { [weak self] in
                    await self?.finishRestoreSerialized(sessionID: stranded)
                }
            }
            return
        }
        // Idempotent per session: a second duck for the same session is
        // a no-op (one session at a time is the coordinator invariant;
        // an already-ducked slot from another session is left alone and
        // its owner restores it — never steal a live duck).
        if duckedSessionID == sessionID { return }
        if let holder = duckedSessionID, holder != sessionID {
            duckedSessionID = sessionID
            log.info("duck adopted stale slot \(holder.uuidString.prefix(8), privacy: .public)")
            return
        }
        guard duckedSessionID == nil else { return }

        operationGeneration &+= 1
        let gen = operationGeneration

        let sample: Bool?
        if let syncSample = preToneActiveSample {
            preToneActiveSample = nil
            sample = syncSample
        } else if let task = pendingSampleTask {
            pendingSampleTask = nil
            sample = await task.value
        } else {
            sample = nil
        }
        guard operationGeneration == gen, duckedSessionID == nil else { return }

        await runSerializedHAL { [weak self] in
            guard let self else { return }
            guard self.operationGeneration == gen,
                  self.duckedSessionID == nil,
                  self.isEnabled
            else { return }

            let hal = self.hal
            let readOutcome = await Task.detached(priority: .userInitiated) { () -> DuckReadOutcome in
                guard let current = hal.currentVolume(),
                      hal.deviceHasVolumeControl(current.device)
                else { return .noControl }
                guard current.volume > 0.001 else { return .silent }
                let active = sample ?? hal.isOutputActive(onDevice: current.device)
                guard active else { return .inactive }
                return .ready(
                    volume: current.volume,
                    device: current.device,
                    uid: hal.deviceUID(for: current.device)
                )
            }.value

            // Re-check ownership before touching HAL volume: if `restore()`
            // invalidated this session while querying volume, skip muting
            // completely (zero rollback needed).
            guard self.operationGeneration == gen, self.duckedSessionID == nil else { return }

            switch readOutcome {
            case .noControl:
                self.log.info("duck skipped — no vmvc control on default output")
                return
            case .silent:
                self.log.info("duck skipped — output already silent")
                return
            case .inactive:
                self.log.info("duck skipped — no audio playing on default output")
                return
            case .ready(let volume, let device, let uid):
                // Persist crash-recovery state BEFORE calling `setVolume(0.0)`
                // so a kill during the HAL syscall still restores on relaunch.
                self.defaults.set(true, forKey: MediaDuckSettings.crashedKey)
                self.defaults.set(volume, forKey: MediaDuckSettings.savedVolumeKey)
                self.defaults.set(Int(device), forKey: MediaDuckSettings.savedDeviceKey)
                if let uid {
                    self.defaults.set(uid, forKey: MediaDuckSettings.savedDeviceUIDKey)
                } else {
                    self.defaults.removeObject(forKey: MediaDuckSettings.savedDeviceUIDKey)
                }

                let didMute = await Task.detached(priority: .userInitiated) {
                    hal.setVolume(0.0, onDevice: device)
                }.value

                guard didMute else {
                    self.defaults.set(false, forKey: MediaDuckSettings.crashedKey)
                    self.defaults.removeObject(forKey: MediaDuckSettings.savedDeviceUIDKey)
                    self.log.error("duck set failed — leaving volume untouched")
                    return
                }

                self.duckedSessionID = sessionID
                self.savedVolume = volume
                self.savedDevice = device

                // If `restore()` arrived during the exact window `setVolume(0.0)`
                // was in flight, undo inline while still holding `halChain` so no
                // newer session can interleave between mute and rollback.
                if self.operationGeneration != gen {
                    await self.finishRestoreSerialized(sessionID: sessionID)
                    return
                }
                self.log.info("ducked \(sessionID.uuidString.prefix(8), privacy: .public)")
            }
        }
    }

    func restore(sessionID: UUID) async {
        // Invalidate any in-flight `duck()` for this or an earlier session and
        // clear stale pre-tone samples so a cancelled session never leaks them.
        operationGeneration &+= 1
        pendingSampleTask?.cancel()
        pendingSampleTask = nil
        preToneActiveSample = nil
        // Fast path: nothing ducked and no in-flight HAL chain.
        if halChain == nil, duckedSessionID == nil { return }
        // Session-scoped when already settled: never clear another owner's duck.
        if let holder = duckedSessionID, holder != sessionID { return }
        await runSerializedHAL { [weak self] in
            await self?.finishRestoreSerialized(sessionID: sessionID)
        }
    }

    /// Performs the HAL restore while holding the FIFO `halChain`. Ownership
    /// is re-checked: a stale restore is a no-op, never an early unduck of
    /// another session.
    private func finishRestoreSerialized(sessionID: UUID) async {
        guard let volume = savedVolume, let device = savedDevice,
              duckedSessionID == sessionID
        else { return }
        let hal = self.hal
        let outcome = await Task.detached(priority: .userInitiated) { () -> RestoreOutcome in
            // Prefer the ducked device (it may no longer be default after a
            // mid-session switch); fall back to the current default output.
            // Either way the user gets sound back — the target is logged.
            let target: AudioObjectID
            if hal.deviceHasVolumeControl(device) {
                target = device
            } else if let current = hal.currentVolume() {
                target = current.device
            } else {
                return .noControl
            }
            // If the user manually raised volume during dictation, honor
            // their adjustment instead of clobbering it with the pre-duck level.
            if let liveVolume = hal.volume(onDevice: target), liveVolume > 0.05 {
                return .userRaised(liveVolume)
            }
            return hal.setVolume(volume, onDevice: target) ? .restored : .setFailed
        }.value
        switch outcome {
        case .noControl:
            log.error("restore failed — no controllable output; launch-restore flag kept")
        case .userRaised(let liveVolume):
            clearDuckSlot()
            log.info("restore skipped — user raised volume to \(liveVolume, privacy: .public)")
        case .restored:
            // Clear ONLY on verified success: a transient set failure
            // keeps slot + flag, so the next restore (or relaunch)
            // retries instead of stranding the user muted.
            clearDuckSlot()
            log.info("restored \(sessionID.uuidString.prefix(8), privacy: .public)")
        case .setFailed:
            log.error("restore set failed — launch-restore flag kept")
        }
    }

    private func clearDuckSlot() {
        duckedSessionID = nil
        savedVolume = nil
        savedDevice = nil
        defaults.set(false, forKey: MediaDuckSettings.crashedKey)
        defaults.removeObject(forKey: MediaDuckSettings.savedDeviceUIDKey)
    }

    /// One-shot sandbox→unsandboxed migration (audit F7): the crash flag
    /// lived in the Container plist; without migration a flag set
    /// pre-upgrade is invisible to this build (muted, no backstop).
    /// Copies the duck keys when standard defaults lack them; no-ops
    /// otherwise (including every launch after the first).
    nonisolated static func migrateSandboxedFlagIfNeeded(
        defaults: UserDefaults = .standard,
        containerPreferences: [String: Any]? = nil
    ) {
        guard defaults.object(forKey: MediaDuckSettings.crashedKey) == nil else { return }
        let source = containerPreferences ?? Self.sandboxContainerPreferences()
        guard let source,
              (source[MediaDuckSettings.crashedKey] as? Bool) == true
        else { return }
        for key in [
            MediaDuckSettings.crashedKey,
            MediaDuckSettings.savedVolumeKey,
            MediaDuckSettings.savedDeviceKey,
            MediaDuckSettings.savedDeviceUIDKey,
        ] {
            if let value = source[key] { defaults.set(value, forKey: key) }
        }
    }

    private nonisolated static func sandboxContainerPreferences() -> [String: Any]? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/app.Oto/Data/Library/Preferences/app.Oto.plist")
        guard let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let dict = plist as? [String: Any]
        else { return nil }
        return dict
    }

    /// Launch backstop: a kill mid-dictation leaves the flag set; put
    /// the saved volume back regardless of the current toggle (the user
    /// was left muted — the toggle governs future ducks, not this debt).
    nonisolated static func restoreIfCrashed(
        defaults: UserDefaults = .standard,
        hal: any MediaVolumeHAL = LiveMediaVolumeHAL()
    ) {
        guard defaults.bool(forKey: MediaDuckSettings.crashedKey) else { return }
        let volume = defaults.float(forKey: MediaDuckSettings.savedVolumeKey)
        let savedUID = defaults.string(forKey: MediaDuckSettings.savedDeviceUIDKey)
        let savedDevice = AudioObjectID(defaults.integer(forKey: MediaDuckSettings.savedDeviceKey))

        let target: AudioObjectID
        if let savedUID,
           let resolved = hal.deviceID(forUID: savedUID),
           hal.deviceHasVolumeControl(resolved)
        {
            target = resolved
        } else if savedUID == nil,
                  savedDevice != AudioObjectID(kAudioObjectUnknown),
                  hal.deviceHasVolumeControl(savedDevice)
        {
            target = savedDevice
        } else if let current = hal.currentVolume() {
            target = current.device
        } else {
            return
        }

        if let liveVolume = hal.volume(onDevice: target), liveVolume > 0.05 {
            defaults.set(false, forKey: MediaDuckSettings.crashedKey)
            defaults.removeObject(forKey: MediaDuckSettings.savedDeviceUIDKey)
            return
        }
        if hal.setVolume(volume, onDevice: target) {
            defaults.set(false, forKey: MediaDuckSettings.crashedKey)
            defaults.removeObject(forKey: MediaDuckSettings.savedDeviceUIDKey)
        }
    }
}
