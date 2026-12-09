# Pre-Release Bugfix Plan (Post-`21900fe`)

## Goal
Resolve all empirically verified P0, P1, P2, and P3 bugs discovered during the pre-release audit after commit `21900fe`, while filtering out intentional design choices (false positives), then verify via `xcodebuild test`, `Release` build, and launching the packaged `Oto.app`.

## False Positives Verified & Excluded
1. `EditableFocus.webContentHidesEditable` returning `true` for web descendants — intentional fail-open design for Electron/WebKit composers (e.g. Muse) documented in `EditableFocusCheck.swift:249-260`.
2. `LiveSelectionGrabber` trusting `AXSelectedText == ""` as `.empty` — intentional to prevent VS Code/Cursor/Zed whole-line `Cmd+C` copy when nothing is selected (`SelectionGrabber.swift:89-99`).
3. `PasteboardOwnership.restore([], to:)` clearing clipboard when a >20 MB item was skipped — intentional 20 MB memory cap; clearing Oto's transient text is safer than leaving it on the pasteboard.

## Verified Bugs to Fix

### Batch A — Onboarding, HID Tap, Dictation/Speech Lifecycle & Audio
1. **Fresh-install onboarding skip** (`OtoApp.swift`, `GeneralPane.swift`, `OnboardingWindowController.swift`):
   - Add `persist: Bool = true` to `DockVisibility.apply` and pass `persist: false` on launch restore.
   - Capture `UserDefaults.standard.bool(forKey: "SUHasLaunchedBefore")` in `OtoApp.init()` *before* `AppUpdater()` initializes Sparkle, pass into `OnboardingWindowController`, and add `DockVisibility.defaultsKey` to `ignoredKeys`.
2. **`TapLifetime` `CFRunLoopStop`-before-`CFRunLoopRun` race** (`HIDEventMonitor.swift`):
   - Signal `ready` inside `CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue)` + `CFRunLoopWakeUp(runLoop)` before `CFRunLoopRun()`.
3. **Dead/zombie microphone detection bypassed > 500 ms** (`AudioCaptureService.swift`, `AppleAudioCapture.swift`, `DictationCoordinator.swift`):
   - Track `hasReceivedAudio` (buffer count > 0) in `AppleAudioCapture` and expose `hasReceivedAudio() async -> Bool` on `AudioCaptureServing` (default `true` for fakes). Skip silent-skip when `!hasReceivedAudio` so `speech.finish()` throws `.noAudioCaptured`.
4. **Stale `runPreparation` cleanup & PerfTrace corruption** (`DictationCoordinator.swift`):
   - Call `closePressToReady()` only after `guard currentSessionID == sessionID`.
   - When `currentSessionID != sessionID`, only cancel audio/speech if `currentSessionID == nil`, routed through `teardownTask`.
5. **`AppleSpeechService.prepare()` generation checks** (`AppleSpeechService.swift`):
   - Capture `let gen = sessionGeneration` and verify `sessionGeneration == gen` across `await`s and in `defer`/error cleanup.
6. **`CohereSpeechService` session generation, failed `loadTask` cleanup, memory pressure** (`CohereSpeechService.swift`):
   - Add `sessionGeneration` checked across `prepare()`/`finish()`/`cancel()`.
   - Clear `self.loadTask = nil` on error in `resolveModels()` fallback branch.
   - Do not unload models on `.warning` memory pressure while a session is active; preserve `CancellationError` in `finish()`.
7. **`RoutingSpeechService` session generation** (`RoutingSpeechService.swift`):
   - Guard `activeEngine = nil` in `prepare()` catch and `finish()` defer with a session generation counter.
8. **`CohereModelManager` HTTP 429 & cancel after optimize** (`CohereModelManager.swift`):
   - Map HTTP 429 to `.interrupted` instead of `.fatal`.
   - Check `Task.isCancelled || cancelledByUser` after `onOptimizeModel` before setting `.installed`.

### Batch B — Shortcuts, Insertion, Selection & Focus
9. **Right Option hands-free single-click stop** (`ShortcutDispatch.swift`):
   - Generalize `isHandsFreeSessionActive` single-click-to-stop (and physical-down tracking) to all hold keys, keeping `fnHandsFreeStoppedAt` Globe-echo cooldown for `fn`.
10. **Shortcut recorder cross-suspension & Transform conflict checks** (`DictationPane.swift`, `IntelligencePane.swift`, `ShortcutRecorderField.swift`, `ShortcutDispatch.swift`):
    - Disable inactive `OtoShortcutField` in `DictationPane` while another slot popover is open.
    - Check `TransformShortcuts.load()` conflicts in `ShortcutDispatch.updateSlot`.
    - Fix `ShortcutRecorderField` Tab check to use `.intersection(.deviceIndependentFlagsMask).isEmpty`.
11. **`ChromiumRaceDetector` `Current` symlink + caching, `SmartSpacing` skips `CaretOpaqueApps`, `retryPostToFrontmost` focus re-check, `SelectionGrabber` cancel guard** (`RealTextInsertion.swift`, `SelectionGrabber.swift`).

### Batch C — UI, Storage, Updater & Release Engineering
12. **`OtoSettingsWindowController.show()` deminiaturize** (`SettingsWindowController.swift`).
13. **`FlowBarPanel` & `CatcherSurfaceView` zero-duration animator cancellation** (`FlowBarPanel.swift`, `CatcherSurface.swift`).
14. **`FlowBarController` `isMicDenied()` scoped to dictation states** (`FlowBarController.swift`).
15. **`NoTargetModalController.showFromPill` screen-intersection guard** (`NoTargetModal.swift`).
16. **`LocalPersistence.moveAside` returns `Bool`; `.readError` on failure** (`LocalPersistence.swift`).
17. **`HistoryPane` transparent background & `AboutPane` duplicate `"Version"` label** (`HistoryPane.swift`, `AboutPane.swift`).
18. **`AppUpdater` Sparkle delegate selector, remove `UserDefaults` pollution in disabled mode, benign error filtering in `didFinishUpdateCycleFor`, `sessionInProgress` guard, Swift 6 warning fix** (`AppUpdater.swift`).
19. **`IssueReporter.install()` idempotency** (`IssueReporter.swift`).
20. **CI & Release script fixes** (`.github/workflows/ci.yml`, `Scripts/release.sh`, `Oto.xcodeproj/xcshareddata/xcschemes/Oto.xcscheme`).

## Verification
- `xcodebuild test -scheme Oto -destination 'platform=macOS'` (all tests pass, 0 warnings in app target).
- `xcodebuild -scheme Oto -configuration Release -destination 'platform=macOS' build` (0 warnings/errors).
- Launch built `Oto.app` and verify it runs cleanly.
