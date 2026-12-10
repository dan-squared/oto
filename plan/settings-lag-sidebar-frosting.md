# Settings Window: Eliminate Lag & Slow Reloads, Remove Sidebar Pill Stroke, Improve Frosting

## 1. Goal

Fix four UX/visual issues in the Settings window:
1. **Remove the stroke on the active sidebar selection indicator** so the gliding pill is a clean, borderless fill.
2. **Eliminate Settings window lag** when switching panes, resizing/moving the window, or reopening Settings.
3. **Eliminate visible "loading" / element pop-in** when switching between Settings panes or switching back from another macOS window (no controls starting blank/wrong and snapping in after `.onAppear`/`.task`).
4. **Add cleaner, richer frosting** to the Settings window so it reads as frosted glass rather than flat translucent tint over `.popover`.

---

## 2. Spec Sources

- `AGENTS.md` (Apple documentation + local SDK truth, one Settings window, no custom traffic lights/toggles).
- `Oto/Settings/SettingsRoot.swift` (sidebar pill, pane switcher, frosted veil, `didBecomeActive` hook).
- `Oto/Settings/SettingsWindowController.swift` (`NSVisualEffectView`, `NSHostingView`, window lifecycle).
- `Oto/Settings/SettingsUIState.swift` (hoisted permissions, microphones, speech readiness, Cohere model state).
- `Oto/Settings/DictationPane.swift`, `GeneralPane.swift`, `IntelligencePane.swift`, `PrivacyPane.swift`.

---

## 3. Facts Verified Against the Local SDK

Verified against `/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX27.2.sdk`:

- `AppKit/NSVisualEffectView.h`:
  - `NSVisualEffectMaterial`: `.popover` (`6`), `.sidebar` (`7`), `.sheet` (`11`), `.windowBackground` (`12`), `.hudWindow` (`13`), `.underWindowBackground` (`21`).
  - `NSVisualEffectBlendingMode`: `.behindWindow` (blends desktop/windows behind the window) vs `.withinWindow`.
  - `.hudWindow` and `.underWindowBackground` (with `.behindWindow`) produce a stronger, smoother frosted blur than `.popover` while remaining translucent.
- `AppKit/NSWindow`:
  - Keeping a cached Settings `NSWindow` alive and hiding it via `orderOut(nil)` on close (intercepting `windowShouldClose(_:)` instead of nilling `window = nil`) avoids destroying and recreating the `NSVisualEffectView` + `NSHostingView` + SwiftUI view graph on every reopen. (We already set `window.isReleasedWhenClosed = false`.)
- `ServiceManagement/SMAppService`:
  - `SMAppService.mainApp.status` is a synchronous property read (cheap, safe to seed in `init` so `GeneralPane` never flashes OFF → ON).

---

## 4. Root Causes & Assumptions Questioned

### Why the Settings window feels laggy and elements "load slowly" when changing windows/panes

1. **Full pane teardown + artificial fade-in on every pane click (`SettingsRoot.swift:485-505`):**
   - `paneContent.id(selection)` forces SwiftUI to tear down the previous `NSTableView`-backed `.formStyle(.grouped)` and build a brand-new `Form` from scratch, while simultaneously running `paneOpacity = 0.01; paneOffsetY = 5` → spring back to `1 / 0`. That creates both a real layout stall and a perceived "reloading" flash.
   - **Fix:** Remove the `.id(selection)` + `paneOpacity`/`paneOffsetY` fade-in delay so pane switches are immediate (no blank 0.01-opacity frame). Also guard `RadianSettingsSidebarList`'s `onPreferenceChange(SidebarRowFramesKey.self)` with `if rowFrames != frames` so window drags/resizes don't trigger redundant `@State` writes on every frame.

2. **Empty/stale `@State` initialized in panes, populated lazily in `.onAppear`/`.task`:**
   - `GeneralPane`: initializes `loginStatus = .notRegistered`, then runs `.task { refreshLogin() }` → "Launch at login" visibly flips after appear.
     - **Fix:** Seed `_loginStatus = State(initialValue: login.status())` in `init(login:)`.
   - `IntelligencePane`: initializes `availability = .available`, `shortcuts = TransformShortcuts.default()`, `customName = ""`, `customInstruction = ""`, `appOverrides = []`, then populates them inside `.onAppear` and runs `InstalledApps.load()` in `.task` on every visit.
     - **Fix:** Seed `availability`, `shortcuts`, `audit`, `customName`, `customInstruction`, and `appOverrides` synchronously in `init(...)` from their local `UserDefaults`/in-memory stores (and run `CleanupMigrator.migrateIfNeeded()` once), and only load `InstalledApps` if `InstalledApps.cached.isEmpty`.
   - `DictationPane`: `.onAppear` unconditionally calls `dispatch.refreshAvailability()`, `uiState.refreshPermissions()`, `uiState.refreshMicrophones()`, `uiState.refreshCohereModelState()`, and `fnUsage = SystemFnUsage.read()` on every single pane switch!
     - **Fix:** Seed `fnUsage` in `init` (already done), and let `DictationPane.onAppear` only sync lightweight in-memory shortcut state (`syncFromDispatch()`) and fast synchronous permissions (`uiState.refreshPermissions()`) — NOT re-triggering CoreAudio HAL enumeration or Cohere disk scans on every pane switch.

3. **Heavy work storm on every macOS window switch (`NSApplication.didBecomeActiveNotification`):**
   - Switching to another app and back fires `SettingsRoot`'s `uiState.ensureLoaded()`, which re-runs `refreshMicrophones()` (CoreAudio HAL), `refreshSpeechInBackground()` (`SpeechAnalyzer`/`AssetInventory` XPC), and `refreshCohereModelState()` (disk scan) on EVERY activation — even when the user just clicked another window for 1 second!
   - **Fix:** Split `SettingsUIState` loading into:
     - `ensureLoaded()` (loads heavy async state once per launch/first open, with a `hasLoadedOnce` guard or short cooldown, e.g. only re-running heavy HAL/Speech/disk checks when stale or explicitly requested).
     - `refreshOnActivate()` (called on `didBecomeActiveNotification`): immediately updates cheap synchronous permissions (`refreshPermissions()`) so granting Microphone/Accessibility in System Settings stays instant, and only refreshes microphones/speech/Cohere if their state is missing or the window has been inactive for >30s — AND only mutates `@Observable` properties when values actually changed (equality-guarded) so SwiftUI doesn't re-layout unchanged rows!
   - Pre-warm `settingsUIState.ensureLoaded()` right at app startup in `OtoApp` (asynchronously after launch) so even the **first** open of Settings already has permissions, microphones, speech readiness, and Cohere state warm with zero "Checking…" flash.

4. **Window destruction on close (`OtoSettingsWindowController.swift:107-112`):**
   - Closing the Settings window currently sets `window = nil`, throwing away the entire `NSWindow` + `NSVisualEffectView` + `NSHostingView` hierarchy.
   - **Fix:** Hide via `orderOut(nil)` in `windowShouldClose(_:)` (saving frame first) so reopening Settings is instantaneous. Keep `close()` for explicit teardown if needed.

### Sidebar active selection indicator stroke
- `SettingsRoot.swift:235-243` applies `.overlay(RoundedRectangle(...).strokeBorder(..., lineWidth: 0.6))` to the active sidebar pill.
- **Fix:** Remove the `.overlay(...)` stroke completely, leaving only the clean `.fill(...)` pill.

### Frosting
- Currently `OtoSettingsWindowController` uses `visualEffect.material = .popover` (thin, lightly blurred) and `SettingsRoot` covers the entire window in a flat `Color(white: 0.16).opacity(0.48)` / `Color(white: 0.97).opacity(0.58)` veil that mutes the frost into a flat wash.
- **Fix:**
  - Switch `NSVisualEffectView.material` from `.popover` to `.hudWindow` (or `.underWindowBackground` — `.hudWindow` gives noticeably richer, creamier macOS frosted glass blur while staying crisp in both Light and Dark mode; `.sidebar` on the left rail or a subtle tonal split between sidebar and detail enhances the frosted depth).
  - Dial back the flat tint veil in `SettingsRoot` (e.g., `Color.black.opacity(0.18)` in dark mode / `Color.white.opacity(0.28)` in light mode, plus a subtle slightly-cooler sidebar frost wash) so the native AppKit frosted blur shines through cleanly while preserving high text contrast.

---

## 5. Exact File Changes

1. **`Oto/Settings/SettingsRoot.swift`**
   - Remove `.overlay(...strokeBorder...)` from `RadianSettingsSidebarList`'s active pill.
   - Guard `onPreferenceChange(SidebarRowFramesKey.self)` with `if rowFrames != frames`.
   - Remove `.id(selection)` + `paneOpacity`/`paneOffsetY` fade-in delay from `detailContent` so pane switching is instantaneous with zero reload flash.
   - Replace the heavy flat background veil with a lighter frosted wash that lets the underlying `NSVisualEffectView` frost read clearly, with a subtle tonal distinction on the sidebar column.
   - Change `.onReceive(didBecomeActiveNotification)` to call `uiState.refreshOnActivate()` instead of full `uiState.ensureLoaded()`.

2. **`Oto/Settings/SettingsWindowController.swift`**
   - Upgrade `visualEffect.material` from `.popover` to `.hudWindow` (`.behindWindow`, `.active`) for a richer frosted-glass appearance.
   - Implement `windowShouldClose(_:)` to save frame and `orderOut(nil)` instead of destroying `window = nil` on close, making reopen instant.

3. **`Oto/Settings/SettingsUIState.swift`**
   - Add `hasLoadedInitial` tracking + `refreshOnActivate()` so `didBecomeActive` runs synchronous `refreshPermissions()` immediately without re-firing heavy HAL/Speech/disk scans on every window switch.
   - Guard property assignments (`inputDevices`, `defaultInputUID`, `cohereModelState`, `supportedLocales`, `installedLocales`, `speechReadiness`, `micPermission`, `axTrusted`) with equality checks so unchanged refreshes never trigger redundant SwiftUI view invalidations.

4. **`Oto/Settings/DictationPane.swift`**
   - In `.onAppear`, keep only fast in-memory sync (`syncFromDispatch()`, `uiState.refreshPermissions()`) and avoid re-firing `dispatch.refreshAvailability()`, `uiState.refreshMicrophones()`, and `uiState.refreshCohereModelState()` on every pane switch.
   - Only update `fnUsage` when it actually changed.

5. **`Oto/Settings/GeneralPane.swift`**
   - Seed `_loginStatus = State(initialValue: login.status())` in `init(login:)` so the Launch at login toggle renders its true state on frame 0 without flickering.
   - Only mutate `loginStatus` on `didBecomeActive` when the value actually changed.

6. **`Oto/Settings/IntelligencePane.swift`**
   - Seed `availability`, `shortcuts`, `audit`, `customName`, `customInstruction`, and `appOverrides` in `init(...)` so switching to Intelligence renders all rows immediately with zero pop-in.
   - Skip `InstalledApps.load()` if `installedApps` is already populated.

7. **`Oto/App/OtoApp.swift`**
   - Trigger `settingsUIState.ensureLoaded()` once asynchronously on launch so Settings is already warm before the user opens it the first time.

---

## 6. Verification Steps

1. Build: `xcodebuild -scheme Oto -destination 'platform=macOS' build` — zero warnings/errors.
2. Tests: `xcodebuild test -scheme Oto -destination 'platform=macOS'` — all existing unit tests (including `SettingsUIState` tests) pass; add unit test verifying `SettingsUIState.refreshOnActivate()` updates permissions without clobbering or unnecessarily re-triggering loaded state.
3. Manual / visual check in packaged `.app`:
   - Active sidebar indicator has no border stroke.
   - Switching rapidly between all 8 panes feels instant with zero lag or element pop-in.
   - Switching to another app and back to Oto Settings causes zero reload flicker.
   - Closing and reopening Settings is instant and preserves window position.
   - Window frosting reads as crisp frosted glass in both Light and Dark mode with clean contrast.

---

## 7. Risks / Deferred Decisions

- **Keeping `NSWindow` hidden on close (`orderOut`):** Uses a small amount of steady-state memory (~a few MB for the hosted SwiftUI view) while Settings is closed. Worth it for instant reopen; `OtoSettingsWindowController.close()` still tears down cleanly if ever called explicitly.
- **`NSVisualEffectView.material = .hudWindow` vs `.underWindowBackground`:** `.hudWindow` gives a richer frosted glass look over colorful wallpapers/windows; if it feels either too frosty or too transparent in testing, tuning the material or veil opacity is a 2-line tweak.

---

## 8. Open Questions

- None blocking — ready to execute once you approve.
