# Plan: Settings Translucent Controls & Text Editors

## Goal

1. Eliminate the opaque dark charcoal slabs (`OtoPalette.wash` / `hover` / `hairline`) and solid black `TextEditor` wells inside the frosted-glass Settings window so every pill, chip, icon tile, hover state, CTA button, and multi-line text field blends natively with the `.hudWindow` behind-window vibrancy in both light and dark mode (including Increase Contrast and Reduce Transparency).
2. Fix `Requires Accessibility` in `DictationPane` appearing even when Accessibility is allowed (live `AXIsProcessTrusted()` observation & initial seeding).
3. Remove the redundant Flow Bar position/drag caption (`OtoPanelNote`) in `GeneralPane`.
4. Style the `Remove` (Cohere model) and `Accessibility Settings` buttons in `DictationPane` to match the translucent `Allow` pill buttons.

## Spec Sources

- `Docs/START_HERE_PRODUCT.md` — native macOS Settings shell, restraint, no custom dark-mode hacks that clash with macOS chrome.
- `plan/settings-lag-sidebar-frosting.md` — introduced the full-window `NSVisualEffectView(material: .hudWindow, blendingMode: .behindWindow)` shell in `SettingsWindowController.swift`.
- Existing translucent controls in `Oto/UI/Theme/OtoControls.swift` (`OtoKey`, `OtoShortcutPill`, `OtoSegmented`) and `Oto/Settings/SettingsRoot.swift` (`RadianSettingsSidebarList` selection pill) — established visual language using alpha-blended `Color.primary.opacity(...)` / `Color.white.opacity(...)` fills and hairlines.

## Facts Verified Against Local SDK & Codebase

- **Local SDK:** `MacOSX27.2.sdk` (`/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX27.2.sdk`).
- **SwiftUI APIs confirmed in `SwiftUI.swiftmodule/*.swiftinterface`:**
  - `scrollContentBackground(_ visibility: Visibility)` (line 14446) — hides `NSTextView`'s opaque `.textBackgroundColor` behind `TextEditor`.
  - `ButtonStyle.borderedProminent` (line 28304) and `ButtonStyle.glassProminent` (line 4706) — available natively on macOS 27.
- **Root causes confirmed in codebase:**
  1. `Oto/Settings/SettingsWindowController.swift:57-62` sets `visualEffect.material = .hudWindow` + `.behindWindow`, and `SettingsRoot.swift:415-421` adds a subtle frosted veil (`Color(white: 0.14).opacity(0.24)` in dark mode).
  2. `Oto/UI/Theme/OtoPalette.swift:72-74` defines `wash` (`0.175`), `hover` (`0.15`), and `hairline` (`0.20`) with `alpha: 1.0`. These opaque grays were tuned for an opaque `0.118` background and punch dark charcoal holes through translucent glass.
  3. `Oto/UI/Theme/OtoControls.swift`: `OtoStatus` (line 376), `OtoStatusFace` (line 388), `OtoStatusAction` (lines 422-423), and `OtoProgressStatus` (line 451) default to `OtoPalette.wash` / `OtoPalette.hover` and `OtoPalette.ink`. None of these are used by Onboarding.
  4. `Oto/Settings/OtoEmptyState.swift`: empty-state tile (lines 139-143) and example chips (lines 98-103) fill with opaque `OtoPalette.wash` and stroke with opaque `OtoPalette.hairline`; the primary CTA (lines 113-124) uses opaque `OtoPalette.ink` (`0.93` white) with `OtoPalette.ground` text (`0.11`).
  5. `Oto/Settings/OtoRowActions.swift:36`: `OtoRowButton` hover uses opaque `OtoPalette.wash`.
  6. `Oto/Settings/IntelligencePane.swift:562`: per-app cleanup mode badge capsule uses opaque `OtoPalette.wash`.
  7. `TextEditor` without `.scrollContentBackground(.hidden)` appears in four places:
     - `Oto/Settings/DictationPane.swift:245` ("Try it" field — solid black rectangle in screenshot)
     - `Oto/Settings/SnippetsPane.swift:158` (snippet expansion editor)
     - `Oto/Settings/IntelligencePane.swift:349` (custom transform instruction)
     - `Oto/Settings/IntelligencePane.swift:698` (per-app custom cleanup instruction)
  8. `OtoTests/Theme/OtoThemeTests.swift` asserts exact grayscale luminance behavior on `OtoPalette.NS.*` (including `wash`, `hover`, `hairline`, `ink`, `ground`, `settingsGround`) and `Oto/Onboarding/OnboardingTheme.swift` uses `OtoPalette.ink` and `OtoPalette.ground`. Keeping `OtoPalette.NS.*` untouched preserves both Onboarding and all existing theme tests.
  9. `Oto/Settings/SettingsUIState.swift:45` initializes `var axTrusted = false` instead of seeding `AXIsProcessTrusted()`, and only refreshes on `onAppear` / `NSApplication.didBecomeActiveNotification`. Neither `SettingsUIState` nor `DictationPane` observes `DistributedNotificationCenter` (`"com.apple.accessibility.api"`), and clicking `Accessibility Settings` in `DictationPane.swift:187-194` does not poll for trust changes (unlike `OnboardingFlow.swift:139`). As a result, toggling Accessibility in System Settings side-by-side leaves `Requires Accessibility` stuck on screen.
  10. `Oto/Settings/GeneralPane.swift:157-160` renders `OtoPanelNote("Top places the pill under the menu bar. Bottom places it above the Dock. Drag the pill to move it and it snaps into place.")`.
  11. `Oto/Settings/DictationPane.swift:187-194` (`Accessibility Settings`) and `DictationPane.swift:443-448` (`Remove`) use `.buttonStyle(.bordered)` `.controlSize(.small)` rectangular buttons instead of the capsule pill style used by `Allow` (`OtoStatusAction`).

## Assumptions Questioned

- **Should we change `OtoPalette.wash` / `hover` / `hairline` globally?**
  No. `OtoThemeTests.swift` tests `OtoPalette.white(_:for:)` on `NSColor` tokens assuming opaque grayscale pairs, and `OtoPalette` was designed for opaque surfaces. Instead, Settings controls that sit on the translucent `.hudWindow` shell should use translucent semantic fills (`Color.primary.opacity(...)` with Increase Contrast / Reduce Transparency awareness), matching `OtoKey` and `OtoShortcutPill`.
- **Should `TextEditor` in sheets (`SnippetsPane`, `IntelligencePane` per-app sheet) also get the reusable translucent well?**
  Yes. Even in sheets, `.scrollContentBackground(.hidden)` inside a subtle rounded well (`OtoTextWell`) removes the sharp-cornered opaque black slab and unifies all multi-line editors across Settings.
- **Does `OtoStatusAction` need a hairline stroke in addition to a translucent fill?**
  Yes — a subtle `0.5pt–0.75pt` `Color.primary.opacity(0.10)` stroke (strengthened under Increase Contrast to `0.24`) keeps capsules legible on both bright and dark wallpapers without looking heavy.

## Exact File Changes

1. **`Oto/UI/Theme/OtoControls.swift`**
   - Add a small shared translucent surface helper (e.g. `OtoGlassWell` / semantic static helpers on `OtoControls` or `OtoTextWell` view modifier) that respects `@Environment(\.colorSchemeContrast)` and `@Environment(\.accessibilityReduceTransparency)`:
     - Resting fill: `Color.primary.opacity(0.08)` (or `Color(nsColor: .controlBackgroundColor)` when `reduceTransparency` is true).
     - Hover fill: `Color.primary.opacity(0.13)`.
     - Subtle hairline stroke: `Color.primary.opacity(colorSchemeContrast == .increased ? 0.26 : 0.10)`.
   - Update `OtoStatus`, `OtoStatusFace`, `OtoStatusAction`, and `OtoProgressStatus`:
     - Replace default `OtoPalette.wash` / `OtoPalette.hover` fills with translucent `Color.primary.opacity(0.08)` resting / `0.13` hover (still supporting optional `fill:` overrides if a caller passes one).
     - Add a subtle capsule `strokeBorder` (`0.75pt`, `Color.primary.opacity(0.10)` / `0.26` in Increase Contrast).
     - Switch text `.foregroundStyle(OtoPalette.ink)` to `.foregroundStyle(.primary)` so AppKit vibrancy renders crisp text on glass.
   - Add `OtoActionPill` (reusable translucent capsule button sharing the exact capsule geometry, translucent fill `Color.primary.opacity(0.08)` resting / `0.13` hover, `0.75pt` hairline stroke, `11.5pt` `.medium` label, and `OtoBounce()` press physics of `OtoStatusAction`, with an optional `destructive: Bool = false` flag that tints the label/hover subtly red for destructive actions like `Remove`).
   - Add `OtoTextWell` (reusable multi-line `TextEditor` wrapper):
     - Applies `.scrollContentBackground(.hidden)`, inner padding (`horizontal: 6, vertical: 6`), optional placeholder overlay when text is empty, and a rounded translucent well (`RoundedRectangle(cornerRadius: 8, style: .continuous)` filled with `Color.primary.opacity(0.05)` and stroked with `Color.primary.opacity(0.10)` / `0.26` in Increase Contrast).

2. **`Oto/Settings/OtoEmptyState.swift`**
   - Icon tile (`tile`): replace `OtoPalette.wash` fill and `OtoPalette.hairline` stroke with translucent `Color.primary.opacity(0.07)` fill + `Color.primary.opacity(0.10)` hairline stroke (respecting Increase Contrast / Reduce Transparency), and `.foregroundStyle(.primary)` on the symbol and title.
   - Category chips (`Names`, `Jargon`, `Shorthand`): replace `OtoPalette.wash` fill and `OtoPalette.hairline` stroke with translucent `Color.primary.opacity(0.07)` fill + `Color.primary.opacity(0.10)` hairline stroke, and `.foregroundStyle(.primary)` on the label.
   - Primary CTA button (`Add your first rule` / `Add your first snippet`): replace the custom opaque `OtoPalette.ink` / `OtoPalette.ground` rounded rectangle with native `.buttonStyle(.borderedProminent)` and `.controlSize(.large)` (matches the native accent switch and system controls).

3. **`Oto/Settings/OtoRowActions.swift`**
   - Replace `hovering ? OtoPalette.wash : Color.clear` (line 36) with `hovering ? Color.primary.opacity(0.08) : Color.clear`.
   - Switch default `tint` / label foregrounds from `OtoPalette.ink` to `Color.primary` where appropriate on translucent cards.

4. **`Oto/Settings/DictationPane.swift`**
   - Replace raw `TextEditor(text: $trialText)` (lines 245-247) with `OtoTextWell(text: $trialText, placeholder: "Click here and dictate to test…", minHeight: 70)`.
   - Replace `Button("Accessibility Settings")` (lines 187-194) with `OtoStatusAction(text: "Accessibility Settings", tone: .warn, help: "Open System Settings → Privacy & Security → Accessibility")` (or `OtoActionPill`), and trigger `uiState.startAccessibilityTrustPolling()` on click so granting in System Settings immediately hides the row.
   - Replace `Button("Remove", role: .destructive)` in `cohereModelRow` (lines 443-448) with `OtoActionPill("Remove", destructive: true, help: "Delete the downloaded Cohere model files from disk")` so it matches the translucent capsule pill style of `Allow` while remaining clearly destructive.

5. **`Oto/Settings/GeneralPane.swift`**
   - Remove the `OtoPanelNote("Top places the pill under the menu bar. Bottom places it above the Dock. Drag the pill to move it and it snaps into place.")` block (lines 157-160).

6. **`Oto/Settings/SettingsUIState.swift`**
   - Seed `axTrusted = AXIsProcessTrusted()` in `init` so the `Requires Accessibility` row never flashes when already trusted.
   - Observe `DistributedNotificationCenter.default()` for `NSNotification.Name("com.apple.accessibility.api")` (canceling observer in `deinit`) and call `refreshPermissions()` immediately plus a `250ms` follow-up check (macOS TCC can lag slightly behind the distributed notification).
   - Add `startAccessibilityTrustPolling()` (polls `refreshPermissions()` every 1s for up to 30s, stopping immediately once `axTrusted == true`) called when the user clicks `Accessibility Settings` in `DictationPane` or `Allow` in `AccessibilityRow`.

7. **`Oto/Settings/SnippetsPane.swift`**
   - Replace raw `TextEditor(text: $expansion)` + manual placeholder `ZStack` (lines 150-160) with `OtoTextWell(text: $expansion, placeholder: "Expansion text…", minHeight: 90)`.

8. **`Oto/Settings/IntelligencePane.swift`**
   - Line 562: replace `.background(OtoPalette.wash, in: Capsule())` on the per-app rule mode pill with translucent `Color.primary.opacity(0.08)` + subtle hairline stroke.
   - Lines 340-354 and 697-710: replace raw `TextEditor` + manual placeholder `ZStack` with `OtoTextWell` (preserving `.font(.system(size: 12))`, `minHeight: 56`, `.accessibilityLabel(...)`, and `.onChange`).

## Verification Steps

1. **Build:** `xcodebuild -scheme Oto -destination 'platform=macOS' build` — zero warnings/errors.
2. **Unit tests:** `xcodebuild test -scheme Oto -destination 'platform=macOS'` — all tests pass, including `OtoThemeTests`.
3. **Visual verification in the running `.app`:**
   - Open Settings in Dark Mode over a light/colorful wallpaper and Light Mode:
     - **General:** verify the Flow Bar section no longer shows *"Top places the pill under the menu bar…"* note.
     - **Dictation:** verify `Allow` / `Ready` / `Not prepared` pill, `Remove` pill (Cohere), and `Accessibility Settings` pill all share the translucent frosted capsule look; verify `Requires Accessibility` disappears immediately when Accessibility is allowed (including toggling side-by-side in System Settings); verify the **Try it** box is a translucent rounded well with placeholder text (no black rectangle).
     - **Privacy:** verify Microphone and Accessibility `Allow` / `Allowed` pills blend cleanly with the frosted card.
     - **Dictionary / Snippets / History (empty states):** verify the `[A]` icon tile, `Names / Jargon / Shorthand` chips, and `Add your first rule` button blend natively with the frosted window.
     - **Intelligence:** verify per-app rule mode pill and custom instruction `TextEditor` wells have no opaque dark blocks.
   - Toggle **System Settings → Accessibility → Display → Increase Contrast** and **Reduce Transparency** to confirm borders sharpen and fills stay legible.

## Risks / Deferred Decisions

- **Placeholder alignment inside `TextEditor`:** SwiftUI's `TextEditor` has internal `NSTextContainer` line fragment padding (~5 pt horizontal, ~0–2 pt top). We will verify placeholder alignment visually so the caret aligns cleanly with the placeholder's first character.
- **Light Mode contrast:** `Color.primary.opacity(0.07–0.08)` is dark-tinted in Light Mode and light-tinted in Dark Mode, which automatically gives subtle contrast on both translucent surfaces without hardcoding light/dark values.

- **Ad-hoc signed Debug builds & macOS TCC:** When running a freshly rebuilt ad-hoc-signed Debug `.app`, macOS TCC may still return `AXIsProcessTrusted() == false` for the new binary's CDHash even though an older "Oto" entry is checked in System Settings → Privacy & Security → Accessibility. Toggling that entry off and back on (or signing with a stable team identity) resolves the stale TCC entry; our `DistributedNotificationCenter` + polling fix ensures that as soon as TCC reports trusted, the row disappears immediately.

## Open Questions

- **Empty-state primary CTA (`Add your first rule`):** Confirm if you want native macOS accent-blue `.buttonStyle(.borderedProminent)` (plan default) or a translucent frosted pill matching `Allow`.
