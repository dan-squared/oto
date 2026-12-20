//
//  AppUpdater.swift
//  Oto
//
//  The one Sparkle updater instance. Built by OtoApp, shared by the menu and
//  the About pane so "Check for Updates…" has one truth. Sparkle is never
//  started in tests, UI tests, or screenshot probes: those must not touch the
//  network or pop a permission dialog.
//
//  The button is never silent: every lifecycle callback publishes a short
//  status string ("Checking…", "Up to date", "Downloading…", "Update found",
//  or the error) that both surfaces render. The helper methods are internal
//  so the status machine is pinned by unit tests without a live feed.
//

import Foundation
import Observation
#if canImport(Sparkle)
import Sparkle
#endif

/// Observable state, separate from the controller because Sparkle requires
/// its delegate at controller-init time.
@MainActor
@Observable
final class UpdaterStatus {
    nonisolated static let idleText = "Checks for updates automatically"

    private(set) var text = idleText
    private(set) var isBusy = false
    /// Mirrored from `SPUUpdater.canCheckForUpdates` via KVO so SwiftUI
    /// buttons reactively enable/disable as Sparkle transitions states.
    var canCheck = false
    /// A finished result is shown briefly in the button itself, then the
    /// button returns to its action label. No second row anywhere.
    private(set) var showingResult = false
    private var generation = 0
    private var resetTask: Task<Void, Never>?

    func set(_ text: String, busy: Bool) {
        self.text = text
        self.isBusy = busy
        generation += 1
        let current = generation
        resetTask?.cancel()
        resetTask = nil
        showingResult = !busy && text != Self.idleText
        guard showingResult else { return }
        resetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled, let self, current == self.generation, !self.isBusy else { return }
            self.showingResult = false
            self.resetTask = nil
        }
    }
}

/// Sparkle calls the delegate from its own queue; mark methods `nonisolated`
/// and hop to the main actor before touching observable state.
final class UpdaterDelegate: NSObject, Sendable {
    let status: UpdaterStatus

    nonisolated init(status: UpdaterStatus) {
        self.status = status
    }

    nonisolated private func report(_ text: String, busy: Bool = false) {
        Task { @MainActor in status.set(text, busy: busy) }
    }

    // MARK: Testable status transitions

    nonisolated func markUpToDate() { report("Up to date") }
    nonisolated func markFound(_ version: String) { report("Update \(version) found") }
    nonisolated func markDownloading() { report("Downloading update…", busy: true) }
    nonisolated func markDownloaded() { report("Update downloaded — ready to install") }
    nonisolated func markDownloadFailed(_ reason: String) { report("Download failed: \(reason)") }
    nonisolated func markCheckFailed(_ reason: String) { report("Update check failed: \(reason)") }

    nonisolated func finishCheck(errorMessage: String?) {
        Task { @MainActor in
            if status.text.hasPrefix("Checking") {
                status.set(
                    errorMessage.map { "Update check failed: \($0)" } ?? "Up to date",
                    busy: false
                )
            } else {
                status.set(status.text, busy: false)
            }
        }
    }

}

#if canImport(Sparkle)
extension UpdaterDelegate: SPUUpdaterDelegate {
    // MARK: SPUUpdaterDelegate
    nonisolated func updaterDidNotFindUpdate(_ updater: SPUUpdater) { markUpToDate() }

    nonisolated func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        markFound(item.displayVersionString)
    }

    nonisolated func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        markDownloading()
    }

    nonisolated func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        markDownloaded()
    }

    nonisolated func updater(_ updater: SPUUpdater, failedToDownloadUpdate item: SUAppcastItem, error: Error) {
        markDownloadFailed(error.localizedDescription)
    }

    nonisolated private static func isBenignSparkleError(_ error: Error?) -> Bool {
        guard let nsError = error as NSError?,
              nsError.domain == SUSparkleErrorDomain
        else { return false }
        return nsError.code == Int(SUError.noUpdateError.rawValue)
            || nsError.code == Int(SUError.installationCanceledError.rawValue)
    }

    nonisolated func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        // Sparkle 2 invokes didAbortWithError with SUNoUpdateError (1001)
        // immediately after updaterDidNotFindUpdate, and with
        // SUInstallationCanceledError (4007) when the user dismisses/cancels.
        // Never overwrite "Up to date" or a user cancel with a failure banner.
        if Self.isBenignSparkleError(error) {
            return
        }
        markCheckFailed(error.localizedDescription)
    }

    nonisolated func userDidCancelDownload(_ updater: SPUUpdater) {
        report(UpdaterStatus.idleText, busy: false)
    }

    nonisolated func updater(
        _ updater: SPUUpdater,
        didFinishUpdateCycleFor updateCheck: SPUUpdateCheck,
        error: Error?
    ) {
        if let nsError = error as NSError?,
           nsError.domain == SUSparkleErrorDomain,
           nsError.code == Int(SUError.installationCanceledError.rawValue)
        {
            report(UpdaterStatus.idleText, busy: false)
            return
        }
        let message = Self.isBenignSparkleError(error) ? nil : error?.localizedDescription
        finishCheck(errorMessage: message)
    }
}
#endif

@MainActor
final class AppUpdater: NSObject {
    let status = UpdaterStatus()
    private let updaterDelegate: UpdaterDelegate
#if canImport(Sparkle)
    private let controller: SPUStandardUpdaterController
    private var canCheckObservation: NSKeyValueObservation?
    private var startTask: Task<Void, Never>?
#endif
    private let disabled: Bool

    isolated deinit {
#if canImport(Sparkle)
        startTask?.cancel()
#endif
    }

    private static var defaultDisabled: Bool {
#if DEBUG
        return ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || ProcessInfo.processInfo.environment["OTO_SHOT"] != nil
            || ProcessInfo.processInfo.environment["OTO_SETTINGS_SHOT"] != nil
            || ProcessInfo.processInfo.arguments.contains("-OtoUITest")
#else
        return false
#endif
    }

    init(disabled: Bool = AppUpdater.defaultDisabled) {
        self.disabled = disabled
        let delegate = UpdaterDelegate(status: self.status)
        self.updaterDelegate = delegate
#if canImport(Sparkle)
        // Always defer `updater.start()` past launch so Sparkle never stalls
        // startup; `hadSparkleLaunchedBefore` is captured in OtoApp before init.
        self.controller = SPUStandardUpdaterController(
            startingUpdater: false,
            updaterDelegate: delegate,
            userDriverDelegate: nil
        )
        super.init()
        if disabled {
            // Never mutate `automaticallyChecksForUpdates` here: Sparkle
            // persists that setter into `UserDefaults.standard` (`SUEnableAutomaticChecks`),
            // which would permanently disable auto-updates after running tests.
            // `startingUpdater: false` already prevents all network/timer work.
            self.status.canCheck = false
        } else {
            let statusRef = self.status
            self.canCheckObservation = self.controller.updater.observe(
                \.canCheckForUpdates,
                options: [.initial, .new]
            ) { _, change in
                let value = change.newValue ?? false
                Task { @MainActor in
                    statusRef.canCheck = value
                }
            }
            self.startTask = Task { @MainActor [weak self] in
                guard let self, !Task.isCancelled else { return }
                try? self.controller.updater.start()
            }
        }
#else
        super.init()
#endif
    }

    /// The button itself carries the state: "Checking for Updates…" while
    /// busy, a brief result ("Up to date", "Downloading update…"), then the
    /// action label again. There is deliberately no status row beside it.
    var buttonTitle: String {
        Self.buttonTitle(
            text: status.text,
            isBusy: status.isBusy,
            showingResult: status.showingResult
        )
    }

    nonisolated static func buttonTitle(text: String, isBusy: Bool, showingResult: Bool) -> String {
        if isBusy { return text }
        if showingResult, text != UpdaterStatus.idleText { return text }
        return "Check for Updates…"
    }

    var statusText: String { status.text }
    var isBusy: Bool { status.isBusy }

    var canCheckForUpdates: Bool {
#if canImport(Sparkle)
        !disabled && status.canCheck && !isBusy
#else
        false
#endif
    }

    func checkForUpdates() {
#if canImport(Sparkle)
        guard !disabled, controller.updater.canCheckForUpdates, !isBusy else { return }
        if controller.updater.sessionInProgress {
            // An update dialog is already open — refocus it without wedging
            // the button in "Checking for Updates…".
            controller.updater.checkForUpdates()
            return
        }
        status.set("Checking for Updates…", busy: true)
        controller.updater.checkForUpdates()
#endif
    }
}
