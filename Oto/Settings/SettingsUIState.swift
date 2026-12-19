//
//  SettingsUIState.swift
//  Oto
//
//  Hoisted Settings UI state: speech readiness, permissions, and mic
//  devices load once and survive rail navigation. Panes previously owned
//  these as @State and reset them to "Checking…" on every visit (the mic
//  flash) while re-firing HAL enumeration and the async speech probe on
//  every open (the lag). Refresh policy: ensureLoaded() once per window
//  open; refreshPermissions() on every pane appear (synchronous, keeps
//  the grant-in-System-Settings flow live with no flash).
//

import ApplicationServices
import Foundation
import SwiftUI
import Synchronization

/// One-shot cancellation-safe signal for `SettingsUIState.runPrepare()`.
/// Unblocks immediately on task completion, `cancelPrepare()`, OR caller task
/// cancellation even if `AssetInstallationRequest.downloadAndInstall()` stalls
/// and ignores cancellation.
private nonisolated final class PrepareWaitSignal: Sendable {
    private let state = Mutex<(fired: Bool, continuation: CheckedContinuation<Void, Never>?)>((false, nil))

    func wait() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let shouldResume = state.withLock { s -> Bool in
                    if s.fired { return true }
                    s.continuation = continuation
                    return false
                }
                if shouldResume {
                    continuation.resume()
                }
            }
        } onCancel: {
            fire()
        }
    }

    func fire() {
        let cont = state.withLock { s -> CheckedContinuation<Void, Never>? in
            guard !s.fired else { return nil }
            s.fired = true
            let c = s.continuation
            s.continuation = nil
            return c
        }
        cont?.resume()
    }
}

/// The one remedy a permission status has. Kept as a type so the row's single
/// control and its label can never disagree about whether there is an action.
enum PermissionAction: Equatable {
    /// Nothing left to do: render the readout.
    case none
    /// An in-product system prompt exists: ask.
    case allow
    /// Only System Settings can undo it: open the pane.
    case openSettings
}

@Observable @MainActor
final class SettingsUIState {
    // Speech readiness display (locale tags stay plain strings — display
    // only, no logic).
    var languageText = "—"
    var prepareFeedback: String?
    var isPreparing = false
    var prepareProgress: Double?
    var selectedLocaleIdentifier: String? = SpeechLocalePreference.selectedIdentifier()
    var supportedLocales: [Locale] = []
    var installedLocales: [Locale] = []
    // Permissions (typed stored state; nil = not yet read, the honest
    // "Checking…"). Display strings are computed below in exactly one
    // place, so producers and consumers can never disagree on a literal
    // again — typo'd states are unrepresentable, not silent.
    var micPermission: PermissionsManager.MicrophoneStatus?
    var axTrusted = false
    var hasCheckedPermissions = false
    var speechReadiness: SpeechReadiness?
    // Mic devices (moved verbatim from DictationPane).
    var inputDevices: [AudioInputDevice] = []
    var defaultInputUID: String?
    // Speech engine & Cohere Transcribe 2 Nano model lifecycle (hoisted so
    // downloads and progress survive rail navigation and window close).
    var selectedEngine: SpeechEngine = SpeechEngine.current()
    var cohereLanguage: CohereLanguagePreference = CohereLanguagePreference.current()
    var cohereModelState: CohereModelState = .notInstalled
    // Neural Cleanup Tagger v3.1 lifecycle (~30 MB INT8 ModernBERT Core ML).
    var cleanupV3ModelState: CleanupV3ModelState = .notInstalled

    typealias PrepareHandler = @Sendable (@escaping @Sendable (Double?) -> Void) async -> PrepareOutcome
    typealias NetworkConditionProvider = @Sendable () async -> NetworkPathCondition

    private let preparer: SpeechAssetPreparer
    private let permissions: PermissionsManager
    private let cohereModels: CohereModelManager?
    private let cleanupV3Models: CleanupV3ModelManager?
    private let airPodsStereo: AirPodsStereoService?
    private let onSpeechEngineChanged: (@Sendable (SpeechEngine) -> Void)?
    private let prepareHandler: PrepareHandler
    private let networkConditionProvider: NetworkConditionProvider
    private let stallHintDelayNanoseconds: UInt64
    private var speechRefreshTask: Task<Void, Never>?
    private var cohereObserveTask: Task<Void, Never>?
    private var cleanupV3ObserveTask: Task<Void, Never>?
    private var axObserveTask: Task<Void, Never>?
    private var axPollTask: Task<Void, Never>?
    private var speechRefreshGeneration = 0
    private var prepareTask: Task<Void, Never>?
    private var prepareStallTask: Task<Void, Never>?
    private var prepareSignal: PrepareWaitSignal?
    private var prepareGeneration = 0
    private var micRefreshGeneration = 0
    private var hasLoadedOnce = false
    private var lastHeavyRefresh: Date?
    private static let activationRefreshInterval: TimeInterval = 30

    init(
        preparer: SpeechAssetPreparer,
        permissions: PermissionsManager,
        cohereModels: CohereModelManager? = nil,
        cleanupV3Models: CleanupV3ModelManager? = nil,
        airPodsStereo: AirPodsStereoService? = nil,
        onSpeechEngineChanged: (@Sendable (SpeechEngine) -> Void)? = nil,
        prepareHandler: PrepareHandler? = nil,
        networkConditionProvider: NetworkConditionProvider? = nil,
        stallHintDelayNanoseconds: UInt64 = 15_000_000_000
    ) {
        self.preparer = preparer
        self.permissions = permissions
        self.cohereModels = cohereModels
        self.cleanupV3Models = cleanupV3Models
        self.airPodsStereo = airPodsStereo
        self.onSpeechEngineChanged = onSpeechEngineChanged
        self.prepareHandler = prepareHandler ?? { onProgress in
            await preparer.prepareDefaultWithOutcome(onProgress: onProgress)
        }
        self.networkConditionProvider = networkConditionProvider ?? {
            await preparer.currentNetworkCondition()
        }
        self.stallHintDelayNanoseconds = stallHintDelayNanoseconds
        if let cohereModels {
            self.cohereObserveTask = Task { [weak self] in
                let stream = await cohereModels.stateUpdates()
                for await newState in stream {
                    guard !Task.isCancelled, let self else { break }
                    self.cohereModelState = newState
                }
            }
        }
        if let cleanupV3Models {
            self.cleanupV3ObserveTask = Task { [weak self] in
                let stream = await cleanupV3Models.stateUpdates()
                for await newState in stream {
                    guard !Task.isCancelled, let self else { break }
                    self.cleanupV3ModelState = newState
                }
            }
        }
        // Observe macOS Accessibility TCC changes in real time so granting or
        // revoking trust in System Settings updates Dictation and Privacy panes
        // immediately, even while Settings sits side-by-side in the background.
        self.axObserveTask = Task { [weak self] in
            let notifications = DistributedNotificationCenter.default().notifications(
                named: NSNotification.Name("com.apple.accessibility.api")
            )
            for await _ in notifications {
                guard !Task.isCancelled, let self else { break }
                self.refreshPermissions()
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { break }
                self.refreshPermissions()
            }
        }
    }

    isolated deinit {
        prepareSignal?.fire()
        prepareSignal = nil
        speechRefreshTask?.cancel()
        cohereObserveTask?.cancel()
        cleanupV3ObserveTask?.cancel()
        axObserveTask?.cancel()
        axPollTask?.cancel()
        prepareTask?.cancel()
        prepareStallTask?.cancel()
    }

    /// Refreshes permissions, microphones, and speech readiness without
    /// resetting existing values to `nil` (so revisiting never flashes
    /// "Checking…" while reopened/activated windows stay live).
    func ensureLoaded() {
        let engine = SpeechEngine.current()
        if selectedEngine != engine { selectedEngine = engine }
        let lang = CohereLanguagePreference.current()
        if cohereLanguage != lang { cohereLanguage = lang }
        refreshPermissions()
        guard !hasLoadedOnce else { return }
        hasLoadedOnce = true
        lastHeavyRefresh = Date()
        refreshMicrophones()
        refreshSpeechInBackground()
        refreshCohereModelState()
        refreshCleanupV3ModelState()
    }

    /// Lightweight activation refresh when returning from another app (e.g.
    /// System Settings): always re-reads fast synchronous permissions so
    /// Microphone / Accessibility grants appear immediately, and only re-runs
    /// heavier HAL / Speech / disk probes when stale or never loaded.
    func refreshOnActivate() {
        refreshPermissions()
        let engine = SpeechEngine.current()
        if selectedEngine != engine { selectedEngine = engine }
        let lang = CohereLanguagePreference.current()
        if cohereLanguage != lang { cohereLanguage = lang }

        let now = Date()
        let isStale = lastHeavyRefresh.map { now.timeIntervalSince($0) >= Self.activationRefreshInterval } ?? true
        if !hasLoadedOnce || isStale || inputDevices.isEmpty || speechReadiness == nil {
            hasLoadedOnce = true
            lastHeavyRefresh = now
            refreshMicrophones()
            if speechReadiness == nil || isStale {
                refreshSpeechInBackground()
            }
            refreshCohereModelState()
            refreshCleanupV3ModelState()
        }
    }

    func setSpeechEngine(_ engine: SpeechEngine) {
        selectedEngine = engine
        SpeechEngine.set(engine)
        onSpeechEngineChanged?(engine)
    }

    func setCohereLanguage(_ preference: CohereLanguagePreference) {
        cohereLanguage = preference
        CohereLanguagePreference.set(preference)
    }

    func refreshCohereModelState() {
        guard let cohereModels else { return }
        Task {
            let state = await cohereModels.refreshStateFromDisk()
            if self.cohereModelState != state {
                self.cohereModelState = state
            }
        }
    }

    func startOrResumeCohereDownload() {
        guard let cohereModels else { return }
        Task { await cohereModels.startOrResumeDownload() }
    }

    func cancelCohereDownload() {
        guard let cohereModels else { return }
        Task { await cohereModels.cancelDownload() }
    }

    func deleteCohereModel() {
        guard let cohereModels else { return }
        Task { await cohereModels.deleteModel() }
    }

    func refreshCleanupV3ModelState() {
        guard let cleanupV3Models else { return }
        Task {
            let state = await cleanupV3Models.refreshStateFromDisk()
            if self.cleanupV3ModelState != state {
                self.cleanupV3ModelState = state
            }
        }
    }

    func startCleanupV3Download() {
        guard let cleanupV3Models else { return }
        Task { await cleanupV3Models.startDownload() }
    }

    func cancelCleanupV3Download() {
        guard let cleanupV3Models else { return }
        Task { await cleanupV3Models.cancelDownload() }
    }

    func deleteCleanupV3Model() {
        guard let cleanupV3Models else { return }
        Task { await cleanupV3Models.deleteModel() }
    }

    func refreshSpeechInBackground() {
        guard speechRefreshTask == nil else { return }
        startSpeechRefreshTask()
    }

    func refreshPermissions() {
        let mic = permissions.microphoneStatus()
        if micPermission != mic { micPermission = mic }
        let ax = AXIsProcessTrusted()
        if axTrusted != ax { axTrusted = ax }
        if !hasCheckedPermissions { hasCheckedPermissions = true }
    }

    /// Short-lived poll after opening System Settings → Accessibility so the
    /// UI flips as soon as macOS updates TCC trust, even if the distributed
    /// notification is delayed or Settings stays in the background.
    func startAccessibilityTrustPolling() {
        axPollTask?.cancel()
        axPollTask = Task { [weak self] in
            for _ in 0..<30 {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { break }
                self.refreshPermissions()
                if self.axTrusted { break }
            }
        }
    }

    func refreshMicrophones() {
        micRefreshGeneration &+= 1
        let generation = micRefreshGeneration
        Task.detached(priority: .userInitiated) { [weak self] in
            let devices = MicrophoneSelector.inputDevices()
            let defaultUID = MicrophoneSelector.defaultInputUID()
            await MainActor.run {
                guard let self, self.micRefreshGeneration == generation else { return }
                if self.inputDevices != devices {
                    self.inputDevices = devices
                }
                if self.defaultInputUID != defaultUID {
                    self.defaultInputUID = defaultUID
                }
            }
        }
    }

    func selectLocale(_ identifier: String?) {
        guard !isPreparing else { return }
        let previous = selectedLocaleIdentifier
        SpeechLocalePreference.setSelectedIdentifier(identifier)
        selectedLocaleIdentifier = SpeechLocalePreference.selectedIdentifier()
        prepareFeedback = nil
        if selectedLocaleIdentifier != previous {
            speechReadiness = nil
        }
        restartSpeechRefreshInBackground()
    }

    func refreshSpeech() async {
        let task = restartSpeechRefreshTask()
        await task.value
    }

    private func restartSpeechRefreshInBackground() {
        _ = restartSpeechRefreshTask()
    }

    @discardableResult
    private func restartSpeechRefreshTask() -> Task<Void, Never> {
        speechRefreshTask?.cancel()
        speechRefreshTask = nil
        return startSpeechRefreshTask()
    }

    @discardableResult
    private func startSpeechRefreshTask() -> Task<Void, Never> {
        speechRefreshGeneration += 1
        let generation = speechRefreshGeneration
        let task = Task { [weak self] in
            defer {
                if let self, self.speechRefreshGeneration == generation {
                    self.speechRefreshTask = nil
                }
            }
            await self?.performSpeechRefresh(generation: generation)
        }
        speechRefreshTask = task
        return task
    }

    private func performSpeechRefresh(generation: Int) async {
        let selected = SpeechLocalePreference.selectedIdentifier()
        if selectedLocaleIdentifier != selected {
            selectedLocaleIdentifier = selected
        }
        let available = await preparer.availableLocales()
        guard !Task.isCancelled, generation == speechRefreshGeneration else { return }

        let nextSupported = SpeechLocalePreference.dedupedSortedLocales(available.supported)
        let nextInstalled = SpeechLocalePreference.dedupedSortedLocales(available.installed)
        if supportedLocales != nextSupported { supportedLocales = nextSupported }
        if installedLocales != nextInstalled { installedLocales = nextInstalled }

        let requested = SpeechLocalePreference.effectiveLocale()
        let report = await preparer.status(locale: requested)
        guard !Task.isCancelled, generation == speechRefreshGeneration else { return }

        let names = SpeechLocalePreference.displayNames(for: supportedLocales)
        let nextLanguageText: String
        if let resolved = report.resolved {
            let resolvedTag = resolved.identifier(.bcp47)
            nextLanguageText = names[resolvedTag] ?? SpeechLocalePreference.displayName(for: resolved)
        } else {
            nextLanguageText = SpeechLocalePreference.displayName(for: requested)
        }
        if languageText != nextLanguageText { languageText = nextLanguageText }
        if speechReadiness != report.readiness { speechReadiness = report.readiness }
    }

    func runPrepare() async {
        guard !isPreparing else { return }
        prepareGeneration += 1
        let generation = prepareGeneration
        let targetIdentifier = selectedLocaleIdentifier
        isPreparing = true
        prepareProgress = nil
        prepareFeedback = nil

        let constrainedNote = "Low Data Mode is on — macOS may pause speech downloads."
        let stallNote = "Waiting on macOS to start the download…"

        let condition = await networkConditionProvider()
        guard !Task.isCancelled, generation == prepareGeneration, isPreparing else {
            if generation == prepareGeneration {
                isPreparing = false
            }
            return
        }
        if condition == .constrained {
            prepareFeedback = constrainedNote
        }

        prepareStallTask?.cancel()
        if condition != .constrained && stallHintDelayNanoseconds > 0 {
            let delay = stallHintDelayNanoseconds
            prepareStallTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: delay)
                guard !Task.isCancelled, let self,
                      self.prepareGeneration == generation,
                      self.isPreparing,
                      self.prepareProgress == nil,
                      self.prepareFeedback == nil
                else { return }
                self.prepareFeedback = stallNote
            }
        } else {
            prepareStallTask = nil
        }

        let signal = PrepareWaitSignal()
        prepareSignal?.fire()
        prepareSignal = signal

        let handler = prepareHandler
        let task = Task { [weak self] in
            defer { signal.fire() }
            let outcome = await handler { [weak self] progress in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.prepareGeneration == generation,
                          self.isPreparing,
                          self.selectedLocaleIdentifier == targetIdentifier
                    else { return }
                    self.prepareProgress = progress
                    if let progress, progress > 0 {
                        self.prepareStallTask?.cancel()
                        self.prepareStallTask = nil
                        if self.prepareFeedback == constrainedNote || self.prepareFeedback == stallNote {
                            self.prepareFeedback = nil
                        }
                    }
                }
            }

            guard let self, self.prepareGeneration == generation else { return }
            self.prepareStallTask?.cancel()
            self.prepareStallTask = nil
            self.prepareTask = nil
            self.prepareProgress = nil

            if !Task.isCancelled, self.selectedLocaleIdentifier == targetIdentifier {
                switch outcome {
                case .cancelled:
                    self.prepareFeedback = nil
                case .prepared, .alreadyPrepared, .failed:
                    self.prepareFeedback = outcome.summary
                }
            } else if self.selectedLocaleIdentifier == targetIdentifier {
                self.prepareFeedback = nil
            }

            // P3: preparing a language changes installed state — the press-path
            // snapshot must requery next time (success or failure; a failed
            // prepare changes nothing, and requerying once is harmless).
            LocaleSnapshotCache.shared.invalidate()
            await self.refreshSpeech()
            if self.prepareGeneration == generation {
                self.isPreparing = false
                if self.prepareSignal === signal {
                    self.prepareSignal = nil
                }
            }
        }
        prepareTask = task

        await withTaskCancellationHandler {
            await signal.wait()
        } onCancel: {
            signal.fire()
            task.cancel()
            Task { @MainActor [weak self] in
                guard let self, self.prepareGeneration == generation else { return }
                self.cancelPrepare()
            }
        }
    }

    func cancelPrepare() {
        prepareGeneration += 1
        prepareStallTask?.cancel()
        prepareStallTask = nil
        prepareTask?.cancel()
        prepareTask = nil
        prepareProgress = nil
        prepareFeedback = nil
        isPreparing = false
        let sig = prepareSignal
        prepareSignal = nil
        sig?.fire()
    }

    /// Just-in-time mic grant for the Allow buttons (moved from panes).
    /// Asks only on user gesture — never speculatively.
    func ensureMicrophoneGrant() async -> Bool {
        await permissions.ensureMicrophone()
    }

    /// Apple's blessed prompt: opens System Settings at the Accessibility
    /// page itself when untrusted, no-ops when trusted. Verified in the
    /// macOS 27 headers (10.9+); no raw Settings URLs.
    func requestAccessibilityPrompt() {
        _ = AXIsProcessTrustedWithOptions([
            PermissionsManager.axPromptKey: true,
        ] as CFDictionary)
    }

    // MARK: - Derived (pure over typed state — unit-tested)

    /// Display strings, derived in exactly one place with byte-identical
    /// copy. Views read these (unchanged call sites); logic below reads
    /// the typed state. Nil stored state renders the honest pendings.
    var micText: String {
        switch micPermission {
        case .granted: "Allowed"
        case .denied: "Denied"
        case .notDetermined: "Not asked yet"
        case nil: "Checking…"
        }
    }

    /// The pill's label where an action exists: the state where there is
    /// nothing to do, one word that invites the press where there is. A pill
    /// that says "Denied" does not look like a way out; "Allow" does, and the
    /// press still does the right thing per state (prompt or System Settings).
    var micActionText: String {
        switch micAction {
        case .none: micText
        case .allow, .openSettings: "Allow"
        }
    }

    /// Accessibility has no in-product prompt path from this row: pressing
    /// routes to the Privacy pane. One word, same as the mic.
    var axActionText: String { "Allow" }

    var readinessText: String {
        guard let readiness = speechReadiness else { return "Checking…" }
        return readiness.errorDescription ?? "Ready"
    }

    var micAllowed: Bool { micPermission == .granted }

    /// What the mic row's single control can do. `.none` still renders the
    /// readout ("Allowed", or "Checking…" before the first read) — a button
    /// never appears before the state is known.
    var micAction: PermissionAction {
        switch micPermission {
        case .granted: .none
        case .notDetermined: .allow
        case .denied: .openSettings
        case nil: .none
        }
    }

    /// The colour behind `micActionText`: green allowed, amber denied,
    /// grey when not yet read (`nil`) or not yet asked.
    var micTone: OtoStatus.Tone {
        switch micPermission {
        case .granted: .ok
        case .notDetermined, nil: .idle
        case .denied: .warn
        }
    }

    var micDeniedGuidance: String? {
        micPermission == .denied
            ? "Allow it in System Settings → Privacy & Security → Microphone."
            : nil
    }

    /// Typed end-to-end: no dependency on Apple wording (the old compare
    /// read `errorDescription ?? "Ready"` output as a string).
    var speechReady: Bool { speechReadiness == .ready }

    var currentInputName: String {
        inputDevices.first(where: { $0.uid == defaultInputUID })?.name ?? "System default"
    }

    func reconcileAirPodsStereo() {
        airPodsStereo?.reconcile()
    }
}
