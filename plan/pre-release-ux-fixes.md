# Pre-Release UX & Implementation Quality Fixes

## Goal
Fix all verified day-1 UX defects and bad implementations across Flow Bar, Catcher, Audio/Sounds, Speech/Cohere, Settings, Menu Bar, and Onboarding while preserving pinned test contracts.

## Changes

### Batch 1 — Flow Bar, Catcher, Audio & Speech
1. **`FlowBarController.swift`**: Dismiss `NoTargetModal` (`modal?.hide()`) whenever a new dictation/transform starts (`baseProjection.state != .hidden || baseProjection.workText != nil`) and in `stop()`, preventing Catcher/FlowBar overlap at the same screen slot.
2. **`FlowBarState.swift`**: Give `.speechPreparation(let message)` clear, actionable pill copy when `message` reflects missing/downloading speech assets (e.g., `"Prepare speech in Settings"`, `"Speech preparing…"`) instead of always collapsing to `"Speech unavailable"`.
3. **`FeedbackSounds.swift`**: Stop any ringing `.listening` voices when `.failed` or `.stopped` plays so start and failure cues never collide into a double-chime.
4. **`PillLayers.swift`**: Include `.message` and `.work` in `layoutVisualElements(forWidth:)` so centered text never clips on the right during the 0.15s pill expansion.
5. **`MediaDuck.swift`**: Check `kAudioDevicePropertyDeviceIsRunningSomewhere` on the default output device before ducking so a silent Mac's volume isn't zeroed unnecessarily.
6. **`SpeechAssetPreparer.swift`**: Observe `\.fractionCompleted` only and throttle progress emissions (e.g. >= 1% delta or 100ms) instead of unthrottled dual-KVO callbacks.
7. **`CohereModelManager.swift`**: Remove the unused `self.session` property leak.

### Batch 2 — Settings, Menu Bar & Onboarding
8. **`OtoControls.swift`**: Respect custom `text` in `OtoStatusAction` when `busy == true` (only fall back to `"Preparing…"` if `text.isEmpty`), so Cohere's `"Verifying…"` and `"Optimizing for Neural Engine…"` display accurately.
9. **`PermissionRows.swift` & `DictationPane.swift`**:
   - Deep-link to `Privacy_Accessibility` in `AccessibilityRow` when `!uiState.axTrusted` after `requestAccessibilityPrompt()` so repeat clicks are never a dead-end.
   - Add an `"Open Settings"` button next to `"Requires Accessibility"` in `DictationPane`.
   - Hide `DoubleTapHint` when `holdKind == .unassigned`.
10. **`OnboardingFlow.swift` & `OnboardingContinueButton.swift`**:
    - Call `startPermissionPollingIfNeeded()` when `.microphone` is `.denied` in Onboarding.
    - Fix the Continue pill keyboard focus ring color to use `OnboardingTheme.pill` (high-contrast against `OnboardingTheme.ground` in both Light and Dark mode).
11. **`IntelligencePane.swift`**:
    - Refresh `availability` and `publishAccessory()` on `didBecomeActiveNotification`.
    - Disable `Auto Cleanup`, `Per-App Rules`, and `My Transforms` when `!enabled || availability != .available`.
    - Move the `"Custom"` title/tagline/shortcut *above* the Custom name/instruction inputs and add a placeholder to the instruction `TextEditor`.
    - Precompute running bundle IDs once outside the `sortedAppOverrides` sort comparator.
12. **`HistoryPane.swift` & `DictionaryPane.swift`**:
    - Re-publish `chrome.accessory` when cancelling `"Turn off History?"` so the header switch snaps back cleanly.
    - Fix `"Delete 1 entries"` / `"Delete 1 rules"` singular/plural grammar.
13. **`SnippetsPane.swift`**:
    - Add brief `"Copied"` feedback when clicking `"Copy expansion"`.
    - Fix contradictory empty-state footnote copy and add a placeholder label for the expansion `TextEditor`.
14. **`OtoMenuBarView.swift` & `SettingsWindowController.swift` & `SettingsRoot.swift`**:
    - Add `settings.show(pane:)` so Menu Bar `"Show All in Settings…"` under Snippets opens `.snippets` directly.
    - Remove dead `SettingsSplitView`, `SettingsSplitViewController`, `visitedPanes` / `historyIndex` / `moveBack` / `moveForward` / `navigate` and duplicate `dispatch.refreshAvailability()` from `SettingsRoot`.
