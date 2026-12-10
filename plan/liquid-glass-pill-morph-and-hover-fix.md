# Plan: Liquid Glass Refraction Pill, Smooth In-Panel Morphing & Cleanup Hover Fix

## Goal

1. Upgrade the Flow Bar pill to authentic Apple **Liquid Glass with optical refraction** using macOS 26/27 `NSGlassEffectView` (`.clear` style, uncut specular rim, `effectIsInteractive = true`, translucent tinted glass body).
2. Eliminate pill state-transition morph stutter and flicker by keeping the transparent `NSPanel` at a fixed canvas width and smoothly animating the centered `NSGlassEffectView` capsule inside the panel, plus removing hard `animated: false` shrink snaps.
3. Fix the hover flicker on `OtoSegmented` (Auto Cleanup `None / Light / Medium` buttons) by isolating hover state per segment and removing the re-evaluated `.glassEffect` backdrop on hover.

## Spec Sources

- `MacOSX27.2.sdk/System/Library/Frameworks/AppKit.framework/Versions/C/Headers/NSGlassEffectView.h`:
  - `NSGlassEffectView.Style.clear` (`API_AVAILABLE(macos(26.0))`)
  - `NSGlassEffectView.effectIsInteractive` (`API_AVAILABLE(macos(27.0))`)
  - `NSGlassEffectView.cornerRadius`, `NSGlassEffectView.tintColor`, `NSGlassEffectView.contentView`
- `Docs/START_HERE_PRODUCT.md` — Flow Bar is the custom surface; Reduce Transparency and Reduce Motion must remain honored.

## Facts Verified Against Local SDK & Codebase

- `NSGlassEffectView.h` in `MacOSX27.2.sdk` confirms `.clear` style (line 18) and `effectIsInteractive` property (line 45).
- `Oto/UI/FlowBar/PillLayers.swift`:
  - Line 289 sets `glass.style = .regular` and lines 297–300 attach `glassMask` inset by `0.5 pt`, clipping away the system specular refraction edge.
  - `bg` (`scrimAlpha = 0.12`) and `PillPalette` (`waistAlpha = 0.74`) paint a heavy opaque-ish gradient over the glass, hiding behind-window refraction.
- `Oto/UI/FlowBar/FlowBarPanel.swift:413` resizes the `NSPanel` window frame (`panel.animator().setFrame`) on every state change, causing WindowServer resize stutter and `layoutChrome()` mask/frame resets mid-animation.
- `Oto/UI/FlowBar/FlowBarController.swift:556, 581` forces `animated: !shrink`, snapping visuals off abruptly whenever the pill narrows (e.g. `Cleaning` → `inserting`).
- `Oto/UI/Theme/OtoControls.swift:46-140` (`OtoSegmented`) stores `@State private var hoveredOption` on the parent view, causing `.background { Color.clear.glassEffect(.regular, in: .capsule) }` to re-evaluate and re-sample on every pointer enter/exit.

## Assumptions Questioned

- **Will a fixed-width transparent `NSPanel` intercept clicks outside the visible pill?**
  No — `PillContentView.hitTest(_:)` will check `glass.frame.contains(point)` and return `nil` outside the capsule, so macOS passes clicks outside the visible pill straight through to the underlying window.
- **Will `PillLayersTests` stay compatible?**
  Yes — `PillLayersTests` constructs `PillContentView(frame: ...)` headlessly without an `NSPanel`, calls `pill.layout(width: w)`, and checks `pill.glassIsCapsule()`, `pill.inkFillsGlass()`, `pill.scrimOpacity() == Float(PillChrome.scrimAlpha)`, and `pill.rampWaistAlpha() == PillPalette.waistAlpha`. Keeping `glass` centered at `targetWidth` inside `bounds` (and sizing `bounds` to `width + 2*glassMargin` when `window == nil`) keeps every geometry and color test green.

## Exact File Changes

1. **`Oto/UI/FlowBar/PillColor.swift`**
   - Lower `PillPalette` translucent ramp alphas (`tipAlpha: 0.04`, `softAlpha: 0.10`, `midAlpha: 0.18`, `deepAlpha: 0.24`, `waistAlpha: 0.28`) so Apple's `.clear` Liquid Glass refraction shines through while keeping color tinting legible (Reduce Transparency still forces alpha `1.0`).

2. **`Oto/UI/FlowBar/PillLayers.swift`**
   - Switch `glass.style = .clear` and set `glass.effectIsInteractive = true`.
   - Remove `glassMask` clipping (`glass.layer?.mask = nil`) so Apple's native curved specular refraction rim renders intact.
   - Lower `PillChrome.scrimAlpha` from `0.12` to `0.04` and soften `sheenRimTop` / `sheenBody` / `sheenRimBottom` (`0.22 / 0.06 / 0.10`).
   - Center `glass.frame` horizontally within `bounds` using `displayedWidth` (initialized to `targetWidth`, smoothly interpolated via an interruptible `CADisplayLink` spring/ease-out animation when `layout(width:animated:)` changes width on a live window, or snapped immediately when `animated == false` or `window == nil`).
   - Update `hitTest(_:)` to return `nil` when `point` is outside `glass.frame`.
   - Expose `var glassFrameInView: CGRect { glass.frame }` for `FlowBarPanel.frameForMorph`.

3. **`Oto/UI/FlowBar/FlowBarPanel.swift`**
   - Keep the `NSPanel` at a fixed transparent canvas width (`FlowBarPanel.canvasWidth = 340`) centered on the pinned screen — `resize(to:position:)` animates the pill's width inside `PillContentView` instead of calling `panel.animator().setFrame(...)`!
   - Update `frameForMorph` to return `panel.frame` offset to `content.glassFrameInView` so the Catcher morph still launches from the exact visible capsule rect.
   - Update `moveToSlot` / `setFrame` to position the fixed-width canvas centered on the screen (so the centered capsule sits at the exact horizontal center).

4. **`Oto/UI/FlowBar/FlowBarController.swift`**
   - Pass `animated: true` (respecting `model.motionFrozen`) for visual transitions in `syncPanel` instead of hard-snapping with `animated: !shrink`, since `inkMask` cleanly clips artwork to the smoothly morphing capsule.

5. **`Oto/UI/Theme/OtoControls.swift`**
   - Refactor `OtoSegmented` so each segment is a private `OtoSegmentButton` owning its own `@State private var hovering = false`, and replace the hover-re-evaluated `.glassEffect` track background with a stable translucent capsule well (`Color.primary.opacity(0.08)` / `Color(NSColor.controlBackgroundColor)` under Reduce Transparency) so hovering never flickers.

## Verification Steps

1. Run `xcodebuild test -scheme Oto -destination 'platform=macOS' -only-testing:OtoTests` — verify all tests pass.
2. Build the `.app` (`xcodebuild -scheme Oto -destination 'platform=macOS' build`) and launch it (`open <path-to-Oto.app>`).
3. Verify visually:
   - Flow Bar pill renders with Apple Liquid Glass refraction and specular rim.
   - Rapid state transitions (`recording` → `finalizing` → `Cleaning` → `inserting`) morph smoothly inside the fixed panel with no flicker.
   - Hovering over Auto Cleanup (`None / Light / Medium`) buttons in Settings → Intelligence has zero flicker.
