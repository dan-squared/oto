# Oto Runtime Speed (10x+ Across Subsystems) & Comprehensive Bug-Fix Plan

## Goal

Achieve **10x+ runtime speed / latency / CPU / memory improvements across every major subsystem** of Oto (Speech/CoreML, Audio, NLP/Cleanup/Polish, Coordinator/Hotkeys/Insertion, Flow Bar/Live Preview GPU rendering, Settings/Onboarding/Storage) **without sacrificing transcription accuracy, cleanup quality, reliability, or architectural cleanliness** — while systematically fixing **all verified codebase, concurrency, memory-safety, data-loss, and UI/UX bugs** found in the full-codebase audit.

---

## Spec & Source References

- `AGENTS.md` (workspace engineering constraints, local SDK rules, plan-before-execute)
- `plan/live-preview-flawless-flow-v2.md`, `plan/live-preview-stability-and-zero-flicker.md`
- Verified benchmark baselines in `.context/tmp/perf-after-verified.json` and `.context/artifacts/oto-perf/index.html`
- Full source audit across all ~130 Swift files (~47.7k LOC) in `Oto/`

---

## Facts Verified Against Local SDK (`MacOSX27.2.sdk`, Xcode 27.2 / `27B52`)

- **CoreML (`CoreML.framework/Headers/`)**:
  - `MLMultiArray.dataPointer` is `API_DEPRECATED` (`MLMultiArray.h:53`); `withUnsafeBytes` / `withUnsafeMutableBytes` must be used to synchronize IOSurface-backed ANE outputs.
  - `MLMultiArray.init(pixelBuffer:shape:)` (`MLMultiArray.h:178`) + `MLPredictionOptions.outputBackings` (`MLPredictionOptions.h:89`, macOS 11.0+) allow pre-allocated `CVPixelBuffer`-backed (`kCVPixelFormatType_OneComponent16Half`, IOSurface-backed) FP16 ping-pong KV caches that stay 100% ANE-resident with zero per-step `IOSurfaceCreate` churn.
  - `MLModel.predictionFromFeatures:options:completionHandler:` is `API_AVAILABLE(macos(14.0))` (`MLModel.h:98-102`).
- **Speech (`Speech.framework/Modules/Speech.swiftmodule/arm64e-apple-macos.swiftinterface`)**:
  - `SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith:considering:)` (`:255`) exists and can align with the microphone's natural format to reduce/avoid resampling.
- **Accessibility (`HIServices.framework/Headers/AXUIElement.h:244`)**:
  - `AXUIElementCopyMultipleAttributeValues` (`macOS 10.4+`) batches multiple AX attribute reads into a single cross-process Mach IPC.
- **AppKit / QuartzCore**:
  - `NSGlassEffectView.Style` has `.regular` and `.clear` (`NSGlassEffectView.h:14-19`, macOS 26.0+); `NSGlassEffectView` warns that only `contentView` is guaranteed proper z-order relative to the glass effect (`:27`).
  - `CADisplayLink.preferredFrameRateRange` (`CADisplayLink.h:100`) is available on macOS.
  - `NSWindow.didChangeOcclusionStateNotification` is available to pause 60fps animations when occluded.

---

## Assumptions Questioned

1. **Does `1bc9166`'s "16.7x aggregate" mean runtime optimization is done?**
   - **No.** `1bc9166` optimized several isolated CPU micro-benchmarks (and accidentally regressed `SpeechCleanupEngine.clean` by `+23.4%`). Real end-to-end latency (press-to-ready, release-to-paste, Cohere cold start + streaming mel/decoder churn, Apple Intelligence TTFT, Flow Bar 120 Hz CoreText/mask GPU cost, Onboarding 60 fps CPU, and dictionary/vocabulary per-utterance rebuilds) still has **multiple 5x–50x bottlenecks**.
2. **Are any of these speedups trading away quality or safety?**
   - **No.** Every optimization below is mathematically/behaviorally lossless (incremental exact STFT frames, zero-alloc identical CoreML tensors, cached immutable dictionaries/CRF graphs, batched identical AX reads, skipping dead sleeps/allocations, GPU hardware clipping instead of redundant offscreen alpha masks).
3. **Should `SettingsWindowController` be rewritten to a native SwiftUI `Settings` scene right now?**
   - **Deferred / Open Question.** `AGENTS.md` mentions a native `Settings` scene, while recent releases (`21900fe`, `b51a462`, `562a218`) deliberately shipped a frosted custom `OtoSettingsWindowController`. This plan fixes the concrete lifecycle bugs in `OtoSettingsWindowController` (`show(pane:)` cold-open drop, `onDisappear` flush) without tearing down the shipped Settings design unless explicitly requested.

---

## Phased Execution Plan

### Phase 1 — Critical Crashes, Memory Safety, Data/Clipboard Loss & Concurrency Bugs (Zero Risk, Highest Urgency)

Fix all verified crashes, use-after-free bugs, continuation hangs, silent truncation, and clipboard/text corruption first:

| # | Bug | Files | Exact Change |
|---|---|---|---|
| 1.1 | **Use-after-free in CoreAudio Bluetooth HAL** | `Oto/Services/AirPodsStereoService.swift:102-124` | Wrap `AudioObjectSetPropertyData` in `withExtendedLifetime(dict)` and use `MemoryLayout<Unmanaged<CFDictionary>?>.size`. |
| 1.2 | **Fatal `Double.infinity` trap on 0 Hz BT audio** | `Oto/Support/BufferConverter.swift:46-48` | Guard `inputFormat.sampleRate > 0 && format.sampleRate > 0` and `rawEstimate.isFinite && rawEstimate > 0` before `AVAudioFrameCount(...)`. |
| 1.3 | **Force-unwrapped `NSApp` crash during `OtoApp.init()`** | `Oto/UI/Scratchpad/NoTargetModal.swift:183-185` | Use `NSApp?.effectiveAppearance ?? NSAppearance.currentDrawing()`. |
| 1.4 | **Raw `U+E000` sentinel leaked into user text on reversals of URL/email/path/code** | `Oto/Services/SpeechCleanupEngine.swift:500-529` | Treat `\u{E000}...\u{E001}` sentinels as atomic tokens in `tokenizeWords` / `isWordChar`. |
| 1.5 | **`WritingPolishService` overwrites user text with truncated partial on mid-stream error** | `Oto/Services/WritingPolishService.swift:592-600, 929-964` | Propagate errors via `AsyncThrowingStream` (or `.partial`/`.completed` enum) so `racePolishText` returns `nil` on any stream error. |
| 1.6 | **`CleanupV3OnceGate` continuation leak/hang on cancel race + stale `loadedFlag` after memory pressure** | `Oto/Services/CleanupV3/CleanupV3Engine.swift:102-136, 281, 375-387` | Invoke `onCancel()` immediately when `attach()` sees `alreadySettled == true`; remove vestigial empty `Task.detached`; clear `loadedFlag` in `startMemoryPressureObserver()`. |
| 1.7 | **Silent >35 s audio truncation in Cohere streaming window advance + unsynchronized `logits.dataPointer` + 100% conversion failure silent empty return** | `Oto/Services/CohereSpeechService.swift:330-370, 537-560`; `Oto/Services/AppleSpeechService.swift:363-375`; `Oto/Services/Cohere/CoherePipeline.swift:1543-1551, 1678-1687` | Clamp `windowEnd = min(snap.samples.count, CohereAsrConfig.maxSamples)`; wrap `logits` reads in `logits.withUnsafeBytes` with stride check; count `convFail` as lost buffers in `finish()`. |
| 1.8 | **Phantom un-cancellable hands-free recording + `route(.reset)` FIFO/Escape deadlock + `finalizeSession` cancel-wins race** | `Oto/Services/ShortcutDispatch.swift:696, 762-771, 799, 804`; `Oto/Coordinator/DictationCoordinator.swift:1038-1074` | Replace stop-path `toggleHandsFree()` with `finish(ctx.id)`; align `route(.reset)` with `case .finish`; set terminal `state` + `recovery` before `await restoreMedia(...)`. |
| 1.9 | **Permanent clipboard wipe on >20 MB / promised files + overlapping dictation/transform clipboard clobber + dead `caretOnlyRestoreFloorNs`** | `Oto/Services/PasteboardOwnership.swift:150-208`; `Oto/Services/RealTextInsertion.swift:767-775, 884-888, 1072-1117`; `Oto/Services/SelectionGrabber.swift:118-143` | Track `wasTruncatedOrSkipped` on `PasteboardSnapshot` so restore never wipes uncaptured clipboards; share clipboard ownership between `RealTextInsertion` and `LiveSelectionGrabber`; wire `caretOnlyRestoreFloorNs` for caret-only landings. |
| 1.10 | **Strong retain cycles & continuation leaks (`NoTargetModalController`, `ShortcutCapturePopover`, `SettingsUIState`, `MenuBarStatus`)** | `Oto/UI/Scratchpad/NoTargetModal.swift:138-177, 487`; `Oto/Settings/ShortcutRecorderField.swift:372-385, 549-561, 822-834`; `Oto/Settings/SettingsUIState.swift:71-143, 404-463`; `Oto/UI/OtoMenuBarView.swift:22-42` | Break hosting/controller cycle via separate `@Observable` state; use `[weak box]` in local `NSEvent` monitors; add `isolated deinit` + eliminate `prepareContinuation` in `SettingsUIState`; move `guard let self` inside `for await` + add `deinit` in `MenuBarStatus`. |

---

### Phase 2 — Speech, Audio & CoreML 10x+ Runtime Speedups + Reliability Fixes

| # | Optimization / Fix | Files | Expected Impact |
|---|---|---|---|
| 2.1 | **Fix Cohere 2x cold-start double model load** (`resolveModels` caches `models` before checking `Task.isCancelled`) | `Oto/Services/CohereSpeechService.swift:625-667` | **2x faster Cohere cold start**, eliminates 530 MB duplicate ANE load |
| 2.2 | **Eliminate doomed streaming pass on key-up + reuse exact-length streaming decode** (`stopStreaming()` before `drainReleaseTail()`, `Task.checkCancellation()` before mel/encoder, exact-sample-count result cache) | `Oto/Services/CohereSpeechService.swift:315-415, 515-596`; `Oto/Services/Cohere/CoherePipeline.swift:877-941, 1377`; `Oto/Coordinator/DictationCoordinator.swift:878-930` | **1.8x–2.5x faster post-release finalize** (eliminates 150–400 ms wasted ANE pass) |
| 2.3 | **Tail-only RMS gating + incremental STFT/mel cache + single reusable `[1, 128, 3500]` encoder `MLMultiArray`** (+ `vDSP_vsma` preemphasis, folded 0.5 window scale) | `Oto/Services/CohereSpeechService.swift:90-129, 523-532`; `Oto/Services/Cohere/CoherePipeline.swift:100-343, 1355-1376` | **~100x less silence memcpy**, **10x–50x faster streaming mel** (bit-for-bit identical) |
| 2.4 | **Zero-alloc ANE-resident ping-pong `CVPixelBuffer` KV cache `outputBackings` + drop redundant `MLFeatureValue` wrapping + vectorized FP16 argmax + incremental repetition/n-gram penalty state + non-blocking prediction** | `Oto/Services/Cohere/CoherePipeline.swift:1377, 1428-1593, 1693-1765` | **1.5x–3x lower decode overhead**, eliminates ~2,200 kernel `IOSurface` allocs/window & cooperative thread starvation |
| 2.5 | **Overlap `audio.start()` and `speech.prepare()` concurrently + cache Apple Speech `(installed, status, bestFormat)` + align format via `bestAvailableAudioFormat(compatibleWith:considering:)`** | `Oto/Coordinator/DictationCoordinator.swift:647-682`; `Oto/Services/AppleSpeechService.swift:199-329`; `Oto/Support/LocaleSnapshotCache.swift:27-71`; `Oto/Services/SpeechAssetPreparer.swift:108-182` | **3x–5x faster Apple Speech press-to-ready** (~110–250 ms → ~20–40 ms) + fixes `SpeechAssetPreparer` vs `SpeechReadinessMapper` loop |
| 2.6 | **Audio pipeline hygiene & bugs**: per-session generation token in `AudioBufferRelay`; reuse scratch `AVAudioPCMBuffer` in `BufferConverter`; fix `AppleAudioCapture.restart()` tap removal, config-observer loss, `noteBufferPeak` ordering & optional `engine`; fix `AirPodsStereoService` stale `engagedTarget`, async `noteDictationStarted()`, sync `releaseForSleep()`; fix `CohereStreamingStabilizer` CJK spaceless handling, `quietestWindowStart` off-by-one, `CohereModelManager` progress monotonicity & `totalWritten` lock, `ReleaseTailPolicy` `preReleaseQuietMs` | `Oto/Support/AudioBufferRelay.swift`, `BufferConverter.swift`, `Oto/Services/AppleAudioCapture.swift`, `AirPodsStereoService.swift`, `Cohere/CohereStreamingStabilizer.swift`, `CohereModelManager.swift`, `ReleaseTailPolicy.swift`, `AppleSpeechService.swift:408` | Eliminates audio races, BT flap stalls, CJK spacing corruption, and `ReleaseTailPolicy` fast-path defeat |

---

### Phase 3 — NLP, Cleanup, Polish & Transcript Pipeline 10x+ Speedups + Accuracy Bugs

| # | Optimization / Fix | Files | Expected Impact |
|---|---|---|---|
| 3.1 | **Eliminate per-dictation `NSDataDetector` & regex recompilation** (fix `DictionaryStore.applyDictionaryRules` + narrow `TranscriptPipeline` `":"` guard to `"://"` / `"mailto:"`) | `Oto/Storage/DictionaryStore.swift:131-136, 198-255, 430-521`; `Oto/Services/TranscriptPipeline.swift:35-49, 189-211, 418-436` | **10x–50x faster dictionary application**; also fixes `pathRegex` leading boundary bug (`ci/cd`, `n/a`, `yes/no`) |
| 3.2 | **Cache static user-dictionary indexes on `TranscriptPipeline`** (`SoundAlikeVocabulary`, `TechTermsCorrector`, `CleanupV3ProtectedTerms`, `CompoundVocabulary`) + banded Damerau-Levenshtein with scratch buffers + in-place `soundKeyFromASCII` + fix `TechTermsCorrector` `b == 0x2E` fast-skip | `Oto/Services/SoundAlikeVocabulary.swift`, `TechTermsCorrector.swift`, `TranscriptPipeline.swift`, `CleanupV3/CleanupV3Engine.swift`, `CleanupV3/CleanupV3Post.swift` | **5x–15x faster post-cleanup** (cuts #1 CPU hotspot `SoundAlikeVocabulary` 2.01 ms → <0.25 ms); fixes `matchCompound` `dist == 0` rejection, `userByLetters` digit/scope corruption, and `"a.p.i. keys"` dot bug |
| 3.3 | **$O(N^2) \to O(1)$ live streaming formatting + fix `SpeechCleanupEngine` `+23.4%` regression** (freeze completed sentences before last terminator in `formatLiveTranscript`; single UTF-8 pass in `repairSpacingAndOrphanPunctuation`) | `Oto/Coordinator/DictationCoordinator.swift:1256-1345`; `Oto/Services/SpeechCleanupEngine.swift:609-626` | **5x–20x lower CPU on long live dictations**; recovers `+23.4%` regression |
| 3.4 | **`CleanupV3` 5x–50x wins**: `CRF.gated` early-exit when Viterbi has zero deletions + precomputed `SparseEdges`; `CleanupV3Clock.formatText` digit fast-skip; `CleanupV3Atoms` $O(N^2) \to O(N)$ CJK scan; skip 30–45 MB SHA-256 on cold load via `.pin` prefix + skip redundant warmup on live `clean()` + fix 50k `DecodingError` throws in `BpeTokenizer.fromJSON`; extract only `firstTokenPositions` in `runCoreML` | `Oto/Services/CleanupV3/CleanupV3CRF.swift`, `CleanupV3Render.swift`, `CleanupV3Clock.swift`, `CleanupV3Atoms.swift`, `CleanupV3Engine.swift`, `CleanupV3ModelManager.swift`, `BpeTokenizer.swift`, `CleanupV3Config.swift` | **5x–10x faster CleanupV3 cold load**, **5x–8x faster CRF on clean text**, **>50x faster clock check on digitless text** |
| 3.5 | **`WritingPolishService` & `ScreenVocabulary` & `TransformRunner` latency wins**: skip 2 sequential XPC `tokenCount` calls when UTF-8 byte count `< contextSize / 2` (cache fixed-job `systemTokens` otherwise) + short-circuit `prewarm(job:)`; batch 5 AX attributes/node via `AXUIElementCopyMultipleAttributeValues` + static `Set<Character>` + short-TTL cache in `ScreenVocabulary`; move `comboSettle` 100 ms sleep inside `comboSharesHoldFamily` + prewarm polish before `grabSelection()` | `Oto/Services/WritingPolishService.swift:843-926`; `Oto/Services/ScreenVocabulary.swift:49-53, 171-277`; `Oto/Services/TransformRunner.swift:105-115, 297-310` | **30–120 ms faster Apple Intelligence TTFT**, **5x fewer AX IPCs (>10x faster extraction)**, **100–200 ms faster Transforms** |
| 3.6 | **NLP accuracy & learner bug fixes**: `SpeechCleanupEngine` chained-reversal `firstClause`, `resolveReversals` cursor advance, `missingSpaceAfterPunctRegex`, `mm`/`ER` fillers, `i.e.`/`foo_i` `pronounIRegex`, consecutive discourse fillers; `CleanupV3ITN` punctuation-offset bug, compound ordinals (`11st`), single quotes; `CorrectionLearner` time/unit exclusion, frontmost PID + `CFEqual` element check, flush pending diff before cancelling; `CleanupV3ModelManager` atomic compile-before-promote + `totalWritten` lock; `BpeTokenizer`/`CleanupV3Render`/`CleanupV3Archive` minor fixes | `SpeechCleanupEngine.swift`, `CleanupV3ITN.swift`, `CorrectionLearner.swift`, `CleanupV3ModelManager.swift`, `BpeTokenizer.swift`, `CleanupV3Render.swift`, `CleanupV3Archive.swift` | Eliminates dictionary poisoning, text mangling, and partial-install corruption |

---

### Phase 4 — Coordinator, Hotkeys & Text Insertion 5x–7x Speedups + Reliability Fixes

| # | Optimization / Fix | Files | Expected Impact |
|---|---|---|---|
| 4.1 | **Unified single-pass `.userInitiated` AX insertion snapshot + drop blind sleeps**: merge `EditableFocusCheck` + `SmartSpacing.caretContext` + `DeliveryVerification.probe` into 1 batched AX read at `.userInitiated` QoS, overlapped with off-main `PasteboardSnapshot.capture` + modifier drain; remove blind 30 ms `prePasteDelay`; tune `keyStep` (10 ms → 2 ms) & initial `deliveryPoll` (15 ms → 4 ms); cap `verifyDetailed` overshoot; skip `drainReleaseTail` for hands-free/silent starts & trim redundant 120 ms `trailingEdgeSettle`; fire `history.record` async after insert; bound `sessionScreenVocabTask` wait | `Oto/Services/RealTextInsertion.swift`, `EditableFocusCheck.swift`, `DeliveryVerification.swift`, `PasteboardOwnership.swift`, `SelectionGrabber.swift`, `Oto/Coordinator/DictationCoordinator.swift` | **5x–7x faster release-to-paste** (~120–250 ms → ~15–35 ms), eliminates 50–300 ms MainActor clipboard freezes |
| 4.2 | **Offload `begin()` actor blockers & app launch work**: capture `pid`/`bundleID` synchronously and resolve `displayID` asynchronously; run `prewarmForSession` detached/after `audio.start()`/`speech.prepare()`; fix `FeedbackSounds` duplicate 6-player creation & per-voice swap; load dictionary & snippets concurrently before `historyStore`; move `ChromiumRaceDetector` off `@MainActor` | `Oto/Coordinator/DictationCoordinator.swift:549-588, 902-949`; `Oto/Services/RealTargetCapture.swift`; `Oto/Services/FeedbackSounds.swift`; `Oto/App/OtoApp.swift:501-507`; `Oto/Services/RealTextInsertion.swift:1131-1177` | **~70–200 ms faster press-to-ready** + faster launch |
| 4.3 | **System-wide HID tap optimization + hotkey bugs**: use `.listenOnly` CGEventTap when `functionSlots.isEmpty && functionCodes.isEmpty`; gate `syncWatchdog` on `wasHeld != hasHeld`; fix `TapLifetime.install` failure-path `h.thread` race; reconcile flags on `.tapDisabledByTimeout` when re-enable succeeds; release all cleared modifier slots in `decideRoutedHold`; fix `updateCalibrationForAvailability()` stuck `.requiresAccessibility`; enable single-click hands-free stop for Right Option; normalize Globe key `179` → `kVK_Function` (`63`) | `Oto/Services/HIDEventMonitor.swift`, `ShortcutDispatch.swift`, `ShortcutRecorder.swift`, `Oto/Settings/ShortcutRecorderField.swift`, `DictationPane.swift`, `Oto/Onboarding/OnboardingVisuals.swift` | Near-zero system-wide input tap overhead + fixes broken default hands-free stop, stuck calibration, Globe key `"key 179"`, and mid-sentence tap-timeout aborts |
| 4.4 | **`MediaDuck` & `SmartSpacing` & `DirectTextTyping` fixes**: move CoreAudio HAL off `@MainActor` and sample `isOutputActive` *before* `startTone`; check `systemWide` in `SmartSpacing.caretContext`, skip mid-sentence lowercasing for voice snippets & German (`de`), pass actual inserted text to `CorrectionWatcher`; add `deviceLeftShiftMask` to `DirectTextTyping` & run off-main; distinct `.focusChanged` outcome in `retryPostToFrontmost` | `Oto/Services/MediaDuck.swift`, `RealTextInsertion.swift`, `Oto/Coordinator/DictationCoordinator.swift` | Fixes false volume muting, speaker bleed, German/snippet mangling, and Chromium Shift+Return |

---

### Phase 5 — Flow Bar, Live Preview, Scratchpad, Settings & Onboarding GPU/CPU Speedups + UI/UX Fixes

| # | Optimization / Fix | Files | Expected Impact |
|---|---|---|---|
| 5.1 | **Eliminate 120 Hz CoreText rasterization & double nested `CAShapeLayer` masks in Flow Bar / Live Preview**: replace `inkMask` + redundant `capsuleMask` with hardware `cornerRadius`/`cornerCurve = .circular`/`masksToBounds = true`; render settled caption text once and animate only newly-arrived word ranges (or persistent `NSLayoutManager` glyph-rect draw) + cap `revealLink` frame rate; eliminate triple TextKit layout per partial; cache `StreamingCaptionLayout.measure` results; stop mutating hidden bar/chase layers and calling `label.fittingSize` at 120 Hz; disarm `AudioLevelAnalyzer` once streaming text replaces bars | `Oto/UI/FlowBar/StreamingCaptionView.swift`, `PillLayers.swift`, `FlowBarController.swift`, `FlowBarModel.swift`, `FlowBarPanel.swift` | **10x+ lower GPU/CPU during Live Preview**; zero idle/audio-thread waste |
| 5.2 | **Fix critical Light/Dark Mode contrast bugs**: ensure Flow Bar `.clear` glass has legible contrast (≥4.5:1) over white Light-Mode windows (adaptive scrim/glass style or dark-aqua backing); wire `CatcherPalette.copyBackground` + contrasting foreground on Catcher's "Copy" button in Dark Mode | `Oto/UI/FlowBar/PillLayers.swift`, `PillColor.swift`, `StreamingCaptionView.swift`; `Oto/UI/Scratchpad/NoTargetModal.swift`, `CatcherPalette.swift`, `Oto/UI/Theme/OtoControls.swift` | Fixes unreadable white-on-white Flow Bar & washed-out Dark Mode Copy button |
| 5.3 | **Fix Live Preview CJK/RTL, flicker, scroll alignment, and pill-jump bugs**: script-aware tokenization/joining for CJK/Thai (`NLTokenizer` + char cap in `CatcherText`); `.natural` alignment + RTL caret + trailing `\n` + dynamic/taller 3-line height + `syncRevealLinkIfNeeded()` in `layout()`; fix `alignOverlap` scroll short-circuit; don't reset stabilizer on single transient empty partial; fix 69.6 pt slot-switch teleport; sync `shineLabel.frame` during morph; fix `sessionID == nil` monitor pinning, mid-drag sizing, drag threshold, ghost height, `MorphGeometry.rect` origin interpolation, Catcher `hasShadow` & `setDisableActions`, `PermissionModalController.hide()` cleanup, `OtoRecorderGlow` fade-out, `OtoPalette` mutex/race, and Reduce Motion / VoiceOver gaps | `Oto/Models/StreamingTranscript.swift`, `Oto/UI/FlowBar/*.swift`, `Oto/UI/Scratchpad/*.swift`, `Oto/UI/Theme/*.swift`, `Oto/UI/OtoMenuBarView.swift` | Smooth, flicker-free, accessible Flow Bar & Catcher across all languages and displays |
| 5.4 | **Settings, Onboarding & Storage speedups + UI/UX fixes**: memoize `OnboardingVisuals` word/keyboard layouts, cache static keyboard layer, pause on `didChangeOcclusionStateNotification`; fix `Onboarding` 800 ms blank-window/dead-Finish handoff, `onClose` callback, `window.close()` on Esc, Welcome travelling pill, background mic TCC prompt, compact-window clipping; fix `IntelligencePane` `body` sort/LaunchServices IPC/disk rescan; change `KeyNames.table`/`holdOptions` to `static let`; precompute `DictationPane` locale names & isolate "Try it" view; fix `SettingsWindowController` cold-open `show(pane:)` + hide flush hook; make `"Learn from corrections"` reachable when dictionary is empty; fix `SettingsRoot` sidebar arrow keys, `DictionaryRuleEditor` live `precedenceWarning`, `HistoryPane` off-with-entries state & debounced search, `GeneralPane` Dock-toggle focus restore, delete confirmations/saving states, `LocalPersistence` backup timestamp sorting & `directoryEnsured` recovery, `AppUpdater`/`IssueReporter`/`CleanSlate` fixes | `Oto/Onboarding/*.swift`, `Oto/Settings/*.swift`, `Oto/Storage/*.swift`, `Oto/Support/*.swift` | **5x–10x lower Settings/Onboarding CPU**, zero lost edits, zero stuck/unreachable settings |
| 5.5 | **Build & Release Hygiene**: remove duplicate `INFOPLIST_KEY_*` Sparkle/localization entries in `project.pbxproj` (keep `Oto/Info.plist` canonical), pin explicit `SWIFT_OPTIMIZATION_LEVEL = "-O"` in Release, fix `Scripts/release.sh` to parse Release (not Debug) version | `Oto.xcodeproj/project.pbxproj`, `Scripts/release.sh` | Eliminates silent plist overrides and version-scraping drift |

---

## Verification Steps

1. **Automated Unit & UI Tests**:
   - `xcodebuild test -scheme Oto -destination 'platform=macOS'` — all existing 846+ tests pass, PLUS new targeted unit tests for every critical bug fixed (sentinel reversal, `CleanupV3OnceGate` cancel race, `CohereSpeechService` cold-start cancel reuse + >35 s clamp, `BufferConverter` 0 Hz guard, `WritingPolishService` mid-stream error, `SoundAlike` `dist == 0` compound, `TechTerms` digit/scope guard, `CorrectionLearner` unit exclusion, `ShortcutDispatch` `finish(ctx.id)` & calibration recovery, `PasteboardSnapshot` truncation safety, `StreamingWordRevealTracker` scroll alignment, `LiveTranscriptStabilizer` empty-dip & CJK, `LocalPersistence` backup sort order).
2. **Release-Mode Performance Benchmarks (`-O -whole-module-optimization`)**:
   - Re-run the Release hot-path benchmark suite (`PerfTraceTests` + micro-benchmarks for `SoundAlikeVocabulary`, `SpeechCleanupEngine`, `CleanupV3` cold/warm/CRF/clock/atoms, `Cohere` incremental mel + ping-pong KV decode, `DictionaryStore.applyDictionaryRules`, `ScreenVocabulary` batched AX, and end-to-end `pressToReady` / `releaseToPaste` instrumentation via `PerfTrace`).
   - Verify **zero accuracy regressions** on `HexAccuracyPackTests`, `SpeechCleanupTests`, `CleanupV3Tests`, and `CohereIntegrationTests`.
3. **Interactive / Visual Verification (Packaged `.app`)**:
   - Verify Light Mode & Dark Mode Flow Bar + Catcher contrast, Top↔Bottom drag (no 69.6 pt jump), Live Preview smooth 3-line scroll + CJK/RTL + zero flicker, Right Option double-tap + single-click hands-free stop, Onboarding flow & handoff, and Settings cold-open pane navigation.
   - Verify Instruments / Activity Monitor: 0% idle CPU, drastically lower GPU/CPU during Live Preview and Onboarding, zero memory leaks on repeated Catcher/Settings/Popover open-close cycles.

---

## Risks & Deferred Decisions

1. **CoreML `CVPixelBuffer` `outputBackings` (Phase 2.4)**: Shape/stride alignment on Apple Silicon ANE requires exact FP16 row-byte alignment (`CVPixelBuffer` bytesPerRow padding). We must benchmark and verify bit-for-bit identical logits on the real `CohereTranscribe2Nano` `.mlmodelc` before committing; if a specific CoreML graph rejects pixel-buffer backing for any tensor, fall back cleanly to pre-allocated `MLMultiArray` reuse for that tensor.
2. **Insertion timing tuning (Phase 4.1)**: Reducing `prePasteDelay` and `keyStep` must be tested across native apps (Notes/TextEdit/Xcode), Electron/Chromium (Chrome/Slack/VS Code), and terminals to guarantee zero dropped pastes. Keep safe configurable constants + existing `DeliveryVerification` recovery safety net.
3. **Settings window architecture**: Keeping `OtoSettingsWindowController` (fixing its lifecycle/cold-open bugs) vs migrating to native SwiftUI `Settings` scene per `AGENTS.md`.

---

## Open Questions

1. **Execution order**: Would you like me to execute all 5 phases sequentially (Phase 1 → 5) with verification + benchmark reports after each phase, or start with a specific subset (e.g., Phase 1 Critical Bugs + Phases 2–4 Runtime Speedups first)?
2. **Flow Bar Light-Mode Glass Look (Phase 5.2)**: To fix the Light Mode contrast issue on `.clear` Liquid Glass, do you prefer (a) switching `.clear` → `.regular` with a slightly stronger dark scrim, (b) forcing dark-appearance glass (`NSAppearance(named: .darkAqua)`) with a balanced tint so white text stays crisp everywhere, or (c) adaptive dark ink over light backgrounds?
3. **Settings window**: Keep the current frosted `OtoSettingsWindowController` (just fixing its bugs) or migrate to a native SwiftUI `Settings` scene?
