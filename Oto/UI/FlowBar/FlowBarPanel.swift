//
//  FlowBarPanel.swift
//  Oto
//
//  Slice 6B: the pill's NSPanel owner. Panels are AppKit-only (NSPanel
//  appears in NEITHER SwiftUI nor SwiftUICore swiftinterfaces — verified);
//  the bridge is NSHostingView (SwiftUI.NSHostingView, no AppKit header —
//  verified compiling). Width motion is owned HERE (AppKit frame animator):
//  SwiftUI content crossfades only, never resizes itself.
//
//  Positioning chain, pinned per session (never re-resolved mid-session):
//  target screen → mouse screen → main → origin-zero screen. Step 1 matches
//  on deviceDescription["NSScreenNumber"] — NSScreen.CGDirectDisplayID is
//  NS_REFINED_FOR_SWIFT with no Swift spelling (compile-proven 2026-09-22),
//  so the property path is unusable from Swift; the number technique is the
//  same one RealTargetCapture uses, hence consistent.
//

import AppKit
import QuartzCore

/// Weak trampoline for `CADisplayLink` so the display link never retains
/// `FlowBarPanel` (breaks the strong retain cycle and auto-invalidates if the
/// panel deallocates while a link is still scheduled).
@MainActor
private final class WeakDisplayLinkTarget: NSObject {
    weak var owner: FlowBarPanel?

    init(owner: FlowBarPanel) {
        self.owner = owner
    }

    @objc func tick(_ link: CADisplayLink) {
        guard let owner else {
            link.invalidate()
            return
        }
        owner.pushLiveValues(link)
    }
}

@MainActor
final class FlowBarPanel {
    private let panel: NSPanel
    private let content: PillContentView
    private(set) var pinnedSessionID: UUID?
    private(set) var pinnedScreen: NSScreen?
    /// Which positioning step resolved (1–4). Recorded for the 6B matrix:
    /// single-screen sign-off covers fallbacks only.
    private(set) var lastStep = 0
    private(set) var currentWidth: CGFloat = 0
    private(set) var currentHeight: CGFloat = VisualizerMath.pillHeight
    /// Slot the panel frame currently sits in. Set in `setFrame` (the
    /// single funnel every geometry path routes through), cleared with
    /// the other pins on hide. Lets `show()` detect a Settings flip at
    /// constant width — `resize` alone is width-gated and would swallow it.
    private var currentSlot: FlowBarPosition?
    /// Vsync values-link state (fluid waves). Nil unless bars are live.
    private var valuesLink: CADisplayLink?
    private var liveSource: FlowBarModel?
    private var levelBox: LevelFeedBox?
    private var liveTick: UInt64 = 0
    /// Test hook: display link active (bars rendering at vsync).
    var isLiveValues: Bool { valuesLink != nil }
    /// Drag-and-snap state (Phase 8). While true the controller renders
    /// content but never moves geometry — the finger owns the frame.
    private(set) var isDragging = false
    /// Fires when a drag finishes so the event-driven controller can resume
    /// any deferred hide without waiting for a poll timer.
    var onDragEnded: (() -> Void)?
    private var dragStartSlot = FlowBarPosition.bottom
    private var dragTargetScreen: NSScreen?
    private var lastTickedSlot: FlowBarPosition?
    private var tickGate = SnapTickGate()
    private var landTask: Task<Void, Never>?
    private var screenObserver: NSObjectProtocol?
    private var topGhost: NSPanel?
    private var bottomGhost: NSPanel?
    private var topGhostView: SnapIndicatorView?
    private var bottomGhostView: SnapIndicatorView?
    /// Ghost fade generation: a new grab supersedes a pending fade-out
    /// (same discipline as hide/morph generations).
    private var ghostGeneration = 0

    // MARK: - Shared nonactivating recipe (pill + catcher modal)

    /// Borderless nonactivating floating panel. Never becomes key on click
    /// (focus-steal defense); buttons still click. Shared by the pill and
    /// the catcher modal — one recipe, no drift.
    ///
    /// `shadow` is opt-out because the WindowServer's shadow on a small
    /// borderless capsule reads as a hard dark outline hugging the shape —
    /// exactly what made the red pill look stroked in black (2026-11-01).
    /// Dark surfaces hid it; a lit glass capsule does not. The pill turns it
    /// off and lets its own rim carry the edge; the catcher card keeps it
    /// (a 464 pt card needs its lift).
    static func makePanel(contentView: NSView, size: NSSize, shadow: Bool = true) -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.animationBehavior = .none
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = shadow
        // Layer-backed + clear all the way down: a non-layer hosting view
        // in a transparent panel can render a hairline window-shaped
        // backdrop (seen 2026-09-22). This kills it at the source.
        contentView.wantsLayer = true
        contentView.layer?.backgroundColor = NSColor.clear.cgColor
        panel.contentView = contentView
        return panel
    }

    /// SwiftUI-hosting variant (v6 stroke kill). Panel chrome identical
    /// to `makePanel` — EXCEPT it never forces `wantsLayer`: an
    /// NSHostingView owns its layer policy, and forcing one invites
    /// SwiftUI to resolve a default opaque root background (the crisp
    /// window-bounds rect in the v6 screenshots). AppKit stays out of
    /// hosting layers; transparency comes from the panel flags + the
    /// SwiftUI root's own `Color.clear`. Used ONLY by the catcher —
    /// pill + permission modal keep the proven `makePanel` path.
    static func makeHostingPanel(contentView: NSView, size: NSSize) -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.animationBehavior = .none
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.contentView = contentView
        return panel
    }

    /// Positioning chain. Returns nil only when the session has no screens
    /// (headless) — the caller keeps the pill hidden, never fabricates one.
    static func resolveScreen(displayID: CGDirectDisplayID?) -> (NSScreen, Int)? {
        if let displayID {
            let match = NSScreen.screens.first { screen in
                guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                    return false
                }
                return number.uint32Value == displayID
            }
            if let match { return (match, 1) }
        }
        let mouse = NSEvent.mouseLocation
        if let hovered = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) {
            return (hovered, 2)
        }
        if let main = NSScreen.main {
            return (main, 3)
        }
        if let origin = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens.first {
            return (origin, 4)
        }
        return nil
    }

    // MARK: - Pill instance

    /// Fixed transparent panel canvas dimensions: comfortably larger than both
    /// compact dictation pills and the max 3-line expanded streaming pill
    /// (432 × 88 pt) so all state transitions morph the centered Liquid Glass
    /// capsule purely in-panel at display vsync with zero WindowServer resize
    /// stutter or glass re-sampling flicker.
    nonisolated static let canvasWidth: CGFloat = VisualizerMath.streamingCanvasWidth
    nonisolated static let canvasHeight: CGFloat = VisualizerMath.streamingCanvasHeight

    init(width: CGFloat) {
        let windowWidth = Self.canvasWidth
        let windowHeight = Self.canvasHeight
        content = PillContentView(frame: NSRect(x: 0, y: 0, width: windowWidth, height: windowHeight))
        content.autoresizingMask = [.width, .height]
        panel = Self.makePanel(
            contentView: content,
            size: NSSize(width: windowWidth, height: windowHeight),
            shadow: false
        )
        currentWidth = width
        currentHeight = VisualizerMath.pillHeight
        content.anchorPosition = FlowBarPosition.current()
        content.layout(width: width, height: currentHeight, animated: false)
        content.dragDelegate = self
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleScreenParametersChanged()
            }
        }
    }

    isolated deinit {
        valuesLink?.invalidate()
        valuesLink = nil
        landTask?.cancel()
        landTask = nil
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
    }

    /// Re-validates `pinnedScreen` when monitors are plugged/unplugged or
    /// resolution/dock/notch geometry changes, re-clamping the visible panel.
    private func handleScreenParametersChanged() {
        guard let existing = pinnedScreen else { return }
        let existingID = Self.displayID(of: existing)
        let resolved: NSScreen?
        if let existingID,
           let stillConnected = NSScreen.screens.first(where: { Self.displayID(of: $0) == existingID })
        {
            resolved = stillConnected
        } else {
            resolved = Self.resolveScreen(displayID: nil)?.0
        }
        pinnedScreen = resolved
        guard panel.isVisible, !isDragging, let resolved, let slot = currentSlot else { return }
        setFrame(for: currentWidth, on: resolved, position: slot, animated: false)
    }

    private static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    /// Show (or re-pin) for a session. Same session → resize in place.
    /// The slot comes from the setting per poll, so flipping it in
    /// Settings moves the live pill (Phase 8).
    func show(
        sessionID: UUID?,
        displayID: CGDirectDisplayID?,
        width: CGFloat,
        height: CGFloat = VisualizerMath.pillHeight,
        position: FlowBarPosition
    ) {
        let sameActiveSession: Bool
        if let sessionID {
            sameActiveSession = (sessionID == pinnedSessionID && pinnedScreen != nil)
        } else if pinnedSessionID == nil, let existing = pinnedScreen, panel.isVisible {
            let existingID = Self.displayID(of: existing)
            let resolvedID = displayID ?? Self.resolveScreen(displayID: nil).flatMap { Self.displayID(of: $0.0) }
            sameActiveSession = (existingID != nil && existingID == resolvedID)
        } else {
            sameActiveSession = false
        }
        if sameActiveSession {
            if position != currentSlot {
                moveToSlot(position)
            }
            resize(to: width, height: height, position: position)
            return
        }
        guard let (screen, step) = Self.resolveScreen(displayID: displayID) else { return }
        pinnedSessionID = sessionID
        pinnedScreen = screen
        lastStep = step
        content.anchorPosition = position
        setFrame(for: width, on: screen, position: position, animated: false)
        currentWidth = width
        currentHeight = height
        content.layout(width: width, height: height, animated: false)
        // orderFront, never makeKeyAndOrderFront: showing must not
        // activate Oto or steal the target's focus.
        panel.orderFront(nil)
    }

    /// Animated width/height change inside the fixed transparent panel canvas
    /// (no OS window resize, so Liquid Glass never stutters or re-samples mid-morph).
    func resize(
        to width: CGFloat,
        height: CGFloat = VisualizerMath.pillHeight,
        position: FlowBarPosition
    ) {
        if !isDragging {
            content.anchorPosition = position
        }
        guard width != currentWidth || height != currentHeight else { return }
        currentWidth = width
        currentHeight = height
        content.layout(width: width, height: height, animated: !isDragging)
    }

    /// Re-slot a live pill (setting flip while visible). Compensates panel
    /// origin for the canvas anchor flip (`canvasHeight - currentHeight`) so
    /// switching Top↔Bottom glides continuously with zero 69.6 pt teleport.
    func moveToSlot(
        _ position: FlowBarPosition,
        animated: Bool = true,
        reduceMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    ) {
        guard !isDragging, let screen = pinnedScreen else { return }
        let shouldAnimate = animated && !reduceMotion
        if shouldAnimate {
            compensateAnchorFlip(to: position)
        } else {
            content.anchorPosition = position
            content.layout(width: currentWidth, height: currentHeight, animated: false)
        }
        setFrame(for: currentWidth, on: screen, position: position, animated: shouldAnimate, reduceMotion: reduceMotion)
    }

    /// Keeps the capsule at the exact same screen Y when `anchorPosition` flips
    /// between `.top` (`y = canvasHeight - h`) and `.bottom` (`y = 0`),
    /// eliminating the `canvasHeight - pillHeight` (69.6 pt) jump.
    private func compensateAnchorFlip(to target: FlowBarPosition) {
        guard content.anchorPosition != target else {
            content.layout(width: currentWidth, height: currentHeight, animated: false)
            return
        }
        let startPillScreenY = panel.frame.origin.y + content.glassFrameInView.origin.y
        let capsuleH = content.glassFrameInView.height > 0 ? content.glassFrameInView.height : currentHeight
        let targetLocalY: CGFloat
        if abs(Self.canvasHeight - capsuleH) < 0.5 {
            targetLocalY = 0
        } else {
            targetLocalY = target == .top ? Self.canvasHeight - capsuleH : 0
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        content.anchorPosition = target
        content.layout(width: currentWidth, height: currentHeight, animated: false)
        let compensatedOrigin = NSPoint(x: panel.frame.origin.x, y: startPillScreenY - targetLocalY)
        panel.setFrameOrigin(compensatedOrigin)
        CATransaction.commit()
    }

    /// Push one poll snapshot into the layers: group switch (faded on the
    /// render server) → in-panel width/height morph → value sets with implicit
    /// actions disabled.
    func render(
        visual: PillVisual, level: Float, time: Double,
        text: String?, centerText: Bool, reduceMotion: Bool, animated: Bool,
        liveValues: Bool = false
    ) {
        content.show(visual: visual, animated: animated)
        content.layout(width: currentWidth, height: currentHeight, animated: animated)
        content.update(
            level: level, time: time, text: text, centerText: centerText,
            reduceMotion: reduceMotion, liveValues: liveValues
        )
    }

    /// Push a real-time streaming caption snapshot into the expanded Liquid Glass
    /// pill (sharp committed words + Gaussian-blurred volatile words + ring).
    func renderStreaming(
        committed: String,
        volatile: String,
        didTruncateTop: Bool,
        reduceMotion: Bool,
        animated: Bool
    ) {
        content.show(visual: .streaming, animated: animated)
        content.layout(
            width: currentWidth,
            height: currentHeight,
            animated: animated,
            deferCaptionPaint: true
        )
        content.updateStreaming(
            committed: committed,
            volatile: volatile,
            didTruncateTop: didTruncateTop,
            reduceMotion: reduceMotion
        )
    }

    // MARK: - Vsync values loop (fluid waves)

    /// While a source is set, a display-vsync link pushes one smoothed
    /// loudness level + ripple phase to the bars every frame with implicit
    /// actions disabled — 1:1 motion at the display rate. The 150 ms
    /// controller poll keeps group switching + geometry and passes
    /// liveValues:true to render while the link owns transforms, so the two
    /// clocks never fight. Nil source stops the link. Link: `NSView.displayLink`
    /// (macOS spelling — `+displayLinkWithTarget:selector:` is iOS-only).
    func setLiveValues(_ source: FlowBarModel?, box: LevelFeedBox? = nil) {
        guard source != nil else {
            valuesLink?.invalidate()
            valuesLink = nil
            liveSource = nil
            levelBox = nil
            return
        }
        liveSource = source
        levelBox = box
        guard valuesLink == nil else { return }
        let target = WeakDisplayLinkTarget(owner: self)
        let link = content.displayLink(target: target, selector: #selector(WeakDisplayLinkTarget.tick(_:)))
        link.add(to: .main, forMode: .common)
        valuesLink = link
    }

    fileprivate func pushLiveValues(_ link: CADisplayLink) {
        guard let source = liveSource else { return }
        // Pull the latest RMS directly on the display-link clock instead of
        // running a separate 16 ms analyzer timer. Consume-once: stale values
        // are dropped by definition.
        if let box = levelBox, let rms = box.takeLatest() {
            liveTick &+= 1
            source.ingestLevel(VisualizerMath.level(rms: rms), tick: liveTick)
        }
        // Frame clock: the model smooths toward the analyzer's target with
        // this timestamp's delta, then the bars draw the smoothed level with
        // the same timestamp's ripple phase (60 and 120 Hz both 1:1).
        let time = link.timestamp
        let level = source.advance(to: time)
        content.setLiveLevels(level: level, time: time)
    }

    /// Render-server fade of the whole content (v5 liquid-quick vanish:
    /// 0.12s easeIn). Completion runs after the fade; the caller owns
    /// orderOut + generation guards.
    func fadeContentOut(duration: TimeInterval = 0.12) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            content.animator().alphaValue = 0
        }
    }

    /// Instant content restore (a new state preempts a mid-fade hide).
    /// Cancels any in-flight `fadeContentOut` animator transaction so the
    /// pending fade never completes and leaves a live pill at alpha == 0.
    func restoreContentAlpha() {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            content.animator().alphaValue = 1
        }
        content.alphaValue = 1
    }

    /// Tears down any in-progress drag and orders out drop-slot ghosts so
    /// hiding mid-drag never leaks ghost panels or strands `isDragging`.
    func cancelDragIfNeeded() {
        guard isDragging || topGhost?.isVisible == true || bottomGhost?.isVisible == true else { return }
        isDragging = false
        ghostGeneration += 1
        topGhost?.orderOut(nil)
        bottomGhost?.orderOut(nil)
        lastTickedSlot = nil
        dragTargetScreen = nil
    }

    /// Order out + leave the content visible for next show. Pins are
    /// forgotten: the next show takes the full orderFront path (a
    /// resize-only re-show of a hidden panel would never repaint —
    /// the repeat-transform invisibility class).
    func hideNow() {
        cancelSnapFeedback()
        cancelDragIfNeeded()
        setLiveValues(nil)
        content.suspendAnimations()
        panel.orderOut(nil)
        restoreContentAlpha()
        pinnedSessionID = nil
        pinnedScreen = nil
        currentSlot = nil
    }

    func hide() {
        // Cancel-before-orderOut invariant (09 §2.2 class): tasks die in
        // the controller before this runs; orderOut is the last step.
        cancelSnapFeedback()
        cancelDragIfNeeded()
        setLiveValues(nil)
        content.suspendAnimations()
        panel.orderOut(nil)
        restoreContentAlpha()
        pinnedSessionID = nil
        pinnedScreen = nil
        currentSlot = nil
    }

    var isVisible: Bool { panel.isVisible }

    /// Test hook: content opacity (a lingering window with faded content
    /// reads as missing pixels — visibility alone can't catch that).
    var contentAlpha: CGFloat { content.alphaValue }

    /// Current pill capsule frame for the catcher morph (v4): nil unless the
    /// pill is visibly up. Derived from the centered glass rect inside the
    /// fixed-width transparent panel so the morph starts from the visible capsule.
    var frameForMorph: NSRect? {
        guard panel.isVisible else { return nil }
        let local = content.glassFrameInView
        return NSRect(
            x: panel.frame.origin.x + local.origin.x,
            y: panel.frame.origin.y + local.origin.y,
            width: local.width,
            height: local.height
        )
    }

    private func setFrame(
        for width: CGFloat,
        on screen: NSScreen,
        position: FlowBarPosition,
        animated: Bool,
        reduceMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    ) {
        let windowWidth = Self.canvasWidth
        let windowHeight = Self.canvasHeight
        let safeTop = FlowBarPosition.additionalSafeTopInset(for: screen)
        let frame = FlowBarPosition.frame(
            width: windowWidth,
            height: windowHeight,
            on: screen.visibleFrame,
            position: position,
            safeTopInset: safeTop
        )
        currentSlot = position
        if animated && !reduceMotion {
            NSAnimationContext.runAnimationGroup { context in
                // Liquid-quick (v6, v8b): easeOut over snapDuration — the
                // window lands fast with a soft settle, matched by the
                // bg-path morph in PillContentView.layout AND the land tick
                // below. One constant drives both, by design.
                // (Was 0.28, then 0.20: floaty.)
                context.duration = FlowBarPosition.snapDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(frame, display: true)
            }
        } else {
            panel.setFrame(frame, display: true)
        }
    }

    // MARK: - Drag and snap (Phase 8)

    /// Current visible pill capsule frame, screen space. Used to seed the snap highlight.
    private var pillFrame: NSRect {
        let local = content.glassFrameInView
        return NSRect(
            x: panel.frame.origin.x + local.origin.x,
            y: panel.frame.origin.y + local.origin.y,
            width: local.width,
            height: local.height
        )
    }

    private func dragScreen(forCenter point: NSPoint) -> NSScreen? {
        NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? pinnedScreen
    }

    private func ghostPanels() -> [(NSPanel, SnapIndicatorView, FlowBarPosition)] {
        if topGhost == nil {
            let view = SnapIndicatorView(frame: NSRect(
                x: 0, y: 0, width: currentWidth, height: currentHeight
            ))
            let ghost = Self.makePanel(
                contentView: view,
                size: NSSize(width: currentWidth, height: currentHeight),
                shadow: false
            )
            ghost.ignoresMouseEvents = true
            topGhost = ghost
            topGhostView = view
        }
        if bottomGhost == nil {
            let view = SnapIndicatorView(frame: NSRect(
                x: 0, y: 0, width: currentWidth, height: currentHeight
            ))
            let ghost = Self.makePanel(
                contentView: view,
                size: NSSize(width: currentWidth, height: currentHeight),
                shadow: false
            )
            ghost.ignoresMouseEvents = true
            bottomGhost = ghost
            bottomGhostView = view
        }
        guard let topGhost, let topGhostView, let bottomGhost, let bottomGhostView else {
            return []
        }
        return [(topGhost, topGhostView, .top), (bottomGhost, bottomGhostView, .bottom)]
    }

    private func positionGhosts(on screen: NSScreen) {
        let safeTop = FlowBarPosition.additionalSafeTopInset(for: screen)
        let capsuleH = currentHeight
        for (ghost, view, position) in ghostPanels() {
            let frame = FlowBarPosition.frame(
                width: currentWidth,
                height: capsuleH,
                on: screen.visibleFrame,
                position: position,
                safeTopInset: safeTop
            )
            ghost.setFrame(frame, display: true)
            view.frame = NSRect(origin: .zero, size: frame.size)
            view.needsDisplay = true
        }
    }

    @discardableResult
    private func highlightGhosts(centerY: CGFloat, on screen: NSScreen) -> FlowBarPosition {
        let nearest = FlowBarPosition.nearest(
            dropCenterY: centerY, on: screen.visibleFrame
        )
        topGhostView?.highlighted = nearest == .top
        bottomGhostView?.highlighted = nearest == .bottom
        return nearest
    }

    /// Tick when the drag ENTERS a new slot (v8b F2): the detent thunk,
    /// synced to the same frame the ghost highlight swaps. Suppressed
    /// inside the refractory window — wiggle can't machine-gun.
    private func tickOnSlotEntry(_ nearest: FlowBarPosition) {
        guard nearest != lastTickedSlot else { return }
        lastTickedSlot = nearest
        guard SnapTickGate.shouldTick(&tickGate, now: ContinuousClock().now, slotChanged: true) else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(
            .levelChange, performanceTime: .default
        )
    }

    /// A new grab supersedes any pending land tick (v8b).
    func cancelSnapFeedback() {
        landTask?.cancel()
        landTask = nil
    }
}

extension FlowBarPanel: PillDragDelegate {
    func pillDragBegan() {
        guard !isDragging, let screen = pinnedScreen else { return }
        isDragging = true
        dragTargetScreen = screen
        ghostGeneration += 1
        dragStartSlot = FlowBarPosition.current()
        cancelSnapFeedback()
        SnapTickGate.reset(&tickGate)
        lastTickedSlot = dragStartSlot
        // Ghosts at both slots, sized like the live pill; the slot under
        // the grab glows first — the user sees the choice immediately.
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        positionGhosts(on: screen)
        for (ghost, _, _) in ghostPanels() {
            if reduceMotion {
                ghost.alphaValue = 1
                ghost.orderFront(nil)
            } else {
                ghost.alphaValue = 0
                ghost.orderFront(nil)
                ghost.animator().alphaValue = 1
            }
        }
        highlightGhosts(centerY: pillFrame.midY, on: screen)
        // Stay above the ghosts for the whole drag.
        panel.orderFront(nil)
    }

    func pillDragMoved(toOrigin screenOrigin: NSPoint) {
        guard isDragging else { return }
        panel.setFrame(
            NSRect(origin: screenOrigin, size: panel.frame.size),
            display: true
        )
        let local = content.glassFrameInView
        let center = NSPoint(
            x: screenOrigin.x + local.midX,
            y: screenOrigin.y + local.midY
        )
        guard let screen = dragScreen(forCenter: center) else { return }
        if dragTargetScreen !== screen {
            dragTargetScreen = screen
            positionGhosts(on: screen)
            panel.orderFront(nil)
        }
        let nearest = highlightGhosts(centerY: center.y, on: screen)
        tickOnSlotEntry(nearest)
    }

    func pillDragEnded(moved: Bool) {
        guard isDragging else { return }
        isDragging = false
        dragTargetScreen = nil
        // Generation-guarded fade: a grab-drop-grab inside 0.12s must not
        // let the stale completion orderOut a live new drag (audit).
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let generation = ghostGeneration
        for (ghost, _, _) in ghostPanels() {
            if reduceMotion {
                ghost.orderOut(nil)
            } else {
                NSAnimationContext.runAnimationGroup({ context in
                    context.duration = 0.12
                    ghost.animator().alphaValue = 0
                }, completionHandler: { [weak self, weak ghost] in
                    MainActor.assumeIsolated {
                        guard self?.ghostGeneration == generation else { return }
                        ghost?.orderOut(nil)
                    }
                })
            }
        }
        defer { onDragEnded?() }
        guard moved,
              let screen = dragScreen(forCenter: NSPoint(x: pillFrame.midX, y: pillFrame.midY))
        else { return }
        pinnedScreen = screen
        let target = FlowBarPosition.nearest(
            dropCenterY: pillFrame.midY, on: screen.visibleFrame
        )
        if reduceMotion {
            content.anchorPosition = target
            content.layout(width: currentWidth, height: currentHeight, animated: false)
        } else {
            compensateAnchorFlip(to: target)
        }
        setFrame(for: currentWidth, on: screen, position: target, animated: true, reduceMotion: reduceMotion)
        // Land tick on ARRIVAL (v8b F1): the glide above runs snapDuration,
        // so this fires exactly as the pill settles — never at finger lift.
        // Same-slot drops still tick: the placement registered, felt.
        landTask?.cancel()
        landTask = Task { [weak self] in
            try? await Task.sleep(
                nanoseconds: UInt64(FlowBarPosition.snapDuration * 1_000_000_000)
            )
            guard !Task.isCancelled, self != nil else { return }
            NSHapticFeedbackManager.defaultPerformer.perform(
                .alignment, performanceTime: .now
            )
        }
        if target != dragStartSlot {
            FlowBarPosition.save(target)
        }
    }
}

/// Drop-slot ghost: pill-sized rounded fill that says "release here".
/// Stroke + fill, no text — the shape IS the affordance. Adaptive semantic
/// colors keep the ghost legible over both light and dark surfaces.
final class SnapIndicatorView: NSView {
    var highlighted = false {
        didSet {
            guard highlighted != oldValue else { return }
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 1.5, dy: 1.5)
        let radius = VisualizerMath.pillCornerRadius(forHeight: rect.height)
        let path = NSBezierPath(
            roundedRect: rect, xRadius: radius, yRadius: radius
        )
        (highlighted
            ? NSColor.labelColor.withAlphaComponent(0.24)
            : NSColor.labelColor.withAlphaComponent(0.08)).setFill()
        path.fill()
        (highlighted
            ? NSColor.labelColor.withAlphaComponent(0.65)
            : NSColor.labelColor.withAlphaComponent(0.28)).setStroke()
        path.lineWidth = highlighted ? 2 : 1
        path.stroke()
    }
}
