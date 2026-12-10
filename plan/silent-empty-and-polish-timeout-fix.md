# Plan: Fix Silent/Empty Loader Spin & Non-Blocking AI Cleanup Timeout

## Goal

1. Prevent the Flow Bar pill from spinning `.dotsSpinner` after a silent or empty dictation session (where nothing was captured or inserted).
2. Make `racePolishText` truly non-blocking when its timeout fires (or when the caller cancels), so a slow/stalled `FoundationModels` stream can never strand `currentWork = .cleaningUp` and keep the pill spinning past the 3-second bound.
3. Skip Auto Cleanup when a transcript has no alphanumeric characters (e.g. stray punctuation like `"."` from mic noise) so it never flashes or stalls the “Cleaning” pill.

## Spec Sources

- `Docs/START_HERE_PRODUCT.md` — finish/cancel idempotent, bounded async work, no hanging UI states.
- `plan/silent-skip-loader.md` — whole-session silence must complete without showing the loader.

## Facts Verified Against Local SDK & Codebase

- **Local SDK:** `MacOSX27.2.sdk`, Swift 6 concurrency (`Synchronization.Mutex` already imported and used in `WritingPolishService.swift:19, 743`).
- **Silent/empty loader bug:**
  - `Oto/Coordinator/DictationCoordinator.swift:739` (silent-skip) and `:794` (empty final transcript) both set `state = .completed(context)` — identical to `:873` (actual insertion).
  - `Oto/UI/FlowBar/FlowBarController.swift:473-501` unconditionally renders `.dotsSpinner` for `loaderMinDwell` (`0.4s`) on every `.completed(context)` regardless of whether anything was inserted.
- **AI Cleanup (`racePolishText`) hang bug:**
  - `Oto/Services/WritingPolishService.swift:546-565` uses `withTaskGroup`. Even after the timeout task returns `nil` and calls `group.cancelAll()`, Swift’s `withTaskGroup` awaits all child tasks to exit before returning. If `FoundationModels` (`LanguageModelSession.streamResponse` or `model.tokenCount`) does not unwind immediately on cancellation, `racePolishText` blocks indefinitely while `DictationCoordinator.currentWork` remains `.cleaningUp`.
- **Trivial noise entering Auto Cleanup:**
  - `Oto/Coordinator/DictationCoordinator.swift:907-920` (`cleanedText`) only checks `clean.isEmpty` earlier at `:790`. Stray punctuation (`"."`, `","`, `"-"`) enters Auto Cleanup and shows the “Cleaning” pill.
- **Existing tests verified:**
  - `OtoTests/FlowBar/FlowBarControllerTests.swift:249-274` (`completedHoldsLoaderPastVanish`) tests an actually inserted session (`insertionResult: .inserted`), so gating the loader tail on `didInsert` keeps that contract intact.
  - `OtoTests/TransformTests.swift:584-598` tests `racePolishText` fast/empty/slow paths.

## Assumptions Questioned

- **Should we add a new `DictationState` case (e.g. `.completedEmpty`)?**
  No — `DictationState` is matched in many files and tests. Tracking `private var lastInsertedSessionID: UUID?` inside `DictationCoordinator` (set only on `case .inserted:` at line 872) and exposing `func didInsert(sessionID: UUID) -> Bool` achieves the exact same behavior with zero enum churn.
- **Is `Mutex` safe to hold `CheckedContinuation` in `racePolishText`?**
  Yes — `Synchronization.Mutex` is already used in `WritingPolishService.swift`, and we can store the optional continuation inside a `Mutex<State>` box so whichever path wins (stream completion, timeout, or outer cancellation) atomically takes the continuation out of the lock and resumes it outside the lock exactly once.

## Exact File Changes

1. **`Oto/Coordinator/DictationCoordinator.swift`**
   - Add `private var lastInsertedSessionID: UUID?` and `func didInsert(sessionID: UUID) -> Bool { lastInsertedSessionID == sessionID }`.
   - Set `lastInsertedSessionID = sessionID` only in the `case .inserted:` branch of `finalizeSession` (line 872).
   - In `cleanedText(_:target:sessionID:)` (line 907): guard that `clean.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) })` before setting `currentWork = .cleaningUp` or calling `racePolishText`.

2. **`Oto/UI/FlowBar/FlowBarController.swift`**
   - In `pollOnce()`: when `case .completed(let context) = state`, read `let completedWithInsertion = await coordinator.didInsert(sessionID: context.id)`.
   - Pass `completedWithInsertion` into `syncPanel(...)` and gate the `loaderMinDwell` `.dotsSpinner` tail (`line 473`) on `completedWithInsertion == true`. Silent/empty completions skip the loader tail and melt/hide immediately.

3. **`Oto/Services/WritingPolishService.swift`**
   - Rewrite `racePolishText(polish:text:job:timeout:)` using `withTaskCancellationHandler` + `withCheckedContinuation` + `Mutex` one-shot latch with unstructured `streamTask` and `timeoutTask`:
     - When `timeout` elapses, immediately cancel `streamTask` and resume the continuation with `nil` without waiting for `streamTask` to unwind.
     - When `streamTask` finishes first, immediately cancel `timeoutTask` and resume with the final non-empty snapshot (or `nil`).
     - When the outer task is cancelled, immediately cancel both tasks and resume with `nil`.

4. **Unit Tests (`OtoTests/TransformTests.swift`, `OtoTests/FlowBar/FlowBarControllerTests.swift`)**
   - Add a test in `TransformTests.swift` verifying `racePolishText` returns `nil` promptly at `timeout` even when a stream ignores cancellation and blocks well past the timeout.
   - Add a test in `FlowBarControllerTests.swift` verifying an empty-transcript `.completed` session does **not** hold `.dotsSpinner` for `loaderMinDwell` (pill hides immediately).

## Verification Steps

1. Run `xcodebuild test -scheme Oto -destination 'platform=macOS' -only-testing:OtoTests` — verify all tests pass (including the two new regression tests).
2. Manual check in the `.app`:
   - Enable Auto Cleanup (Light/Medium), hold shortcut in silence, release → pill hides immediately with no lingering spinner.
   - Verify normal dictation with Auto Cleanup still cleans and inserts, and never hangs past 3 seconds.

## Risks / Deferred Decisions

- If `FoundationModels` ignores cancellation on a timed-out request, the orphaned `streamTask` still finishes in the background (bounded by `maximumResponseTokens`), which is the same background behavior already documented in `WritingPolishService.swift:543-545` — except now the coordinator and pill are no longer blocked waiting for it.

## Open Questions

None.
