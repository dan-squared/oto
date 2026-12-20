//
//  AirPodsStereoService.swift
//  Oto
//
//  Opt-in macOS Stereo HFP controller for H2-chip AirPods, adapted from
//  anomalyco/hex `src/audio/airpods_stereo/` (MIT License).
//
//  Keeps supported Bluetooth headsets in high-quality 48 kHz Stereo HFP while
//  dictating instead of dropping to muffled mono call audio, and holds a warm
//  zero-work IOProc between back-to-back dictations so Bluetooth never glitches
//  on shortcut press.
//
//  Safety invariants:
//  - Opt-in (default OFF) under Settings -> Dictation -> Microphone.
//  - Checks `AudioObjectHasProperty` + `AudioObjectIsPropertySettable` before
//    touching any CoreAudio property; cleanly no-ops on non-Bluetooth devices,
//    non-H2 AirPods, or any macOS version that does not expose the property.
//  - Never releases mid-dictation (`noteDictationStarted` / `noteDictationFinished`).
//  - Restores A2DP on toggle-off, 10-minute idle timeout, system sleep, or
//    synchronously on app quit (`shutdownSync()`).
//

import AppKit
import CoreAudio
import Foundation
import Synchronization
import os

nonisolated enum AirPodsStereoSettings: Sendable {
    static let defaultsKey = "app.Oto.keepAirPodsInStereo"

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: defaultsKey)
    }

    static func setEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: defaultsKey)
    }
}

nonisolated struct BluetoothHeadsetTarget: Equatable, Sendable {
    let inputID: AudioObjectID
    let outputID: AudioObjectID
    let inputUID: String
    let outputUID: String
    let stereoHFPCapable: Bool

    nonisolated static func == (lhs: BluetoothHeadsetTarget, rhs: BluetoothHeadsetTarget) -> Bool {
        lhs.inputID == rhs.inputID
            && lhs.outputID == rhs.outputID
            && lhs.inputUID == rhs.inputUID
            && lhs.outputUID == rhs.outputUID
            && lhs.stereoHFPCapable == rhs.stereoHFPCapable
    }
}

/// Narrow HAL seam so the Stereo HFP state machine is unit-tested without real
/// Bluetooth hardware.
nonisolated protocol BluetoothStereoHAL: AnyObject, Sendable {
    func currentBluetoothInputTarget() -> BluetoothHeadsetTarget?
    func isAlive(_ deviceID: AudioObjectID) -> Bool
    func setStereoHFP(outputID: AudioObjectID, enabled: Bool) -> Bool
    func holdWarmInput(inputID: AudioObjectID) -> Bool
    func releaseWarmInput(inputID: AudioObjectID)
}

/// Real macOS CoreAudio HAL implementation.
nonisolated final class CoreAudioBluetoothStereoHAL: BluetoothStereoHAL, @unchecked Sendable {
    private static let stereoHFPSupportedSelector: AudioObjectPropertySelector = fourCC("shsp")
    private static let bluetoothFormatSelector: AudioObjectPropertySelector = fourCC("btfo")

    private let warmHold = Mutex<(deviceID: AudioObjectID, procID: AudioDeviceIOProcID)?>(nil)

    deinit {
        if let held = warmHold.withLock({ let h = $0; $0 = nil; return h }) {
            AudioDeviceStop(held.deviceID, held.procID)
            AudioDeviceDestroyIOProcID(held.deviceID, held.procID)
        }
    }

    func currentBluetoothInputTarget() -> BluetoothHeadsetTarget? {
        guard let inputID = defaultInputDeviceID(),
              inputID != kAudioObjectUnknown,
              isBluetoothTransport(inputID),
              let inputUID = deviceUID(inputID),
              let outputID = relatedOutputDeviceID(for: inputID),
              let outputUID = deviceUID(outputID)
        else { return nil }

        return BluetoothHeadsetTarget(
            inputID: inputID,
            outputID: outputID,
            inputUID: inputUID,
            outputUID: outputUID,
            stereoHFPCapable: isStereoHFPCapable(outputID)
        )
    }

    func isAlive(_ deviceID: AudioObjectID) -> Bool {
        readUInt32(deviceID, selector: kAudioDevicePropertyDeviceIsAlive, scope: kAudioObjectPropertyScopeGlobal) != 0
    }

    func setStereoHFP(outputID: AudioObjectID, enabled: Bool) -> Bool {
        guard isPropertySettable(outputID, selector: Self.bluetoothFormatSelector) else {
            return false
        }
        let dict: NSDictionary = ["kBluetoothAudioDevicePropertyFormat": NSNumber(value: enabled ? 1 : 0)]
        let cfDict = dict as CFDictionary
        var unmanagedDict: Unmanaged<CFDictionary>? = Unmanaged.passUnretained(cfDict)
        var address = AudioObjectPropertyAddress(
            mSelector: Self.bluetoothFormatSelector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        // Keep the bridged CFDictionary alive for the whole HAL call: it is
        // passed unretained, and the size must be the pointer's, not the
        // (opaque) CFDictionary struct's.
        let status = withExtendedLifetime(cfDict) {
            withUnsafePointer(to: &unmanagedDict) { ptr in
                AudioObjectSetPropertyData(
                    outputID,
                    &address,
                    0,
                    nil,
                    UInt32(MemoryLayout<Unmanaged<CFDictionary>?>.size),
                    ptr
                )
            }
        }
        return status == noErr
    }

    func holdWarmInput(inputID: AudioObjectID) -> Bool {
        enum Action { case alreadyHeld, proceed((deviceID: AudioObjectID, procID: AudioDeviceIOProcID)?) }
        let action: Action = warmHold.withLock { current in
            if let held = current, held.deviceID == inputID {
                return .alreadyHeld
            }
            let old = current
            current = nil
            return .proceed(old)
        }
        guard case .proceed(let previous) = action else {
            return true
        }
        if let previous {
            AudioDeviceStop(previous.deviceID, previous.procID)
            AudioDeviceDestroyIOProcID(previous.deviceID, previous.procID)
        }
        var procID: AudioDeviceIOProcID?
        let createStatus = AudioDeviceCreateIOProcID(
            inputID,
            Self.silentIOProc,
            nil,
            &procID
        )
        guard createStatus == noErr, let procID else {
            return false
        }
        let startStatus = AudioDeviceStart(inputID, procID)
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(inputID, procID)
            return false
        }
        let duplicate = warmHold.withLock { current -> (deviceID: AudioObjectID, procID: AudioDeviceIOProcID)? in
            if let existing = current {
                if existing.deviceID == inputID {
                    return (inputID, procID)
                }
                current = (inputID, procID)
                return existing
            }
            current = (inputID, procID)
            return nil
        }
        if let duplicate {
            AudioDeviceStop(duplicate.deviceID, duplicate.procID)
            AudioDeviceDestroyIOProcID(duplicate.deviceID, duplicate.procID)
        }
        return true
    }

    func releaseWarmInput(inputID: AudioObjectID) {
        let held = warmHold.withLock { current -> (deviceID: AudioObjectID, procID: AudioDeviceIOProcID)? in
            guard let existing = current, existing.deviceID == inputID else { return nil }
            current = nil
            return existing
        }
        guard let held else { return }
        AudioDeviceStop(held.deviceID, held.procID)
        AudioDeviceDestroyIOProcID(held.deviceID, held.procID)
    }

    // MARK: - CoreAudio helpers

    private static let silentIOProc: AudioDeviceIOProc = { _, _, _, _, _, _, _ in
        noErr
    }

    private static func fourCC(_ code: String) -> AudioObjectPropertySelector {
        var result: UInt32 = 0
        for byte in code.utf8.prefix(4) {
            result = (result << 8) | UInt32(byte)
        }
        return result
    }

    private func defaultInputDeviceID() -> AudioObjectID? {
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        return status == noErr ? deviceID : nil
    }

    private func isBluetoothTransport(_ deviceID: AudioObjectID) -> Bool {
        let transport = readUInt32(
            deviceID,
            selector: kAudioDevicePropertyTransportType,
            scope: kAudioObjectPropertyScopeGlobal
        )
        return transport == kAudioDeviceTransportTypeBluetooth
            || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    private func relatedOutputDeviceID(for inputID: AudioObjectID) -> AudioObjectID? {
        if hasStreams(inputID, scope: kAudioDevicePropertyScopeOutput) {
            return inputID
        }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyRelatedDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(inputID, &address, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioObjectID>.size)
        else { return nil }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var devices = [AudioObjectID](repeating: 0, count: count)
        let status = devices.withUnsafeMutableBytes { buf in
            AudioObjectGetPropertyData(inputID, &address, 0, nil, &size, buf.baseAddress!)
        }
        guard status == noErr else { return nil }
        return devices.first { hasStreams($0, scope: kAudioDevicePropertyScopeOutput) }
    }

    private func hasStreams(_ deviceID: AudioObjectID, scope: AudioObjectPropertyScope) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr && size > 0
    }

    private func isStereoHFPCapable(_ outputID: AudioObjectID) -> Bool {
        guard isPropertySettable(outputID, selector: Self.bluetoothFormatSelector) else {
            return false
        }
        var address = AudioObjectPropertyAddress(
            mSelector: Self.stereoHFPSupportedSelector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(outputID, &address) else {
            return false
        }
        return readUInt32(outputID, selector: Self.stereoHFPSupportedSelector, scope: kAudioObjectPropertyScopeGlobal) != 0
    }

    private func isPropertySettable(_ deviceID: AudioObjectID, selector: AudioObjectPropertySelector) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return false }
        var settable: DarwinBoolean = false
        return AudioObjectIsPropertySettable(deviceID, &address, &settable) == noErr && settable.boolValue
    }

    private func readUInt32(
        _ deviceID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope
    ) -> UInt32 {
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value)
        return status == noErr ? value : 0
    }

    private func deviceUID(_ deviceID: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &cfStr) { ptr in
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, ptr)
        }
        guard status == noErr, let unmanaged = cfStr else { return nil }
        return unmanaged.takeRetainedValue() as String
    }
}

/// Serialized manager coordinating AirPods Stereo HFP engagement, idle timeout,
/// dictation deferral, sleep release, and synchronous quit cleanup.
nonisolated final class AirPodsStereoService: @unchecked Sendable {
    static let idleTimeoutSeconds: TimeInterval = 600 // 10 minutes

    private let queue = DispatchQueue(label: "app.Oto.airpods-stereo", qos: .userInitiated)
    private let log = Logger(subsystem: "app.Oto", category: "airpods-stereo")
    private let hal: any BluetoothStereoHAL
    private let enabledProvider: @Sendable () -> Bool

    private var engagedTarget: BluetoothHeadsetTarget?
    private var isDictating = false
    private var pendingReleaseAfterDictation = false
    private var idleWorkItem: DispatchWorkItem?
    private var sleepObserver: NSObjectProtocol?

    init(
        hal: any BluetoothStereoHAL = CoreAudioBluetoothStereoHAL(),
        enabledProvider: @escaping @Sendable () -> Bool = { AirPodsStereoSettings.isEnabled() },
        observeSleep: Bool = true
    ) {
        self.hal = hal
        self.enabledProvider = enabledProvider
        if observeSleep {
            self.sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.willSleepNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.releaseForSleep()
            }
        }
    }

    deinit {
        if let sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver)
        }
        idleWorkItem?.cancel()
    }

    var isEngaged: Bool {
        queue.sync { engagedTarget != nil }
    }

    /// Reconciles hardware state with the current Settings toggle & active mic.
    func reconcile() {
        queue.async {
            self.reconcileOnQueue()
        }
    }

    /// Synchronous reconcile for unit tests.
    func reconcileSync() {
        queue.sync {
            self.reconcileOnQueue()
        }
    }

    /// Marks dictation active: engages Stereo HFP (if enabled & supported) and
    /// prevents idle/toggle release until dictation finishes.
    func noteDictationStarted() {
        // Single async enqueue on the serial HAL queue: preserves FIFO order
        // with `noteDictationFinished()` and `reconcile()`, never blocks
        // press-to-ready on slow Bluetooth HAL calls, and cannot race a
        // toggle-off or sleep between setting `isDictating` and engaging.
        queue.async {
            self.isDictating = true
            self.pendingReleaseAfterDictation = false
            self.cancelIdleTimerOnQueue()
            if self.enabledProvider() {
                self.engageIfCapableOnQueue()
            }
        }
    }

    /// Marks dictation finished: resets the 10-minute idle timer or executes a
    /// deferred release if the toggle was turned off during dictation.
    func noteDictationFinished() {
        queue.async {
            self.isDictating = false
            if self.pendingReleaseAfterDictation || !self.enabledProvider() {
                self.pendingReleaseAfterDictation = false
                self.releaseOnQueue(reason: "deferred after dictation")
            } else if self.engagedTarget != nil {
                self.scheduleIdleReleaseOnQueue()
            }
        }
    }

    /// Synchronous cleanup for `applicationWillTerminate` so quitting never
    /// leaves AirPods held in Stereo HFP.
    func shutdownSync() {
        queue.sync {
            self.isDictating = false
            self.pendingReleaseAfterDictation = false
            self.releaseOnQueue(reason: "app quit")
        }
    }

    // MARK: - Queue-isolated state machine

    private func releaseForSleep() {
        // Synchronous: willSleep must complete the release BEFORE the
        // system suspends — an async block may never run.
        queue.sync {
            self.isDictating = false
            self.pendingReleaseAfterDictation = false
            self.releaseOnQueue(reason: "system sleep")
        }
    }

    private func reconcileOnQueue() {
        guard enabledProvider() else {
            if isDictating {
                pendingReleaseAfterDictation = true
            } else {
                releaseOnQueue(reason: "setting off")
            }
            return
        }
        engageIfCapableOnQueue()
    }

    private func engageIfCapableOnQueue() {
        guard enabledProvider() else { return }
        guard let target = hal.currentBluetoothInputTarget(), target.stereoHFPCapable else {
            if let engaged = engagedTarget, !hal.isAlive(engaged.outputID) {
                // Device vanished mid-dictation: drop the stale target
                // locally and release any warm input hold on the dead device.
                engagedTarget = nil
                hal.releaseWarmInput(inputID: engaged.inputID)
                cancelIdleTimerOnQueue()
                log.info("dropped stale engaged headset (device gone)")
            } else if !isDictating, engagedTarget != nil {
                releaseOnQueue(reason: "target no longer stereo-HFP capable")
            }
            return
        }

        if let current = engagedTarget {
            if current == target && hal.isAlive(current.outputID) {
                if !isDictating { scheduleIdleReleaseOnQueue() }
                return
            }
            releaseOnQueue(reason: "headset changed")
        }

        guard hal.setStereoHFP(outputID: target.outputID, enabled: true) else {
            log.debug("stereo HFP property rejected for output \(target.outputID, privacy: .public)")
            return
        }
        guard hal.holdWarmInput(inputID: target.inputID) else {
            _ = hal.setStereoHFP(outputID: target.outputID, enabled: false)
            log.debug("warm input hold failed; reverted stereo HFP")
            return
        }
        engagedTarget = target
        log.info("engaged AirPods Stereo HFP on device \(target.outputID, privacy: .public)")
        if !isDictating {
            scheduleIdleReleaseOnQueue()
        }
    }

    private func releaseOnQueue(reason: String) {
        cancelIdleTimerOnQueue()
        guard let target = engagedTarget else { return }
        engagedTarget = nil
        hal.releaseWarmInput(inputID: target.inputID)
        _ = hal.setStereoHFP(outputID: target.outputID, enabled: false)
        log.info("released AirPods Stereo HFP (\(reason, privacy: .public))")
    }

    private func scheduleIdleReleaseOnQueue() {
        cancelIdleTimerOnQueue()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isDictating else { return }
            self.releaseOnQueue(reason: "idle timeout")
        }
        idleWorkItem = work
        queue.asyncAfter(deadline: .now() + Self.idleTimeoutSeconds, execute: work)
    }

    private func cancelIdleTimerOnQueue() {
        idleWorkItem?.cancel()
        idleWorkItem = nil
    }
}
