# Plan: Fix Missed Catcher on Non-Editable Web & Widget Focus (Zero False Catchers)

## Goal

Fix places where the Catcher fails to launch when no text field is active (empty webpages/Electron backgrounds and non-text interactive widgets inside webviews), while strictly preserving every fail-open guard that prevents false Catchers on active text fields (Electron/WebKit/Muse composers, spreadsheets, terminals, Spotlight/Raycast overlays, and custom GPU surfaces).

## Spec Sources

- `Docs/START_HERE_PRODUCT.md` — keep transcripts recoverable; never drop text into a void; never fire a false catcher on an active text field.
- `OtoTests/FocusPolicyTests.swift` — documents the exact historical false-catcher shapes (Claude `-25212`, Muse `AXButton`-in-`AXWebArea`, spreadsheets `AXTable`/`AXCell`, `AXGroup` composers, `CaretOpaqueApps` terminals/IDEs).

## Facts Verified Against Local SDK & Codebase

- **`Oto/Services/EditableFocusCheck.swift:205-214` (`nonEditableContainerRoles`):**
  - Commit `21900fe` removed `"AXWebArea"` and `"AXRootWebArea"` from `nonEditableContainerRoles`.
  - When a user clicks an empty webpage or background in Safari, Chrome, Arc, Brave, Spotify, or an Electron app, `AXFocusedUIElement` is the root `AXWebArea`/`AXRootWebArea` with `hasPositiveEditableSignal == false` and `publishesCaret == false`. `classify()` falls through to `.unknown`, Oto posts `Cmd+V` into the void, `DeliveryVerification` sees `.unverifiable`, and the Catcher never launches.
  - Meanwhile, active inputs inside browsers/Electron (`<input>`, `<textarea>`, `contenteditable`) focus a child `AXTextField`, `AXTextArea`, `AXGroup`, or `AXButton` — or, for `designMode="on"` documents, report `AXIsEditable == true` / settable `AXSelectedTextRange` (`hasEditableSignal == true` → `.editable`).
- **`Oto/Services/EditableFocusCheck.swift:282-297` (`webContentHidesEditable`):**
  - Currently walks up 24 parent hops to `AXWebArea` for *every* role except `AXWebArea`, `AXRootWebArea`, and `readOnlyContentRoles`.
  - That marks `AXCheckBox`, `AXRadioButton`, `AXSlider`, `AXPopUpButton`, `AXDisclosureTriangle`, `AXScrollBar`, `AXMenuItem`, `AXTabGroup`, `AXToolbar`, `AXList`, `AXOutline`, and `AXScrollArea` inside any browser or Electron app as `.editable`, suppressing the Catcher even though none of them can host a text caret.
  - The parent walk was only added for the measured Muse composer shape (a leaf `AXButton` inside `AXWebArea`).
- **Fail-open guards preserved untouched:**
  - `CaretOpaqueApps` (terminals, VS Code, Cursor, Zed, JetBrains, etc.) short-circuit to `.unknown`.
  - `AXGroup`, `AXTable`, `AXRow`, `AXCell`, `AXLayoutArea`, `AXBrowser`, `AXUnknown`, `AXApplication` stay `.unknown` (fail-open).
  - `appHasLiveAXWithoutFocus` still returns `false` (`.unknown`) when a focused window exists and `AXFocusedUIElement` returns `.noValue` (auto-focused Electron composers before first keystroke).
  - `LiveFocusCheck.liveRead` still refuses to override system-wide `.unknown` when system-wide saw a non-error element (preserving Spotlight/Raycast overlays).

## Assumptions Questioned

- **Could restoring `AXWebArea` / `AXRootWebArea` to `nonEditableContainerRoles` fire a false catcher on Google Docs, Notion, Slack, Claude, or Muse?**
  No:
  - Google Docs / Notion / Slack / Claude / ChatGPT focus an inner `AXTextArea` or `AXGroup` (not the root `AXWebArea`).
  - Muse focuses an inner `AXButton` inside `AXWebArea` (still covered by the `AXButton` parent-walk rule).
  - Any `designMode` / editable `AXWebArea` has `AXIsEditable == true` or settable `AXSelectedTextRange`, so `hasEditableSignal == true` returns `.editable` before `nonEditableContainerRoles` is checked.
- **Could tightening `webContentHidesEditable`'s parent walk to `AXButton` break `AXGroup` composers?**
  No — `AXGroup` is NOT in `nonEditableRoles` or `nonEditableContainerRoles`, so even if `webContentHidesEditable` returns `false`, `AXGroup` still resolves to `.unknown` (fail-open, pastes normally) unless it has an explicit editable signal (in which case it resolves to `.editable`).

## Exact File Changes

1. **`Oto/Services/EditableFocusCheck.swift`**
   - Add `"AXWebArea"` and `"AXRootWebArea"` back to `nonEditableContainerRoles` (diverts to `.noField` only when `!publishesCaret && !hasEditableSignal`). Keep `AXGroup`, `AXTable`, `AXRow`, `AXCell`, `AXLayoutArea`, `AXBrowser`, `AXUnknown`, and `AXApplication` excluded (fail-open).
   - In `webContentHidesEditable(element:)`: keep the explicit attribute checks (`AXEditableAncestor`, `AXHighestEditableAncestor`, `AXIsEditable == true`) for all roles, and restrict the 24-hop parent walk up to `AXWebArea` to `selfRole == kAXButtonRole as String` (the measured Muse composer shape) so web checkboxes, sliders, popups, tabs, lists, scrollbars, and toolbars divert to `.noField`.

2. **`OtoTests/FocusPolicyTests.swift`**
   - Update `caretlessContainerDivertsOnlyWithoutACaretOrEditableSignal` so `"AXWebArea"` and `"AXRootWebArea"` are asserted to divert to `.noField` when `publishesCaret == false && hasEditableSignal == false`, while still returning `.unknown` when `publishesCaret == true` and `.editable` when `hasEditableSignal == true`.
   - Keep explicit assertions that `AXGroup`, `AXLayoutArea`, `AXBrowser`, `AXTable`, `AXRow`, `AXCell`, `AXUnknown`, and `AXApplication` stay `.unknown` (fail-open).

## Verification Steps

1. Run `xcodebuild test -scheme Oto -destination 'platform=macOS' -only-testing:OtoTests` — verify all tests pass.
2. Manual check in the `.app`:
   - Click empty webpage background in Safari/Chrome/Arc or Spotify/Electron → dictate → Catcher launches.
   - Click a checkbox/slider/tab/list item inside a webpage or Settings → dictate → Catcher launches.
   - Click inside active composers (Safari/Chrome text box, Claude, Conductor, Slack, Muse, Terminal, Notes) → dictate → pastes directly with **zero** false Catchers.

## Risks / Deferred Decisions

- Browser-hosted pure `<canvas>` text editors (e.g. web Figma in Chrome) that keep focus on root `AXWebArea` without mounting a hidden `<textarea>` / `contenteditable` node would divert to the Catcher (keeping the transcript recoverable with 1-click Copy/Paste). Native desktop Figma and all `CaretOpaqueApps` are unaffected.

## Open Questions

None.
