//
//  OtoApp.swift
//  Oto
//
//  Created by Daniel Girma on 19/09/2026.
//

import AppKit
import SwiftUI
import Synchronization

/// Restores the persisted Dock visibility once NSApplication exists.
/// NSApp is nil in App.init (crash-proven 2026-09-21), so this lives in
/// the delegate — silent on failure by design: Regular remains and the
/// stored pref is untouched for next launch (apply writes only on success).
final class DockRestoreDelegate: NSObject, NSApplicationDelegate {
    /// Owned by OtoApp (set in init, before launch finishes). The delegate
    /// carries it because scenes cannot trigger first-launch presentation:
    /// no Oto view instantiates at launch to call `openWindow` from.
    static var onboarding: OnboardingWindowController?
    static var settings: OtoSettingsWindowController?
    static var dispatch: ShortcutDispatch?
    static var airPodsStereo: AirPodsStereoService?
    static var history: HistoryStore?
    private var wakeObserver: NSObjectProtocol?

    /// Quit during dictation must not leave the Mac muted. The launch
    /// backstop already heals this on next start, but the person may not
    /// relaunch — restore synchronously before the process goes.
    func applicationWillTerminate(_ notification: Notification) {
        // Flush any open Settings pane edits (e.g. Custom Transform prompt) on Cmd+Q.
        NotificationCenter.default.post(name: .otoSettingsWindowWillHide, object: nil)
        if let history = Self.history, history.hasPendingSaves {
            // Flush any background history write before the process exits.
            // Pump the main run loop briefly so the MainActor task can finish.
            let finished = Mutex(false)
            Task { @MainActor in
                await history.flushPendingSaves()
                finished.withLock { $0 = true }
            }
            let deadline = Date().addingTimeInterval(1.5)
            while !finished.withLock({ $0 }) && Date() < deadline {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
            }
        }
        MediaDuck.restoreIfCrashed()
        Self.airPodsStereo?.shutdownSync()
        // If the user quits or macOS TCC triggers "Quit & Reopen" while
        // onboarding is open, windowWillClose is never called — persist seen
        // when the user already reached the permission step so relaunching
        // after granting permissions never traps them in onboarding.
        if Self.onboarding?.isPresented == true,
           OnboardingStage.shared.step == OnboardingStage.Step.chapters.last
        {
            OnboardingStore.markSeen()
            OnboardingStore.clearProgress()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !flag else { return true }
        if Self.onboarding?.isPresented == true {
            Self.onboarding?.show(activating: true)
        } else if OnboardingStore.shouldShow() {
            Self.onboarding?.showIfNeeded()
        } else {
            Self.settings?.show()
        }
        return true
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        Self.dispatch?.refreshAvailability()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        _ = DockVisibility.apply(shown: DockVisibility.isShown(), persist: false)
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                Self.dispatch?.refreshAvailability()
            }
        }
#if DEBUG
        OtoProbe.forceAppearance()
        // A developer capture (`OTO_SETTINGS_SHOT`) owns the screen for the
        // shot: onboarding would cover the pane being captured, and the
        // first-run rule below would take the window away mid-walk.
        let probeCapture = OtoProbe.settingsCaptureRequested
#else
        // Probe hooks are dev-only; no capture can be requested in Release.
        let probeCapture = false
#endif
        if !probeCapture {
            Self.onboarding?.showIfNeeded()
        }
#if DEBUG
        OtoProbe.captureIfRequested(onboarding: Self.onboarding)
        OtoProbe.captureSettingsIfRequested(settings: Self.settings)
#endif
        // Product rule: onboarding owns first-run. A restored Settings window
        // (stale Saved Application State, or quit-mid-onboarding) must not
        // stand while onboarding is unfinished — restoration runs before this
        // delegate callback, so any such window already exists to be closed.
        if !probeCapture,
           OnboardingStore.shouldShow(),
           let settings = SettingsWindowLocator.settingsWindow(in: NSApp.windows)
        {
            settings.close()
        }
    }
}

@main
struct OtoApp: App {
    /// Phase 5 wiring: REAL audio + REAL Apple Speech behind the unchanged
    /// coordinator seams, the shortcut dispatch layer, and the native
    /// Settings product (General + Dictation) with a production menu.
    /// Default trigger is right-Option hold-to-talk; trigger config
    /// persists via `ShortcutConfiguration` (loaded in dispatch init).
    /// Fakes stay for tests.
    private let coordinator: DictationCoordinator
    private let dispatch: ShortcutDispatch
    /// Feedback tones (press / stop / failed). One instance, built at launch
    /// so every voice is prepared before the first press — preparing cold on
    /// the press path would cost ~105 ms.
    private let feedbackSounds: FeedbackSoundPlayer
    private let preparer = SpeechAssetPreparer()
    private let cohereModels = CohereModelManager()
    private let cohereSpeech: CohereSpeechService?
    private let cleanupV3Models = CleanupV3ModelManager()
    private let cleanupV3Engine: CleanupV3Engine
    private let airPodsStereo = AirPodsStereoService()
    private let permissions = PermissionsManager()
    private let login: any LoginItemManaging = LiveLoginItemManager()
    // One instance shared by the coordinator pipeline and the menu Retry
    // path — two instances could never diverge in behavior, but one is
    // the honest shape (audit S2).
    private let inserter: RealTextInsertion
    // Slice 6B/6C1: visualizer feed + pill/modal ownership. The level box
    // is forked off the SAME bufferHandler closure as the relay
    // (attaching to the relay would detach speech — single sink).
    private let levelBox: LevelFeedBox
    private let analyzer: AudioLevelAnalyzer
    private let flowController: FlowBarController
    @NSApplicationDelegateAdaptor(DockRestoreDelegate.self) private var dockRestore
    // Phase 6A writing stores. One persistence service; three observable
    // owners passed to Settings. The coordinator receives rule snapshots
    // (values, never store references) and the history sink.
    private let persistence: LocalPersistence
    private let dictionaryStore: DictionaryStore
    private let snippetStore: SnippetStore
    private let historyStore: HistoryStore
    // First-run onboarding window (AppKit-hosted — see
    // OnboardingWindowController for why no SwiftUI scene). Shared with
    // the menu bar re-run entry; single instance, audit S2 rule.
    private let onboarding: OnboardingWindowController
    // Settings UI state (hoisted pane state — mic/speech/permissions load
    // once per app life, never reset by rail navigation; see
    // SettingsUIState). Single instance, audit S2 rule.
    private let settingsUIState: SettingsUIState
    private let settingsWindowController: OtoSettingsWindowController
    // Intelligence service (Slice A: Manual only). One instance, shared by
    // Settings and History; single instance, audit S2 rule. Init does no
    // model contact (availability is read on demand), so construction is
    // safe in every host including UI tests.
    private let polishService: any PolishServing = LivePolishService()
    // E2 transforms: selection grabber + serial runner + three-combo
    // dispatch. One instance each (audit S2 rule); runner never touches
    // dictation state, dispatch never interleaves with recording.
    private let transformRunner: TransformRunner
    private let transformDispatch: TransformDispatch
    // Sparkle + local issue reporting. One updater instance, shared by the
    // menu and About; no network in tests or screenshot probes.
    private let updater: AppUpdater
    private let menuStatus: MenuBarStatus

    init() {
        IssueReporter.install()
#if DEBUG
        // Dev-only AX tree dump (`--ax-dump[=<bundle>|pid]`): prints and
        // exits before any scene, updater, or migration work runs.
        AXDump.runIfRequested()
        // Dev clean slate before migrations/updater (`-OtoCleanSlate`): wipes
        // defaults + support dir and skips sandbox migrations.
        let wipedClean = CleanSlate.wipeIfRequested()
#else
        let wipedClean = false
#endif
        if !wipedClean {
            LocalPersistence.migrateSandboxedStoreIfNeeded()
            MediaDuck.migrateSandboxedFlagIfNeeded()
        }
        MediaDuck.restoreIfCrashed()
        // Capture Sparkle's first-launch marker BEFORE AppUpdater() starts
        // Sparkle (which sets SUHasLaunchedBefore = true during init), so
        // OnboardingWindowController can distinguish returning users from
        // brand-new installs.
        let hadSparkleLaunchedBefore = UserDefaults.standard.bool(forKey: "SUHasLaunchedBefore")
        self.updater = AppUpdater()
        let cleanupV3Engine = CleanupV3Engine(modelManager: cleanupV3Models)
        self.cleanupV3Engine = cleanupV3Engine
        let cleanupModelsRef = cleanupV3Models
        Task {
            await cleanupModelsRef.setWillDeleteHandler { cleanupV3Engine.unload() }
            await cleanupModelsRef.setInstalledHandler { _ in cleanupV3Engine.prewarmIfInstalled() }
            await cleanupModelsRef.waitForInitialInspection()
            if SpeechCleanupSettings.current().neuralCleanupEnabled {
                cleanupV3Engine.prewarmIfInstalled()
            }
        }
        let relay = AudioBufferRelay()
        let levelBox = LevelFeedBox()
        let audio: any AudioCaptureServing
        let speech: any SpeechServing
#if DEBUG
        if DemoDriver.isEnabled {
            let demo = DemoDriver.makeServices()
            audio = demo.audio
            speech = demo.speech
            self.cohereSpeech = nil
        } else {
            audio = AppleAudioCapture(bufferHandler: { buffer in
                relay.receive(buffer)
                levelBox.offer(buffer)
            })
            let appleSpeech = AppleSpeechService(relay: relay)
            let cohereSpeech = CohereSpeechService(
                relay: relay,
                modelManager: cohereModels,
                neuralCleanupActiveProvider: {
                    let settings = SpeechCleanupSettings.current()
                    return settings.neuralCleanupEnabled && cleanupV3Engine.isInstalled
                }
            )
            let models = cohereModels
            Task {
                await models.setWillDeleteHandler { await cohereSpeech.unloadModels(reason: "model deleted") }
                await models.setOptimizeHandler { dir in await cohereSpeech.optimizeAndWarm(modelDir: dir) }
                if SpeechEngine.current() == .cohereNano {
                    await cohereSpeech.prewarmIfInstalled()
                }
            }
            speech = RoutingSpeechService(apple: appleSpeech, cohere: cohereSpeech)
            self.cohereSpeech = cohereSpeech
        }
#else
        audio = AppleAudioCapture(bufferHandler: { buffer in
            relay.receive(buffer)
            levelBox.offer(buffer)
        })
        let appleSpeech = AppleSpeechService(relay: relay)
        let cohereSpeech = CohereSpeechService(
            relay: relay,
            modelManager: cohereModels,
            neuralCleanupActiveProvider: {
                let settings = SpeechCleanupSettings.current()
                return settings.neuralCleanupEnabled && cleanupV3Engine.isInstalled
            }
        )
        let models = cohereModels
        Task {
            await models.setWillDeleteHandler { await cohereSpeech.unloadModels(reason: "model deleted") }
            await models.setOptimizeHandler { dir in await cohereSpeech.optimizeAndWarm(modelDir: dir) }
            if SpeechEngine.current() == .cohereNano {
                await cohereSpeech.prewarmIfInstalled()
            }
        }
        speech = RoutingSpeechService(apple: appleSpeech, cohere: cohereSpeech)
        self.cohereSpeech = cohereSpeech
#endif
        // Insertion experiment (8b Slice 3): hidden A/B seam, read once
        // here. Defaults reproduce today's behavior exactly — the matrix
        // flips values via `defaults write` + relaunch, zero rebuilds.
        let experiment = InsertionExperiment.current()
        let xpSource: SyntheticEventSource =
            experiment.useDefaultEventSource ? .systemDefault : .privateState
        var insertionEvents = InsertionEvents.live
        insertionEvents.postPaste = {
            await InsertionEvents.postFullCommandV(
                key: PasteKeycodeResolver.keyCode(for: "v"), step: experiment.keyStepNs, source: xpSource
            )
        }
        insertionEvents.postCopy = {
            await InsertionEvents.postFullCommandV(
                key: PasteKeycodeResolver.keyCode(for: "c"), step: experiment.keyStepNs, source: xpSource
            )
        }
        insertionEvents.postUndo = {
            await InsertionEvents.postFullCommandV(
                key: PasteKeycodeResolver.keyCode(for: "z"), step: experiment.keyStepNs, source: xpSource
            )
        }
        var insertionTimings = InsertionTimings()
        insertionTimings.keyStep = experiment.keyStepNs
        insertionTimings.restoreDelay = experiment.restoreDelayNs
        let clipboardOwner = SharedClipboardOwner()
        let inserter = RealTextInsertion(
            events: insertionEvents, timings: insertionTimings, clipboardOwner: clipboardOwner
        )
        let persistence = LocalPersistence()
        let dictionaryStore = DictionaryStore(persistence: persistence)
        let snippetStore = SnippetStore(persistence: persistence)
        let historyStore = HistoryStore(persistence: persistence)
        // Feedback tones first: the press cue is played from inside
        // `ShortcutDispatch`, and preparing a player on that path would add
        // ~105 ms cold. Built here, before any trigger is live.
        let feedbackSounds = FeedbackSoundPlayer()
        let airPodsStereoRef = self.airPodsStereo
        DockRestoreDelegate.airPodsStereo = airPodsStereoRef
        airPodsStereoRef.reconcile()

        // Post-paste correction learner: observes manual fixes right after
        // dictation and feeds newly learned rules back into DictionaryStore +
        // DictationCoordinator (box avoids init-order cycle).
        nonisolated final class CoordinatorRef: @unchecked Sendable {
            weak var value: DictationCoordinator?
        }
        let coordinatorBox = CoordinatorRef()
        let correctionWatcher = CorrectionWatcher(
            existingRulesProvider: {
                await MainActor.run { dictionaryStore.rules }
            },
            onLearn: { learned in
                var addedAny = false
                for item in learned {
                    let result = await dictionaryStore.add(
                        spoken: item.spoken,
                        replacement: item.replacement
                    )
                    if case .success = result {
                        addedAny = true
                    }
                }
                if addedAny, let coord = coordinatorBox.value {
                    let freshRules = await MainActor.run { dictionaryStore.rules }
                    await coord.setDictionaryRules(freshRules)
                }
            }
        )
        let mediaDuck = MediaDuck()
        let coordinator = DictationCoordinator(
            audio: audio,
            speech: speech,
            targetService: RealTargetCapture(),
            inserter: inserter,
            history: historyStore,
            mediaDuck: mediaDuck,
            polish: polishService,
            cleanupProvider: { bundleID in EffectiveCleanup.resolve(for: bundleID) },
            speechCleanupProvider: { SpeechCleanupSettings.current() },
            localeProvider: {
                switch SpeechEngine.current() {
                case .appleSpeech:
                    return SpeechLocalePreference.effectiveLocale()
                case .cohereNano:
                    let pref = CohereLanguagePreference.current()
                    return pref.cohereCode.map { Locale(identifier: $0) }
                }
            },
            engineProvider: { SpeechEngine.current() },
            cleanupV3: cleanupV3Engine,
            screenVocabularyProvider: { target, known in
                guard let pid = target.processIdentifier else { return [] }
                return ScreenVocabulary.captureForTarget(pid: pid, excluding: known)
            },
            correctionWatcher: correctionWatcher,
            airPodsStereo: airPodsStereoRef,
            feedback: { cue in
                // Coordinator outcomes hop to the player once, per cue — never
                // per event stream. `play` is synchronous and allocation-free.
                Task { @MainActor in feedbackSounds.play(cue) }
            },
            // The press tone plays over the speakers while the duck is about to
            // zero the output; the coordinator holds the duck for exactly the
            // tone's measured length so the first ~110 ms of it are not all the
            // user ever hears.
            startTone: feedbackSounds.startCueLength
        )
        coordinatorBox.value = coordinator
#if DEBUG
        DemoDriver.driveAuto(coordinator: coordinator)
#endif
        let analyzer = AudioLevelAnalyzer()
        let modalController = NoTargetModalController()
        let permissionController = PermissionModalController()
        let transformRunner = TransformRunner(
            grabber: LiveSelectionGrabber(
                events: insertionEvents, timings: insertionTimings, clipboardOwner: clipboardOwner
            ),
            inserter: inserter,
            targetService: RealTargetCapture(),
            polish: polishService
        )
        let flowController = FlowBarController(
            coordinator: coordinator,
            analyzer: analyzer,
            box: levelBox,
            modal: modalController,
            permission: permissionController,
            runner: transformRunner
        )
        self.coordinator = coordinator
        self.inserter = inserter
        self.levelBox = levelBox
        self.analyzer = analyzer
        self.flowController = flowController
        flowController.start()
        self.persistence = persistence
        self.dictionaryStore = dictionaryStore
        self.snippetStore = snippetStore
        self.historyStore = historyStore
        DockRestoreDelegate.history = historyStore
        self.feedbackSounds = feedbackSounds
        let dispatch = ShortcutDispatch(coordinator: coordinator, sounds: feedbackSounds, mediaDuck: mediaDuck)
        self.dispatch = dispatch
        DockRestoreDelegate.dispatch = dispatch
        // Shortcut layer: Carbon combos + HID tap (Right Command hold
        // default). No NSEvent monitors in the trigger path — they wedge
        // MenuBarExtra menu tracking (bisect-proven, see HIDEventMonitor).
        dispatch.start()
        let transformDispatch = TransformDispatch(
            runner: transformRunner,
            dictationLive: { await !coordinator.state.isTerminal },
            dictationKinds: {
                (dispatch.configuration.hold.kind, dispatch.configuration.handsFree.kind)
            },
            cancelHoldForCombination: { await coordinator.cancelHoldForCombination() },
            setDictationSuspended: { dispatch.setTransformSuspended($0) }
        )
        self.transformRunner = transformRunner
        self.transformDispatch = transformDispatch
        transformDispatch.start()
        // Intelligence one-shot migration + launch prewarm (E1): legacy
        // Slice-B prefs land on the new cleanup keys once; the model warms
        // while cold. Both gated on sync reads — never a download, never a
        // prompt. (The Slice-B tap→coordinator input clock died with the
        // swap race; the HID tap fires nothing now.)
        CleanupMigrator.migrateIfNeeded()
        let launchCleanup = CleanupBehavior.current()
        if launchCleanup.enabled, launchCleanup.level != .none {
            // Prewarm Apple Intelligence after launch returns instead of
            // constructing the model/session synchronously inside init.
            let polish = polishService
            Task.detached(priority: .utility) {
                if polish.availability() == .available {
                    polish.prewarm(job: .cleanup(launchCleanup.level))
                }
            }
        }
        // Hoisted UI state first: onboarding shares it (permissions/speech
        // render from one model, never duplicated per surface).
        let cohereRef = self.cohereSpeech
        nonisolated final class EngineTransitionBox: Sendable {
            let task = Mutex<Task<Void, Never>?>(nil)
        }
        let engineTransitionBox = EngineTransitionBox()
        self.settingsUIState = SettingsUIState(
            preparer: preparer,
            permissions: permissions,
            cohereModels: cohereModels,
            cleanupV3Models: cleanupV3Models,
            airPodsStereo: airPodsStereoRef,
            onSpeechEngineChanged: { engine in
                let prior = engineTransitionBox.task.withLock { slot -> Task<Void, Never>? in
                    let old = slot
                    slot = nil
                    return old
                }
                prior?.cancel()
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        dispatch.refreshAvailability()
                    }
                } else {
                    Task { @MainActor in
                        dispatch.refreshAvailability()
                    }
                }
                guard let cohereRef else { return }
                let next = Task {
                    if engine == .cohereNano {
                        await cohereRef.prewarmIfInstalled()
                    } else {
                        await cohereRef.unloadModels(reason: "switched to Apple Speech")
                    }
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        dispatch.refreshAvailability()
                    }
                }
                engineTransitionBox.task.withLock { $0 = next }
            }
        )
        let settingsRoot = SettingsRoot(
            dispatch: dispatch,
            uiState: settingsUIState,
            login: login,
            coordinator: coordinator,
            dictionary: dictionaryStore,
            snippets: snippetStore,
            history: historyStore,
            polish: polishService,
            transforms: transformDispatch,
            updater: updater
        )
        let settingsController = OtoSettingsWindowController(rootView: settingsRoot)
        self.settingsWindowController = settingsController
        DockRestoreDelegate.settings = settingsController
        let onboarding = OnboardingWindowController(
            dispatch: dispatch,
            uiState: settingsUIState,
            hadSparkleLaunchedBefore: hadSparkleLaunchedBefore
        )
        self.onboarding = onboarding
        DockRestoreDelegate.onboarding = onboarding
        let menuStatus = MenuBarStatus()
        menuStatus.startObserving(coordinator: coordinator)
        self.menuStatus = menuStatus
        // Pre-warm Settings state (permissions, microphones, speech readiness,
        // Cohere model state) off the launch path so opening Settings is instant.
        settingsUIState.ensureLoaded()
        Task {
            // Load dictionary & snippets concurrently FIRST and push them to the
            // coordinator before loading the larger history store so the very
            // first dictation after launch already has rules & snippets active.
            async let dictLoad: Void = dictionaryStore.load()
            async let snippetLoad: Void = snippetStore.load()
            _ = await (dictLoad, snippetLoad)
            await coordinator.setDictionaryRules(dictionaryStore.rules)
            await coordinator.setSnippets(snippetStore.snippets)
            await historyStore.load()
        }
    }

    var body: some Scene {
        MenuBarExtra {
            OtoMenuBarView(
                menuStatus: menuStatus,
                settings: settingsWindowController,
                updater: updater,
                snippets: snippetStore,
                uiState: settingsUIState
            )
        } label: {
            Image("OtoMenubar")
                .renderingMode(.template)
                .accessibilityLabel("Oto")
        }
        .menuBarExtraStyle(.menu)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    settingsWindowController.show()
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            // This window always keeps its navigation column visible.
            // Remove macOS's Show/Hide Sidebar menu command as well as the
            // toolbar toggle removed by SettingsRoot.
            CommandGroup(replacing: .sidebar) {}
        }
    }
}

/// Finds Oto's Settings window among the app's windows. There is no
/// explicit Settings scene ID, so this predicate remains the onboarding
/// guard for a restored settings window. Split out as a pure function of an
/// array of windows so it can be inspected without a scene or run loop.
enum SettingsWindowLocator {
    /// Native Settings scenes use this title in the app's window list.
    nonisolated static let windowTitle = "Settings"

    /// The one Settings window Oto owns, or nil.
    ///
    /// Requires a titled, non-utility, non-panel window whose title is the
    /// scene's own. The onboarding window is AppKit-hosted and titled
    /// ("Welcome to Oto") and every Oto panel (catcher, permission modal) is
    /// an `NSPanel`, so nothing else can match.
    @MainActor static func settingsWindow(in windows: [NSWindow]) -> NSWindow? {
        windows.first { isSettings($0) }
    }

    @MainActor static func isSettings(_ window: NSWindow) -> Bool {
        window.styleMask.contains(.titled)
            && !window.styleMask.contains(.utilityWindow)
            && !(window is NSPanel)
            && window.title == windowTitle
    }
}
