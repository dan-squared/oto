//
//  PillLayers.swift
//  Oto
//
//  Slice 6B v8: the pill's GPU renderer. One layer-backed NSView, zero
//  SwiftUI: a frosted-glass capsule hosts all the artwork (background scrim,
//  bars, dots, labels, spinner). Motion is two clocks: DATA (one loudness
//  level + ripple phase per vsync, actions disabled) and MOTION (the loader's
//  chase glide as an infinite CAAnimation interpolating on the render server —
//  zero MainActor work per frame, no timers, no Metal).
//  Overflow is caged by masksToBounds (sublayers) + clipsToBounds (subviews).
//
//  Colour: the body ramp, the veil and the frost tint are one
//  `PillPalette` (PillColor.swift) resolved from the user's pill colour —
//  graphite (black glass) by default, six swatches in Settings → General.
//  Every colour shares the same stop count, locations and alphas; only hue
//  moves.
//
//  Hierarchy (AppKit only guarantees the glass CONTENT view sits inside the
//  glass, so the artwork is reparented, never layered underneath it):
//
//  PillContentView (drag; NO rect clip — the material's own edge must not be
//                   chopped where the capsule touches the bounds)
//  └── NSGlassEffectView (regular, capsule)
//      └── ink (contentView, layer-backed, masked to the capsule so no
//               group can ever paint outside the silhouette)
//          ├── bg (scrim, capsule inset 1 pt; solid fallback under Reduce
//          │       Transparency)
//          ├── tintGradient (the colour body ramp; mask = the capsule)
//          │   └── sheen (one feathered top → body → bottom highlight)
//          ├── 10 bars, 9 chase dots (CALayers)
//          └── label, shineLabel, spinner (subviews)
//
//  Chrome rule (v3): no stroked layer touches the silhouette. Every edge is
//  either a mask's antialiasing or a gradient stop — a hard 1 pt rim on a
//  26 pt pill reads as a drawn outline, which is exactly what the previous
//  rimStroke/rimGradient pair produced.
//
//  Geometry: relaxed compact (80.85×26.4 recording). Elements shrink, count
//  stays: 10 thin bars, 9 chase dots. No record dot — it was removed on
//  2026-11-01 so the capsule is just its wave; the width table in
//  VisualizerMath follows the row.
//

import AppKit
import QuartzCore

/// Pill chrome constants, in one place so the look is swappable.
enum PillChrome {
    /// Dark-tinted legibility floor under the body ramp so white text and bars
    /// stay readable (≥4.5:1 effective contrast combined with `.darkAqua`
    /// appearance and body ramp waist) over bright Light-Mode windows while
    /// keeping Apple's `.clear` Liquid Glass optical refraction visible.
    /// Snaps to 1.0 under Reduce Transparency.
    nonisolated static let scrimAlpha: CGFloat = 0.32

    /// Stained-glass tint alpha applied to `NSGlassEffectView.tintColor` for
    /// chromatic pills (Crimson, Pink, Violet, Ocean). An alpha-1.0 tintColor
    /// floods NSGlassEffectView with a solid wash; 0.18 preserves full optical
    /// refraction while tinting the glass cleanly like Graphite.
    nonisolated static let glassTintAlpha: CGFloat = 0.18

    /// The scrim's colour is per-palette (`PillPalette.scrim`): the veil is
    /// colour *density*, so it darkens the body without greying it.

    /// The veil stops this far inside the silhouette. A capsule that reaches
    /// the edge puts its own dark antialiasing exactly on the rim, where the
    /// material is most translucent — the rim then reads dark instead of lit.
    /// 1 pt in, the body covers it.
    nonisolated static let scrimInset: CGFloat = 1.0

    /// Colour crossfade when the user picks another pill colour. Long enough
    /// to read as a material change (the ramp + the veil move together),
    /// short enough that the pill never lags the click.
    nonisolated static let colorMorphDuration: Double = 0.22

    // MARK: - Body ramp
    //
    // The ramp itself lives in `PillPalette` (PillColor.swift): hue is the
    // user's choice, density is the pill's. It used to be six hard-coded red
    // stops here; that recipe is now the crimson case of the same five-stop
    // math, reproduced to within a couple of points, so nothing about the
    // shipped red look was lost in the move.
    //
    // The structure is unchanged and still measured from the inspiration:
    // hue constant, only lightness moves — deepest at the horizontal middle,
    // softening to a pale, light-catching tip at each cap. AXIAL, not radial
    // (a radial ramp's falloff is tied to the half-height on a 26 pt pill and
    // flattened the whole body into one dark block).

    /// The lit edge, v3: **no stroke anywhere**. The rim is a *gradient* —
    /// a bright top band that feathers into the body, a soft highlight under
    /// it, nothing through the waist, and a dim reflected band at the bottom.
    /// Every boundary here is a gradient stop or the capsule mask's own
    /// antialiasing, so there is no line to read as an outline.
    ///
    /// What this replaced (and why): `rimGradient` was a gradient painted
    /// through a 1 pt inset capsule *stroke*. A 1 pt hard band on a 26 pt pill
    /// is a third of the perceived colour, and its bottom stop was darker than
    /// the body beside it — literally a dark hairline at the silhouette.
    nonisolated static let sheenRimTop = NSColor(white: 1, alpha: 0.22)
    /// Body highlight just under the top rim — complements NSGlassEffectView's
    /// real specular refraction rim without looking painted.
    nonisolated static let sheenBody = NSColor(white: 1, alpha: 0.06)
    nonisolated static let sheenWaist = NSColor(white: 1, alpha: 0)
    /// Reflected rim at the bottom: dimmer, never dark.
    nonisolated static let sheenRimBottom = NSColor(white: 1, alpha: 0.10)

    /// Sheen stops. Start = top (`ink` is non-flipped: y = 1 is the top), so
    /// location 0 is the rim and 1 is the bottom edge.
    nonisolated static let sheenStops: [(location: CGFloat, color: NSColor)] = [
        (0.00, sheenRimTop),
        (0.14, sheenBody),
        (0.42, sheenWaist),
        (0.84, sheenWaist),
        (1.00, sheenRimBottom),
    ]

    nonisolated static var sheenLocations: [NSNumber] {
        sheenStops.map { NSNumber(value: Double($0.location)) }
    }

    nonisolated static var sheenColors: [CGColor] {
        sheenStops.map { $0.color.cgColor }
    }
}

/// Display-only work-verb label: a stock `NSTextField` label that is also
/// mouse-transparent. The shine overlay sits topmost over the base label;
/// returning nil from hit-testing lets every press fall through to the
/// base label / content view beneath, so the pill's press-drag grab works
/// starting on shimmering text exactly as it does on plain text. (Drag is
/// owned by `PillContentView.mouseDown`, the pill carries no buttons, and
/// the overlay is AX-hidden — nothing needs events on it, ever.)
private final class ShineLabel: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Which layer group is visible. Maps 1:1 from FlowBarState (+ notice).
/// v6: no stagnant dots at either end — preparing renders bars (waves from
/// frame one), completion renders nothing (vanish path). Dots exist only
/// as the working loader (finalizing/inserting).
enum PillVisual: Equatable {
    case bars
    case dots
    case dotsSpinner
    case message
    /// E2 live-model work: joint label + divider + spinner layout at a
    /// measured dynamic width (`Cleanup` / preset name — one word max).
    /// Transient working state (preparing/recording family) — controller-latched from
    /// the work feed, never state-mapped (same as `.message`), never an
    /// end-state or error pixel (v6/v7 rules).
    case work
    /// Real-time streaming Liquid Glass caption pill: sharp committed words
    /// inline with softly blurred upcoming/volatile words and a spinning ring,
    /// smoothly morphed from `.bars` and bounded to ≤3 lines.
    case streaming

    /// Pill case → layer group. Nil renders nothing (hidden).
    /// v7: failures never reach the pill (concise menu status owns them).
    /// `.message` renders only the controller-latched over-limit Copied
    /// pill — same size as recording, so the switch is a re-render, never
    /// a resize.
    nonisolated static func forState(_ state: FlowBarState) -> PillVisual? {
        switch state {
        case .hidden: nil
        case .preparing: .bars
        case .recording: .bars
        case .finalizing, .inserting: .dotsSpinner
        case .message: .message
        }
    }
}

/// Drag source (Phase 8): the pill carries no buttons, so every
/// press-drag is a move. Origins are screen-space, grab-offset corrected.
@MainActor
protocol PillDragDelegate: AnyObject {
    func pillDragBegan()
    func pillDragMoved(toOrigin screenOrigin: NSPoint)
    func pillDragEnded(moved: Bool)
}

/// Weak trampoline for `PillContentView`'s width-morph `CADisplayLink` so
/// the display link never retains the view.
@MainActor
private final class WeakMorphLinkTarget: NSObject {
    weak var owner: PillContentView?

    init(owner: PillContentView) {
        self.owner = owner
    }

    @objc func tick(_ link: CADisplayLink) {
        guard let owner else {
            link.invalidate()
            return
        }
        owner.stepWidthMorph(link)
    }
}

@MainActor
final class PillContentView: NSView {
    nonisolated static let padding: CGFloat = 8.25
    /// Horizontal breathing room between the window edge and the glass
    /// capsule. The glass material's outer edge (blur kernel, anti-aliased
    /// curve) extends slightly past its frame at the left/right tangent
    /// points; without this margin the window boundary clips it, producing
    /// a visibly chopped curve at each end.
    nonisolated static let glassMargin: CGFloat = 2.0

    /// Frosted chrome. `ink` is the glass's content view — the glass header
    /// only guarantees that view sits inside the effect, so all artwork
    /// lives there.
    private let glass = NSGlassEffectView()
    private let ink = NSView()
    private let bg = CAShapeLayer()
    /// Glass stack: `tintGradient` is the axial body ramp; `sheen` is its only
    /// sublayer. Both are clipped cleanly to the capsule silhouette by
    /// `ink`'s `inkMask` one level up — no redundant nested mask layer.
    private let tintGradient = CAGradientLayer()
    private let sheen = CAGradientLayer()
    /// The artwork cage: the capsule mask on `ink`. It replaces the
    /// pill's old rectangular `clipsToBounds`/`masksToBounds` pair, which cut
    /// the glass's own outer edge exactly where the capsule touches the
    /// bounds (the "it is clipped" report, 2026-11-01).
    private let inkMask = CAShapeLayer()
    /// Layout caches to avoid mutating hidden bar/chase layers or calling
    /// `label.fittingSize` on every 120 Hz morph tick.
    private var lastBarsLayoutSize: CGSize = .zero
    private var lastDotsLayoutKey: (width: CGFloat, height: CGFloat, withSpinner: Bool)?
    /// Raw text measurements keyed ONLY on `text` so morphing `maxWidth` ticks
    /// never re-measure glyphs or invoke `NSTextField.fittingSize` / `sizeToFit()`.
    private var cachedRawMessageText: (text: String, measuredWidth: CGFloat, fitSize: NSSize)?
    private var cachedRawWorkText: (text: String, measuredWidth: CGFloat, height: CGFloat)?
    private var lastLayoutKey: (width: CGFloat, height: CGFloat, visual: PillVisual?, anchor: FlowBarPosition)?
    private var deferCaptionPaint = false
    /// Whether the ramp is currently carrying the colour alone (Reduce
    /// Transparency). Nil until the first applyChrome; drives a one-shot
    /// colour swap, never a per-render set (which would re-animate).
    private var rampOpaque: Bool?
    private var barLayers: [CALayer] = []
    private var chaseLayers: [CALayer] = []
    /// Native Apple spinner. Forced dark appearance so it always draws
    /// its light variant — the pill is near-black in both schemes, and
    /// the default appearance resolution can leave it dark-on-dark.
    private let spinner = NSProgressIndicator()
    private let label = NSTextField(labelWithString: "")
    /// Shine-sweep overlay (work verbs only): full-bright duplicate of
    /// `label` — same construction, so text rendering and mouse-event
    /// behavior are identical by construction. Display-only: AX-hidden
    /// (the base label stays the single AX source) and alive only while
    /// the `.work` visual is up. A `CAGradientLayer` bright window masks
    /// it (see `shineMask`); the mask's position sweeps on the render
    /// server — zero per-frame MainActor work.
    private let shineLabel = ShineLabel(labelWithString: "")
    private let shineMask = CAGradientLayer()
    private let streamingCaption = StreamingCaptionView()
    private var shineOn = false
    private var shineInstalledWidth: CGFloat = 0
    private var currentWidth: CGFloat = 0
    private var currentHeight: CGFloat = VisualizerMath.pillHeight
    private var displayedWidth: CGFloat = 0
    private var displayedHeight: CGFloat = VisualizerMath.pillHeight
    private var targetWidth: CGFloat = 0
    private var targetHeight: CGFloat = VisualizerMath.pillHeight
    private var widthVelocity: CGFloat = 0
    private var heightVelocity: CGFloat = 0
    private var lastMorphTimestamp: CFTimeInterval = 0
    private var morphLink: CADisplayLink?
    /// Screen slot anchor used inside the fixed-height panel canvas: `.top`
    /// pins the glass capsule to the top edge of `bounds` so streaming expands
    /// downward; `.bottom` pins to `y = 0` so streaming expands upward.
    var anchorPosition: FlowBarPosition = .top
    /// Critically damped spring response (seconds, ζ = 1.0 — zero overshoot,
    /// C¹ velocity continuity across rapid streaming width/height retargets).
    nonisolated static let morphSpringResponse: CFTimeInterval = 0.22
    private var currentVisual: PillVisual?
    /// Render-server motion state (v5): the chase glide and the work shine
    /// are CAAnimations interpolating on the render server — zero per-frame
    /// MainActor work. `motionVisual` tracks which visual owns installed
    /// animations so the 150 ms poll never restarts them. Data (loudness,
    /// label) and motion (chase/shine) are independent clocks by design:
    /// the analyzer stops outside recording, but the loader must stay alive.
    private var motionVisual: PillVisual?
    private var frozenMotion = false
    /// Reduce Transparency is read per render; injectable so tests never
    /// depend on the machine's accessibility settings.
    var reduceTransparencyProvider: () -> Bool = {
        NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
    }
    /// The pill's colour, read per render like the Reduce Transparency flag
    /// above (the Settings pane writes the key, the poll picks it up within
    /// one frame and crossfades). Injectable for the same reason.
    var colorProvider: () -> PillColor = { PillColor.current() }
    /// The colour currently installed on the ramp/veil. Nil until the first
    /// `applyChrome` — that first pass snaps (no crossfade from a default the
    /// user never picked).
    private var activeColor: PillColor?
    weak var dragDelegate: PillDragDelegate?
    private var dragGrabOffset = NSSize.zero
    private var dragStartMouse = NSPoint.zero
    private var dragMoved = false
    nonisolated static let dragThreshold: CGFloat = 3.0
    nonisolated static let chaseKey = "oto.chase"
    /// Shine-sweep animation key (work verbs). Same render-server discipline
    /// as the chase key above — install-guarded, never poked per frame.
    nonisolated static let shineKey = "oto.shine"
    /// Sweep pacing: explicit linear. Duration math (travel/velocity)
    /// promises constant velocity, which only holds with linear pacing —
    /// never rely on the framework default. Shared instance (effectively
    /// immutable after creation; MainActor-confined like its owning view,
    /// since CAMediaTimingFunction is not Sendable) so tests can pin
    /// identity, not just behavior.
    static let shinePacing = CAMediaTimingFunction(name: .linear)
    /// One chase cycle: 9 dots at ~6.7 dots/s (the old tick feel, gliding).
    nonisolated static let chaseCycle: Double = 1.35

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        // NO rect clip on the pill: the glass capsule touches the bounds at
        // its left/right extremes, so a rectangular clip chops the material's
        // own outer edge there. Overflow is caged instead by `inkMask` — the
        // same capsule, one level down — which clips with the silhouette's
        // shape instead of a box.
        clipsToBounds = false
        layer?.masksToBounds = false
        layer?.backgroundColor = NSColor.clear.cgColor

        // Native Apple Liquid Glass with optical refraction (`.clear`) and
        // macOS 27 interactive specular response. Force `.darkAqua` appearance
        // on the glass and artwork container (matching `spinner`) so white
        // bars and text maintain crisp contrast even over bright Light-Mode
        // windows. No outer mask clipping: keep the system's curved specular
        // refraction rim intact on all sides.
        let darkAppearance = NSAppearance(named: .darkAqua)
        glass.appearance = darkAppearance
        glass.style = .clear
        glass.effectIsInteractive = true
        glass.cornerRadius = VisualizerMath.pillHeight / 2
        glass.frame = bounds
        addSubview(glass)
        glass.wantsLayer = true
        ink.appearance = darkAppearance
        ink.wantsLayer = true
        ink.layer?.masksToBounds = true
        ink.layer?.backgroundColor = NSColor.clear.cgColor
        ink.autoresizingMask = [.width, .height]
        ink.frame = glass.bounds
        // The cage: a capsule mask, never a box clip.
        inkMask.fillColor = NSColor.black.cgColor
        inkMask.strokeColor = nil
        ink.layer?.mask = inkMask
        glass.contentView = ink

        let initialPalette = PillPalette(color: colorProvider())
        bg.fillColor = initialPalette.scrim
        bg.opacity = Float(PillChrome.scrimAlpha)
        // No self-drawn shadow: with masksToBounds (overflow clip) a
        // sublayer shadow would be clipped invisible — and a same-layer
        // shadow is clipped with it (classic masksToBounds gotcha). The
        // drop shadow comes from the window (hasShadow, follows the pill
        // alpha via the WindowServer), which masksToBounds never touches.
        ink.layer?.addSublayer(bg)

        // Colour glass, above the scrim (the scrim is the legibility floor;
        // the ramp is the design). Built bottom-up so the mask can clip the
        // whole subtree.
        // AXIAL, not radial: the ramp runs along the capsule's long axis
        // (pale tips → deep waist), exactly like the inspiration. A radial
        // ramp's falloff is tied to the half-height on a 26 pt pill, which
        // flattened the whole body into one dark block.
        tintGradient.type = .axial
        tintGradient.startPoint = CGPoint(x: 0.0, y: 0.5)
        tintGradient.endPoint = CGPoint(x: 1.0, y: 0.5)
        tintGradient.colors = initialPalette.bodyColors(opaque: false)
        tintGradient.locations = PillPalette.stops.map { NSNumber(value: Double($0)) }
        glass.tintColor = initialPalette.tint?.withAlphaComponent(PillChrome.glassTintAlpha)

        // The lit rim, v3: ONE feathered gradient instead of a rim stroke.
        // Bright at the top edge, a soft highlight just under it, nothing
        // through the waist, a dim reflected band at the bottom. `ink` is
        // non-flipped, so y = 1 is the top and location 0 is the top rim.
        sheen.startPoint = CGPoint(x: 0.5, y: 1.0)
        sheen.endPoint = CGPoint(x: 0.5, y: 0.0)
        sheen.colors = PillChrome.sheenColors
        sheen.locations = PillChrome.sheenLocations
        tintGradient.addSublayer(sheen)

        ink.layer?.addSublayer(tintGradient)

        for _ in 0..<VisualizerMath.barCount {
            let bar = CALayer()
            bar.backgroundColor = NSColor.white.cgColor
            bar.cornerRadius = VisualizerMath.barWidth / 2
            bar.bounds = CGRect(x: 0, y: 0, width: VisualizerMath.barWidth, height: VisualizerMath.barFullHeight)
            bar.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            barLayers.append(bar)
            ink.layer?.addSublayer(bar)
        }

        for _ in 0..<VisualizerMath.dotCount {
            let dot = CALayer()
            dot.backgroundColor = NSColor.white.cgColor
            dot.cornerRadius = VisualizerMath.chaseDot / 2
            dot.bounds = CGRect(x: 0, y: 0, width: VisualizerMath.chaseDot, height: VisualizerMath.chaseDot)
            chaseLayers.append(dot)
            ink.layer?.addSublayer(dot)
        }

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.appearance = NSAppearance(named: .darkAqua)
        spinner.frame = CGRect(x: 0, y: 0, width: VisualizerMath.spinnerSize, height: VisualizerMath.spinnerSize)
        ink.addSubview(spinner)

        label.textColor = .white
        label.font = VisualizerMath.workFont
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.usesSingleLineMode = true
        ink.addSubview(label)

        shineLabel.textColor = .white
        // Single-sourced with measurement (measureWorkText uses workFont):
        // a future size change moves base, overlay, and metrics together,
        // so the shine can never sit 1px off the glyphs.
        shineLabel.font = VisualizerMath.workFont
        shineLabel.lineBreakMode = .byTruncatingTail
        shineLabel.maximumNumberOfLines = 1
        shineLabel.usesSingleLineMode = true
        // Explicit layer: the mask below needs a host layer even before
        // first paint (subviews of a layer-backed view normally get one,
        // but this is load-bearing — never implicit).
        shineLabel.wantsLayer = true
        // Display-only duplicate: never an AX element, never a drag or
        // click target beyond what the base label already is.
        shineLabel.setAccessibilityElement(false)
        shineLabel.isHidden = true
        ink.addSubview(shineLabel)

        streamingCaption.setAccessibilityRole(.staticText)
        streamingCaption.setAccessibilityLabel("Live transcript")
        streamingCaption.isHidden = true
        ink.addSubview(streamingCaption)

        showOnly(nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("PillContentView has no nib")
    }

    // MARK: - Layout (single-source bounds sync — zero layer separation)

    /// Current visible glass capsule frame in `PillContentView` coordinates.
    var glassFrameInView: CGRect { glass.frame }

    /// Synchronizes EVERY layer in the pill (`glass`, `ink`, `bg`, `tintGradient`,
    /// `sheen`, capsule masks, AND centered bar/dot/spinner geometry) directly
    /// from the centered capsule rect inside ONE `CATransaction` with implicit
    /// actions disabled. In a fixed-width panel, `displayedWidth` glides smoothly
    /// at display vsync with zero WindowServer resize stutter.
    private func layoutChrome() {
        let m = Self.glassMargin
        let fallbackW = max(0, bounds.width - 2 * m)
        let w = displayedWidth > 0 ? min(displayedWidth, fallbackW) : fallbackW
        let fallbackH = bounds.height
        let h: CGFloat
        if window == nil {
            h = fallbackH
        } else {
            let clamped = displayedHeight > 0 ? min(displayedHeight, fallbackH) : VisualizerMath.pillHeight
            h = min(clamped, fallbackH)
        }
        let x = (bounds.width - w) / 2
        let y: CGFloat
        if window == nil || abs(bounds.height - h) < 0.5 {
            y = 0
        } else {
            switch anchorPosition {
            case .top:
                y = bounds.height - h
            case .bottom:
                y = 0
            }
        }
        let glassRect = CGRect(x: x, y: y, width: w, height: h)
        let radius = VisualizerMath.pillCornerRadius(forHeight: glassRect.height)
        if glass.frame != glassRect { glass.frame = glassRect }
        if abs(glass.cornerRadius - radius) > 0.001 { glass.cornerRadius = radius }
        if ink.frame != glass.bounds { ink.frame = glass.bounds }

        let inkBounds = ink.bounds
        let inkH = inkBounds.height
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Cancel only geometry path animations so `bg.fillColor` crossfades
        // survive layout ticks.
        bg.removeAnimation(forKey: "path")
        inkMask.removeAllAnimations()

        for layer in [tintGradient, sheen] {
            if layer.frame != inkBounds { layer.frame = inkBounds }
        }
        syncChromePaths()
        layoutVisualElements(forWidth: w, height: inkH)
        CATransaction.commit()
    }

    private var lastChromeSize: CGSize = .zero

    /// Capsule silhouettes, one path source: the scrim (inset, so its dark
    /// edge can never land on the rim), the body ramp's mask, and the ink's
    /// cage mask. All three are built from `glass.bounds` on the same frame
    /// so they can never disagree.
    private func syncChromePaths() {
        let w = glass.bounds.width
        let h = glass.bounds.height
        guard w > 0, h > 0 else { return }
        let size = CGSize(width: w, height: h)
        guard size != lastChromeSize else { return }
        lastChromeSize = size
        let radius = VisualizerMath.pillCornerRadius(forHeight: h)
        let capsule = CGPath(
            roundedRect: CGRect(origin: .zero, size: size),
            cornerWidth: radius, cornerHeight: radius, transform: nil
        )
        inkMask.frame = CGRect(origin: .zero, size: size)
        inkMask.path = capsule
        let inset = PillChrome.scrimInset
        let inner = CGSize(width: max(0, w - inset * 2), height: max(0, h - inset * 2))
        let innerRadius = max(0, min(inner.height / 2, radius - inset))
        bg.path = CGPath(
            roundedRect: CGRect(x: inset, y: inset, width: inner.width, height: inner.height),
            cornerWidth: innerRadius, cornerHeight: innerRadius, transform: nil
        )
    }

    /// Centers bars, chase dots, spinner, and message label for the live pill
    /// capsule width (`glass.bounds.width`). Called inside `layoutChrome()`
    /// with implicit actions disabled so inner artwork glides smoothly centered
    /// as the window frame expands or contracts.
    private func layoutVisualElements(forWidth width: CGFloat, height h: CGFloat) {
        let midY = h / 2
        if currentVisual == .bars || currentVisual == nil {
            let barsSize = CGSize(width: width, height: h)
            if barsSize != lastBarsLayoutSize {
                lastBarsLayoutSize = barsSize
                let barsBlock = CGFloat(VisualizerMath.barCount) * VisualizerMath.barPitch
                let x = (width - barsBlock) / 2
                for (i, bar) in barLayers.enumerated() {
                    bar.position = CGPoint(x: x + CGFloat(i) * VisualizerMath.barPitch + VisualizerMath.barPitch / 2, y: midY)
                }
            }
        }

        let isDots = currentVisual == .dots || currentVisual == .dotsSpinner
        var dotsBlock: CGFloat = 0
        var dotsX: CGFloat = 0
        if isDots {
            let withSpinner = currentVisual == .dotsSpinner
            dotsBlock = CGFloat(VisualizerMath.dotCount - 1) * VisualizerMath.chasePitch + VisualizerMath.chaseDot
            dotsX = withSpinner
                ? (width - (dotsBlock + 6.6 + VisualizerMath.spinnerSize)) / 2
                : (width - dotsBlock) / 2
            let dotsKey = (width: width, height: h, withSpinner: withSpinner)
            if lastDotsLayoutKey?.width != dotsKey.width
                || lastDotsLayoutKey?.height != dotsKey.height
                || lastDotsLayoutKey?.withSpinner != dotsKey.withSpinner
            {
                lastDotsLayoutKey = dotsKey
                for (i, dot) in chaseLayers.enumerated() {
                    dot.position = CGPoint(x: dotsX + CGFloat(i) * VisualizerMath.chasePitch + VisualizerMath.chaseDot / 2, y: midY)
                }
            }
        }
        if currentVisual == .message {
            let maxLabelW = max(0, width - VisualizerMath.messagePadding * 2)
            let text = label.stringValue
            let raw = measuredMessageText(for: text)
            let labelW = min(max(ceil(raw.fitSize.width) + 2, raw.measuredWidth), maxLabelW)
            let labelH = min(label.frame.size.height > 0 ? label.frame.size.height : ceil(raw.fitSize.height), h)
            var f = label.frame
            f.size.width = labelW
            f.size.height = labelH
            f.origin.x = label.alignment == .center
                ? (width - f.size.width) / 2
                : VisualizerMath.messagePadding
            f.origin.y = max(0, (h - f.size.height) / 2)
            label.frame = f
        } else if currentVisual == .work {
            let raw = measuredWorkText(for: label.stringValue)
            let chromeTail = VisualizerMath.workPadding
                + VisualizerMath.workSpinnerGap
                + VisualizerMath.spinnerSize
                + VisualizerMath.workPadding
            let labelW = min(raw.measuredWidth, max(0, width - chromeTail))
            let labelH = min(raw.height > 0 ? raw.height : label.frame.size.height, h)
            let labelFrame = CGRect(
                x: VisualizerMath.workPadding, y: max(0, (h - labelH) / 2),
                width: labelW, height: labelH
            )
            label.frame = labelFrame
            if shineOn {
                shineLabel.frame = labelFrame
            }
            spinner.setFrameOrigin(NSPoint(
                x: VisualizerMath.workPadding + labelW + VisualizerMath.workSpinnerGap,
                y: midY - VisualizerMath.spinnerSize / 2
            ))
        } else if currentVisual == .streaming {
            let padX = StreamingCaptionLayout.horizontalPadding
            let padY = StreamingCaptionLayout.verticalPadding
            // Size the caption view to the target capsule dimensions so text
            // never re-wraps mid-morph; pin its TOP edge to `h - padY` in
            // non-flipped `ink` coordinates so line 1 stays anchored 12 pt
            // below the top rim and never clips during 1->2->3 line expansion.
            let layoutW = targetWidth > 0 ? targetWidth : width
            let layoutH = targetHeight > 0 ? targetHeight : h
            let captionW = max(0, layoutW - padX * 2)
            let captionH = max(0, layoutH - padY * 2)
            let captionRect = CGRect(
                x: padX,
                y: h - padY - captionH,
                width: captionW,
                height: captionH
            )
            if streamingCaption.frame != captionRect {
                if deferCaptionPaint {
                    streamingCaption.suppressLayoutPaint = true
                }
                streamingCaption.frame = captionRect
            }
        } else if isDots {
            spinner.setFrameOrigin(NSPoint(
                x: dotsX + dotsBlock + 6.6,
                y: midY - VisualizerMath.spinnerSize / 2
            ))
            label.frame = CGRect(
                x: Self.padding, y: 0,
                width: max(0, width - Self.padding * 2), height: h
            )
        } else {
            label.frame = CGRect(
                x: Self.padding, y: 0,
                width: max(0, width - Self.padding * 2), height: h
            )
        }
    }

    override func layout() {
        super.layout()
        layoutChrome()
    }

    func layout(
        width: CGFloat,
        height: CGFloat = VisualizerMath.pillHeight,
        animated: Bool = false,
        deferCaptionPaint: Bool = false
    ) {
        let key = (width: width, height: height, visual: currentVisual, anchor: anchorPosition)
        if let last = lastLayoutKey,
           last.width == key.width,
           last.height == key.height,
           last.visual == key.visual,
           last.anchor == key.anchor,
           abs(displayedWidth - width) < 0.001,
           abs(displayedHeight - height) < 0.001,
           morphLink == nil
        {
            return
        }
        currentWidth = width
        currentHeight = height
        self.deferCaptionPaint = deferCaptionPaint
        defer { self.deferCaptionPaint = false }
        if window == nil {
            // Headless unit tests construct PillContentView without an NSPanel:
            // size the view directly so test assertions inspect the target size.
            stopWidthMorph()
            displayedWidth = width
            displayedHeight = height
            targetWidth = width
            targetHeight = height
            let m = Self.glassMargin
            let targetSize = NSSize(width: width + 2 * m, height: height)
            if frame.size != targetSize {
                setFrameSize(targetSize)
            }
            layoutChrome()
            lastLayoutKey = key
            return
        }
        let widthDelta = abs(width - displayedWidth)
        let heightDelta = abs(height - displayedHeight)
        if !animated || frozenMotion || displayedWidth <= 0 || (widthDelta < 0.5 && heightDelta < 0.5) {
            stopWidthMorph()
            displayedWidth = width
            displayedHeight = height
            targetWidth = width
            targetHeight = height
            layoutChrome()
            lastLayoutKey = key
            return
        }
        guard abs(width - targetWidth) >= 0.5 || abs(height - targetHeight) >= 0.5 else { return }
        targetWidth = width
        targetHeight = height
        lastLayoutKey = nil
        layoutChrome()
        if morphLink == nil {
            lastMorphTimestamp = CACurrentMediaTime()
            let linkTarget = WeakMorphLinkTarget(owner: self)
            let link = displayLink(target: linkTarget, selector: #selector(WeakMorphLinkTarget.tick(_:)))
            link.add(to: .main, forMode: .common)
            morphLink = link
        }
    }

    private func measuredMessageText(for text: String) -> (measuredWidth: CGFloat, fitSize: NSSize) {
        if let cached = cachedRawMessageText, cached.text == text {
            return (cached.measuredWidth, cached.fitSize)
        }
        let measured = ceil(VisualizerMath.measureWorkText(text)) + VisualizerMath.messageTextSlack
        let fit = label.fittingSize
        cachedRawMessageText = (text, measured, fit)
        return (measured, fit)
    }

    private func measuredWorkText(for text: String) -> (measuredWidth: CGFloat, height: CGFloat) {
        if let cached = cachedRawWorkText, cached.text == text {
            return (cached.measuredWidth, cached.height)
        }
        let measured = ceil(VisualizerMath.measureWorkText(text)) + VisualizerMath.workTextSlack
        let height = label.fittingSize.height
        cachedRawWorkText = (text, measured, height)
        return (measured, height)
    }

    fileprivate func stepWidthMorph(_ link: CADisplayLink) {
        let now = link.timestamp
        let dt = lastMorphTimestamp > 0
            ? min(1.0 / 30.0, max(1.0 / 240.0, now - lastMorphTimestamp))
            : (1.0 / 60.0)
        lastMorphTimestamp = now

        // Exact analytical critically damped spring (ζ = 1.0, zero overshoot):
        // preserves continuous velocity when targets retarget mid-flight as
        // streaming words arrive.
        let omega = CGFloat(2.0 * Double.pi / Self.morphSpringResponse)
        let dtCG = CGFloat(dt)
        let decay = exp(-omega * dtCG)

        let dx = displayedWidth - targetWidth
        let nextDx = (dx + (widthVelocity + omega * dx) * dtCG) * decay
        widthVelocity = (widthVelocity - (widthVelocity + omega * dx) * omega * dtCG) * decay
        displayedWidth = targetWidth + nextDx

        let dy = displayedHeight - targetHeight
        let nextDy = (dy + (heightVelocity + omega * dy) * dtCG) * decay
        heightVelocity = (heightVelocity - (heightVelocity + omega * dy) * omega * dtCG) * decay
        displayedHeight = targetHeight + nextDy

        let widthSettled = abs(displayedWidth - targetWidth) < 0.25 && abs(widthVelocity) < 0.5
        let heightSettled = abs(displayedHeight - targetHeight) < 0.25 && abs(heightVelocity) < 0.5
        if widthSettled && heightSettled {
            displayedWidth = targetWidth
            displayedHeight = targetHeight
            stopWidthMorph()
        }
        layoutChrome()
    }

    private func stopWidthMorph() {
        morphLink?.invalidate()
        morphLink = nil
        widthVelocity = 0
        heightVelocity = 0
        lastMorphTimestamp = 0
    }

    // MARK: - Render (cheap property sets; fades ride the render server)

    /// The pill carries no controls: every press inside the visible glass
    /// capsule is a drag. Presses in the transparent canvas outside the
    /// capsule return `nil` so clicks pass straight through to underlying apps.
    override func hitTest(_ point: NSPoint) -> NSView? {
        glass.frame.contains(point) ? self : nil
    }

    /// Group switch with a render-server fade. Call before `layout(width:)`
    /// so centering (which depends on the visible group) is exact.
    /// `animated=false` kills the outgoing group instantly (no fade-out):
    /// used on shrink transitions, where a fading group would overflow the
    /// already-narrower frame (v4 F1b).
    func show(visual: PillVisual, animated: Bool = true) {
        if visual != currentVisual || !animated {
            // Stop render-server motion FIRST (an attached infinite opacity
            // animation would override the fade-out below and the dying
            // group would never leave) — EXCEPT dots ↔ dotsSpinner, which
            // share one wave: restarting it on preparing→finalizing would
            // visibly rewind mid-flight.
            let keepWave = animated && isChase(currentVisual) && isChase(visual)
            if !keepWave { stopMotionAnimations() }
            showOnly(visual, animated: animated)
            // Shine lives and dies with the work visual only (a sweep over
            // the Copied notice would teach "working" for a confirmation).
            if visual != .work { removeShine() }
            currentVisual = visual
        }
        ensureMotion(for: visual)
    }

    private func isChase(_ visual: PillVisual?) -> Bool {
        visual == .dots || visual == .dotsSpinner
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            suspendAnimations()
        }
    }

    /// Stops every off-screen render-server animation and spinner when the
    /// panel orders out (`hide()` / `hideNow()`). Clearing `currentVisual`
    /// guarantees the next show re-establishes visibility and motion cleanly.
    func suspendAnimations() {
        stopWidthMorph()
        stopMotionAnimations()
        barLayers.forEach { $0.removeAllAnimations() }
        chaseLayers.forEach { $0.removeAllAnimations() }
        streamingCaption.stopAnimations()
        streamingCaption.isHidden = true
        removeShine()
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        currentVisual = nil
        lastBarsLayoutSize = .zero
        lastDotsLayoutKey = nil
        cachedRawMessageText = nil
        cachedRawWorkText = nil
        lastLayoutKey = nil
        displayedWidth = 0
        displayedHeight = VisualizerMath.pillHeight
        targetWidth = 0
        targetHeight = VisualizerMath.pillHeight
    }

    // MARK: - Render-server motion (v5: true GPU, zero per-frame CPU)

    /// Idempotent: installs the motion for `visual` unless it already runs.
    /// The poll calls `show` every 150 ms — restarting a CAAnimation there
    /// would rewind the wave 6.7×/s (visible stutter). The `motionVisual`
    /// guard makes re-entry free.
    private func ensureMotion(for visual: PillVisual?) {
        guard motionVisual != visual else { return }
        stopMotionAnimations()
        guard !frozenMotion else {
            motionVisual = visual
            return
        }
        switch visual {
        case .bars:
            // The wave is data-driven (loudness + ripple per vsync); there is
            // no render-server motion in the recording state since the record
            // dot was removed.
            break
        case .dots, .dotsSpinner:
            startChaseAnimation()
        case .message, .work, .streaming, .none:
            break
        }
        motionVisual = visual
    }

    /// Traveling brightness wave: every dot runs the SAME 12-sample pulse
    /// (sampled from VisualizerMath so pixels agree with the tested model),
    /// staggered by one dot-step via beginTime. At commit time the wave is
    /// already mid-flight — no spin-up pop. Interpolated on the render
    /// server at display refresh; the MainActor does nothing per frame.
    private func startChaseAnimation() {
        let cycle = Self.chaseCycle
        let step = cycle / Double(VisualizerMath.dotCount)
        let samples = 12
        let values: [NSNumber] = (0..<samples).map { j in
            NSNumber(value: VisualizerMath.dotOpacityContinuous(
                index: 0, head: Double(j) * Double(VisualizerMath.dotCount) / Double(samples - 1)
            ))
        }
        let keyTimes: [NSNumber] = (0..<samples).map { j in
            NSNumber(value: Double(j) / Double(samples - 1))
        }
        let t0 = CACurrentMediaTime()
        for (i, dot) in chaseLayers.enumerated() {
            let anim = CAKeyframeAnimation(keyPath: "opacity")
            anim.values = values
            anim.keyTimes = keyTimes
            anim.duration = cycle
            anim.repeatCount = .infinity
            anim.isRemovedOnCompletion = false
            // Negative stagger: dot i is already i steps into its cycle,
            // so dot 0 is brightest and the tail falls off — instantly.
            anim.beginTime = t0 - Double(i) * step
            dot.opacity = 1
            dot.add(anim, forKey: Self.chaseKey)
        }
    }

    private func stopMotionAnimations() {
        chaseLayers.forEach { $0.removeAnimation(forKey: Self.chaseKey) }
        motionVisual = nil
    }

    // MARK: - Work shimmer (traveling shine on the work verb)

    /// Installs the shine sweep over the current label content. Idempotent:
    /// repolls with identical text+frame are free — the wave is never
    /// restarted mid-flight (same discipline as `ensureMotion`). A text or
    /// width change reinstalls from scratch (rare: the work verb is fixed
    /// per run). Per explicit product direction (2026-10-05) this installs
    /// regardless of Reduce Motion; content accessibility is unchanged.
    private func installShine() {
        let text = label.stringValue
        let frame = label.frame
        guard !text.isEmpty, frame.width > 0, frame.height > 0 else { return }
        if shineOn, shineLabel.stringValue == text, shineInstalledWidth == frame.width {
            shineLabel.isHidden = false
            return
        }
        // (Re)install: kill the old sweep first so a text change never
        // stacks two waves.
        shineMask.removeAnimation(forKey: Self.shineKey)
        shineLabel.stringValue = text
        shineLabel.frame = frame
        shineLabel.isHidden = false
        label.textColor = NSColor.white.withAlphaComponent(VisualizerMath.shineBaseAlpha)
        // Bright window: soft band `band` wide at the gradient center.
        // The mask is oversized (label + one band each side) so the sweep
        // starts/ends fully off-text — no edge pops, ever. Direction is
        // EXPLICITLY horizontal: CAGradientLayer defaults to vertical
        // (top-to-bottom), which renders as a static stripe through the
        // letters and ignores the X sweep entirely (seen on device).
        let band = VisualizerMath.shineBandWidth(forLabelWidth: frame.width)
        let travelW = frame.width + 2 * band
        let halfFraction = (band / 2) / travelW
        shineMask.colors = [
            NSColor.clear.cgColor, NSColor.white.cgColor,
            NSColor.white.cgColor, NSColor.clear.cgColor,
        ]
        shineMask.startPoint = CGPoint(x: 0, y: 0.5)
        shineMask.endPoint = CGPoint(x: 1, y: 0.5)
        shineMask.locations = [
            NSNumber(value: 0.5 - halfFraction), NSNumber(value: 0.5),
            NSNumber(value: 0.5), NSNumber(value: 0.5 + halfFraction),
        ]
        shineMask.bounds = CGRect(x: 0, y: 0, width: travelW, height: frame.height)
        // Band center == mask x by construction (band sits at the gradient
        // center): sweep the center from fully-left to fully-right.
        let anim = CABasicAnimation(keyPath: "position.x")
        anim.fromValue = -band
        anim.toValue = frame.width + band
        anim.duration = VisualizerMath.shineDuration(forLabelWidth: frame.width)
        anim.timingFunction = Self.shinePacing
        anim.repeatCount = .infinity
        anim.isRemovedOnCompletion = false
        shineMask.position = CGPoint(x: frame.width + band, y: frame.height / 2)
        shineLabel.layer?.mask = shineMask
        shineMask.add(anim, forKey: Self.shineKey)
        shineOn = true
        shineInstalledWidth = frame.width
    }

    /// Tears down the sweep and restores the base label to full white.
    /// Safe when absent (guard) — called on every visual switch out of
    /// `.work` and on window teardown. Deliberately NOT called from
    /// `stopMotionAnimations()`: that funnel also runs per-poll under
    /// Reduce Motion, which would restart the wave 6.7×/s.
    private func removeShine() {
        shineLabel.isHidden = true
        guard shineOn else { return }
        shineMask.removeAnimation(forKey: Self.shineKey)
        shineLabel.layer?.mask = nil
        label.textColor = .white
        shineOn = false
        shineInstalledWidth = 0
    }

    // MARK: - Loudness-driven bars (poll path)

    /// One loudness level + ripple phase → 10 bar scales.
    /// `animated` glides the poll's ~6.7 Hz targets (the live display-link
    /// path skips this and sets at vsync); `reduceMotion` holds one still,
    /// shaped row instead.
    private func applyBarScales(
        level: Float, time: Double, animated: Bool, reduceMotion: Bool
    ) {
        CATransaction.begin()
        if animated {
            // Buttery (v7): each poll's targets glide 0.12s easeOut from
            // the current presentation, so the slow poll clock never reads
            // as stiffness. (The live path owns 1:1 vsync sets instead.)
            CATransaction.setAnimationDuration(0.12)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        } else {
            CATransaction.setDisableActions(true)
        }
        for (i, bar) in barLayers.enumerated() {
            let scale: Float = reduceMotion
                ? VisualizerMath.staticScale(index: i)
                : VisualizerMath.barScale(index: i, level: level, time: time)
            bar.transform = CATransform3DMakeScale(1, max(0.02, CGFloat(scale)), 1)
        }
        CATransaction.commit()
    }

    /// Per-data-push values (poll clock, ≤6.7 Hz). Touches ONLY data-driven
    /// properties: bar scales + label text. The chase lives on the render
    /// server (see above) and is never poked here — data rate and motion
    /// rate are independent clocks by design.
    func update(
        level: Float, time: Double, text: String?, centerText: Bool,
        reduceMotion: Bool, liveValues: Bool = false
    ) {
        if reduceMotion != frozenMotion {
            frozenMotion = reduceMotion
            // Force motion re-evaluation on the freeze/unfreeze edge.
            motionVisual = nil
        }
        // Chrome first: Reduce Transparency may have flipped since the last
        // poll, and the scrim under the artwork must be right before paint.
        applyChrome()
        // Instant sets: label text + frozen statics (never glide).
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if currentVisual == .message {
            let textChanged = (text != nil && text != label.stringValue)
            if let text, textChanged {
                label.stringValue = text
                cachedRawMessageText = nil
                lastLayoutKey = nil
                label.sizeToFit()
            }
            label.alignment = centerText ? .center : .left
            // Vertically center: an NSTextField draws from the top of a
            // tall frame, so fit the label to its text and center it in
            // the pill with messagePadding horizontal air and messageTextSlack
            // so AppKit never ellipsizes centered text on exact fit.
            let h = VisualizerMath.pillHeight
            let maxLabelW = max(0, currentWidth - VisualizerMath.messagePadding * 2)
            let raw = measuredMessageText(for: label.stringValue)
            let labelW = min(max(ceil(raw.fitSize.width) + 2, raw.measuredWidth), maxLabelW)
            let labelH = min(label.frame.size.height > 0 ? label.frame.size.height : ceil(raw.fitSize.height), h)
            var f = label.frame
            f.size.width = labelW
            f.size.height = labelH
            f.origin.x = centerText ? (currentWidth - f.size.width) / 2 : VisualizerMath.messagePadding
            f.origin.y = max(0, (h - f.size.height) / 2)
            label.frame = f
        } else if currentVisual == .work {
            // Joint layout: [padding][text][gap][spinner][padding], matching
            // VisualizerMath.workPillWidth chrome (same slack — single
            // source, exact-fit truncation can never recur).
            if let text, text != label.stringValue {
                label.stringValue = text
                cachedRawWorkText = nil
                lastLayoutKey = nil
                label.sizeToFit()
            }
            label.alignment = .left
            let h = VisualizerMath.pillHeight
            let raw = measuredWorkText(for: label.stringValue)
            let chromeTail = VisualizerMath.workPadding
                + VisualizerMath.workSpinnerGap
                + VisualizerMath.spinnerSize
                + VisualizerMath.workPadding
            let labelW = min(raw.measuredWidth, max(0, currentWidth - chromeTail))
            let labelH = min(raw.height > 0 ? raw.height : label.frame.size.height, h)
            label.frame = CGRect(
                x: VisualizerMath.workPadding, y: max(0, (h - labelH) / 2),
                width: labelW, height: labelH
            )
            spinner.setFrameOrigin(NSPoint(
                x: VisualizerMath.workPadding + labelW + VisualizerMath.workSpinnerGap,
                y: h / 2 - VisualizerMath.spinnerSize / 2
            ))
        }
        if reduceMotion {
            // Frozen: statics only, no animations (Reduce Motion contract).
            if currentVisual == .dots || currentVisual == .dotsSpinner {
                chaseLayers.forEach { $0.opacity = 0.6 }
            }
        }
        CATransaction.commit()
        if currentVisual == .bars, !liveValues {
            applyBarScales(
                level: level, time: time,
                animated: !reduceMotion, reduceMotion: reduceMotion
            )
        }
        if reduceMotion {
            stopMotionAnimations()
            motionVisual = currentVisual
        } else {
            ensureMotion(for: currentVisual)
        }
        if currentVisual == .dotsSpinner || currentVisual == .work, !reduceMotion { spinner.startAnimation(nil) }
        else { spinner.stopAnimation(nil) }
        spinner.isHidden = reduceMotion || (currentVisual != .dotsSpinner && currentVisual != .work)
        // Shine sweep on the work verb (render-server wave; idempotent
        // across refreshes — see installShine). Gated on !reduceMotion so
        // Reduce Motion stops all continuous animations across the pill.
        if currentVisual == .work && !reduceMotion {
            installShine()
        } else {
            removeShine()
        }
    }

    /// Updates the live streaming caption surface (sharp committed words +
    /// Gaussian-blurred volatile upcoming words + inline 8-dot ring).
    func updateStreaming(
        committed: String,
        volatile: String,
        didTruncateTop: Bool,
        reduceMotion: Bool
    ) {
        if reduceMotion != frozenMotion {
            frozenMotion = reduceMotion
            motionVisual = nil
        }
        applyChrome()
        streamingCaption.update(
            committed: committed,
            volatile: volatile,
            didTruncateTop: didTruncateTop,
            reduceMotion: reduceMotion
        )
    }

    /// Vsync path (display link owns delivery): instant 1:1 sets, no glide.
    /// At 60/120 Hz the data IS the motion — a 0.12s glide would smear it.
    /// Actions disabled, no allocation, MainActor-only.
    func setLiveLevels(level: Float, time: Double) {
        guard currentVisual == .bars, !frozenMotion else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, bar) in barLayers.enumerated() {
            let scale = VisualizerMath.barScale(index: i, level: level, time: time)
            bar.transform = CATransform3DMakeScale(1, max(0.02, CGFloat(scale)), 1)
        }
        CATransaction.commit()
    }

    /// Glass on, or opaque ramp + solid scrim when the user asked for reduced
    /// transparency. Never hides `glass` because `ink` (all artwork) lives in
    /// `glass.contentView` — hiding `glass` would hide the entire pill.
    private func applyChrome() {
        let reduceTransparency = reduceTransparencyProvider()
        if glass.isHidden { glass.isHidden = false }
        let opacity: Float = reduceTransparency ? 1 : Float(PillChrome.scrimAlpha)
        if bg.opacity != opacity { bg.opacity = opacity }

        // Colour: the ramp, the veil and the frost tint all move together, so
        // a palette change lands as one material change. Guard makes repeat
        // calls free. Under Reduce Transparency the frost is covered by the
        // opaque scrim + alpha-1 body ramp — flat colour glass, never grey.
        let color = colorProvider()
        guard activeColor != color || rampOpaque != reduceTransparency else { return }
        let firstInstall = activeColor == nil && rampOpaque == nil
        activeColor = color
        rampOpaque = reduceTransparency
        let palette = PillPalette(color: color)
        CATransaction.begin()
        if firstInstall {
            CATransaction.setDisableActions(true)
        } else {
            CATransaction.setAnimationDuration(PillChrome.colorMorphDuration)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        }
        tintGradient.colors = palette.bodyColors(opaque: reduceTransparency)
        bg.fillColor = palette.scrim
        CATransaction.commit()
        // Stained-glass tint: low alpha keeps NSGlassEffectView's optical
        // refraction intact on colored pills instead of flooding solid color.
        glass.tintColor = palette.tint?.withAlphaComponent(PillChrome.glassTintAlpha)
    }

    /// Group visibility with a render-server fade. Model values flip
    /// immediately (assertable headless); pixels interpolate on the GPU.
    /// v6: 0.15s — buttery fast, no float.
    private func showOnly(_ visual: PillVisual?, animated: Bool = true) {
        CATransaction.begin()
        if animated {
            CATransaction.setAnimationDuration(0.15)
        } else {
            CATransaction.setDisableActions(true)
        }
        let barsOn = visual == .bars
        barLayers.forEach { $0.opacity = barsOn ? 1 : 0 }
        let dotsOn = visual == .dots || visual == .dotsSpinner
        chaseLayers.forEach { $0.opacity = dotsOn ? 1 : 0 }
        CATransaction.commit()
        label.isHidden = visual != .message && visual != .work
        // Shine overlay tracks the base label's visibility exactly (the
        // sweep itself is installed/torn down separately).
        shineLabel.isHidden = visual != .work
        streamingCaption.isHidden = visual != .streaming
        if visual != .streaming { streamingCaption.stopAnimations() }
        if visual != .dotsSpinner && visual != .work { spinner.stopAnimation(nil); spinner.isHidden = true }
    }

    // MARK: - Drag and snap (Phase 8)

    /// Nonactivating panel: without this, press-drag never reaches us.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard event.buttonNumber == 0, let window else { return }
        // Grab-offset: the pill follows the finger, it never jumps.
        let mouse = NSEvent.mouseLocation
        dragStartMouse = mouse
        dragGrabOffset = NSSize(
            width: mouse.x - window.frame.origin.x,
            height: mouse.y - window.frame.origin.y
        )
        dragMoved = false
    }

    override func mouseDragged(with event: NSEvent) {
        let mouse = NSEvent.mouseLocation
        if !dragMoved {
            let dx = mouse.x - dragStartMouse.x
            let dy = mouse.y - dragStartMouse.y
            guard hypot(dx, dy) >= Self.dragThreshold else { return }
            dragMoved = true
            dragDelegate?.pillDragBegan()
        }
        dragDelegate?.pillDragMoved(toOrigin: NSPoint(
            x: mouse.x - dragGrabOffset.width,
            y: mouse.y - dragGrabOffset.height
        ))
    }

    override func mouseUp(with event: NSEvent) {
        let moved = dragMoved
        dragMoved = false
        if moved {
            dragDelegate?.pillDragEnded(moved: true)
        }
    }

    // MARK: - Test hooks (layer model values, no window needed)

    func barOpacity(_ i: Int) -> Float { barLayers[i].opacity }
    /// Work joint-layout frames (label, spinner) for the frame-containment
    /// test: the spinner must sit snug to the right edge (no dead space
    /// beyond padding) with the full label left of it.
    func workLayoutFrames() -> (label: CGRect, spinner: CGRect) {
        (label.frame, spinner.frame)
    }
    func messageLayoutFrame() -> CGRect { label.frame }
    /// True when AppKit's text cell would ellipsize the current message label
    /// at its laid-out frame (verified via `NSTextFieldCell.expansionFrame`).
    func messageIsTruncated() -> Bool {
        guard let cell = label.cell as? NSTextFieldCell else { return false }
        return cell.expansionFrame(withFrame: label.bounds, in: label) != .zero
    }
    func chaseOpacity(_ i: Int) -> Float { chaseLayers[i].opacity }
    func barScaleY(_ i: Int) -> CGFloat { barLayers[i].transform.m22 }
    func spinnerHidden() -> Bool { spinner.isHidden }
    func labelText() -> String { label.stringValue }
    func chaseHasAnimation() -> Bool {
        chaseLayers.allSatisfy { $0.animation(forKey: Self.chaseKey) != nil }
    }
    /// Shine-sweep model values (headless-assertable like the chase hooks):
    /// sweep installed, overlay content/visibility/geometry, base dim.
    func shineHasAnimation() -> Bool {
        shineMask.animation(forKey: Self.shineKey) != nil
    }
    func shineOverlayText() -> String { shineLabel.stringValue }
    func shineOverlayHidden() -> Bool { shineLabel.isHidden }
    func shineOverlayFrame() -> CGRect { shineLabel.frame }
    func shineBaseAlpha() -> CGFloat { label.textColor?.alphaComponent ?? -1 }
    /// Gradient sweep direction: the band must travel horizontally. This
    /// pins the exact bug class that animation-existence checks cannot see
    /// (a vertical gradient renders a static stripe and ignores the sweep).
    func shineGradientIsHorizontal() -> Bool {
        shineMask.startPoint == CGPoint(x: 0, y: 0.5)
            && shineMask.endPoint == CGPoint(x: 1, y: 0.5)
    }
    /// Sweep pacing pin: the installed wave must carry the shared linear
    /// pacing (identity — same object, not merely equal behavior), or the
    /// constant-velocity promise in VisualizerMath silently breaks.
    func shineSweepIsLinear() -> Bool {
        (shineMask.animation(forKey: Self.shineKey) as? CABasicAnimation)?.timingFunction === Self.shinePacing
    }
    func chaseAnimationCount() -> Int {
        chaseLayers.filter { $0.animation(forKey: Self.chaseKey) != nil }.count
    }
    func chaseBeginTime(_ i: Int) -> TimeInterval {
        chaseLayers[i].animation(forKey: Self.chaseKey)?.beginTime ?? -1
    }
    func contentMaskedToBounds() -> Bool { layer?.masksToBounds == true }
    /// v3 overflow cage: the artwork is clipped by a CAPSULE mask on `ink`,
    /// not by the pill's bounding rect (a box clip chops the material's own
    /// edge where the capsule touches the bounds).
    func inkMaskIsCapsule() -> Bool {
        guard let mask = ink.layer?.mask as? CAShapeLayer,
              let path = mask.path,
              mask.strokeColor == nil else { return false }
        return path.boundingBox == glass.bounds
    }
    /// Verifies no redundant nested capsule mask sits on `tintGradient`.
    func hasRedundantTintMask() -> Bool { tintGradient.mask != nil }
    func glassIsDarkAqua() -> Bool { glass.appearance?.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }
    /// Chrome rule pin: no stroked layer touches the silhouette. Every edge
    /// must be a mask's antialiasing or a gradient stop — a 1 pt round stroke
    /// on a 26 pt pill reads as a drawn black outline.
    func chromeHasNoStrokedOutline() -> Bool {
        func isStrokedShape(_ layer: CALayer) -> Bool {
            guard let shape = layer as? CAShapeLayer else { return false }
            return shape.strokeColor != nil && shape.fillColor == nil
        }
        for layer in ink.layer?.sublayers ?? [] {
            if isStrokedShape(layer) { return false }
            if let mask = layer.mask, isStrokedShape(mask) { return false }
            for inner in layer.sublayers ?? [] {
                if isStrokedShape(inner) { return false }
                if let mask = inner.mask, isStrokedShape(mask) { return false }
            }
        }
        return true
    }
    /// Glass chrome contracts: the effect is up, capsule-shaped, filled by
    /// its ink content view, and the artwork lives inside that ink (never
    /// layered under the glass, whose z-order AppKit does not guarantee).
    func glassVisible() -> Bool { !glass.isHidden }
    func glassIsCapsule() -> Bool {
        let m = Self.glassMargin
        let expected = CGRect(
            x: m, y: 0,
            width: max(0, bounds.width - 2 * m), height: bounds.height
        )
        return abs(glass.cornerRadius - bounds.height / 2) < 0.001
            && glass.frame == expected
    }
    func inkFillsGlass() -> Bool {
        glass.contentView === ink && ink.frame == glass.bounds
    }
    func artworkIsInsideInk() -> Bool {
        label.superview === ink && spinner.superview === ink
            && shineLabel.superview === ink
            && streamingCaption.superview === ink
            && barLayers.allSatisfy { $0.superlayer === ink.layer }
            && chaseLayers.allSatisfy { $0.superlayer === ink.layer }
            && bg.superlayer === ink.layer
    }
    func streamingCaptionVisible() -> Bool { !streamingCaption.isHidden }
    func streamingRevealAnimating() -> Bool { streamingCaption.revealAnimating }
    func streamingCaptionFrame() -> CGRect { streamingCaption.frame }
    func streamingCommittedText() -> String { streamingCaption.visibleCommittedText }
    func streamingVolatileText() -> String { streamingCaption.visibleVolatileText }
    func streamingCaretVisible() -> Bool { streamingCaption.caretVisible }
    func streamingCaretAnimating() -> Bool { streamingCaption.caretAnimating }
    /// Scrim opacity: the glass look at scrimAlpha, solid under Reduce
    /// Transparency.
    func scrimOpacity() -> Float { bg.opacity }
    /// Palette hooks: the waist stop (index 4 — the pixel the user judges),
    /// the frost tint and the veil, so the colour contract is assertable
    /// headless (no window, no material).
    func rampWaistColor() -> NSColor? {
        guard let colors = tintGradient.colors as? [CGColor], colors.count > 4 else { return nil }
        return NSColor(cgColor: colors[4])?.usingColorSpace(.sRGB)
    }
    func rampWaistAlpha() -> CGFloat {
        guard let colors = tintGradient.colors as? [CGColor], colors.count > 4 else { return -1 }
        return colors[4].alpha
    }
    func rampStopCount() -> Int { tintGradient.colors?.count ?? 0 }
    func frostTint() -> NSColor? { glass.tintColor }
    func veilColor() -> CGColor? { bg.fillColor }
}
