# Settings Polish & Engine-Switch Shortcut Refresh Plan

## Goal
Fix five user-reported issues:
1. Shortcuts stop working after switching speech models (or after wake / AX grant) until reset.
2. Update Dictation and Dictionary sidebar icons.
3. Remove the redundant language indicator below Readiness in Dictation settings.
4. Remove the sidebar row hover state.
5. Add a little more frostiness to the Settings window transparency.

## Root Cause (Item 1)
`ShortcutDispatch.refreshAvailability()` was only called from `OnboardingFlow` / `OnboardingView` — never from `OtoApp`, `SettingsRoot`, `DictationPane`, or `onSpeechEngineChanged`. If the HID event tap became stale (e.g., disabled by timeout during CoreML model load on engine switch, sleep/wake, or Accessibility grant after launch), nothing revived it until the user manually reset/re-recorded a shortcut.

## File Changes
1. `Oto/App/OtoApp.swift`:
   - Store `static var dispatch: ShortcutDispatch?` on `DockRestoreDelegate`; call `dispatch.refreshAvailability()` on `applicationDidBecomeActive` and `NSWorkspace.didWakeNotification`.
   - Call `dispatch.refreshAvailability()` inside `onSpeechEngineChanged`.
2. `Oto/Settings/DictationPane.swift`:
   - Call `dispatch.refreshAvailability()` on `.onAppear`.
   - Hide the `OtoPanelNote` below Readiness when `uiState.speechReady == true` (remove redundant language indicator).
3. `Oto/Settings/SettingsRoot.swift`:
   - Call `dispatch.refreshAvailability()` on `NSApplication.didBecomeActiveNotification`.
   - Update `.dictation` icon to `"mic.fill"` and `.dictionary` icon to `"text.book.closed.fill"`.
   - Remove `hoveredPane`, `.onHover`, and hover fill from `RadianSettingsSidebarList`.
   - Tune the frosted backdrop veil for softer frostiness.
4. `Oto/Settings/SettingsWindowController.swift`:
   - Switch `NSVisualEffectView.material` from `.hudWindow` to `.popover` for a softer, frostier native macOS blur.

## Verification
- `xcodebuild test -scheme Oto -destination 'platform=macOS'`
- `xcodebuild -scheme Oto -configuration Release -destination 'platform=macOS' build`
- Relaunch `Oto.app` and verify running.
