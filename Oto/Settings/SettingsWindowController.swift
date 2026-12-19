import AppKit
import Observation
import SwiftUI

extension Notification.Name {
    static let otoSelectSettingsPane = Notification.Name("app.Oto.selectSettingsPane")
    /// Posted right before the Settings window hides (`orderOut`) or closes so
    /// panes can flush debounced edits and disarm transient monitors even when
    /// SwiftUI's `onDisappear` never runs.
    static let otoSettingsWindowWillHide = Notification.Name("app.Oto.settingsWindowWillHide")
}

/// Shared selection bridge between `OtoSettingsWindowController` and
/// `SettingsRoot`. Fixes the cold-open `show(pane:)` drop where posting
/// `.otoSelectSettingsPane` synchronously fires before SwiftUI mounts
/// `.onReceive`.
@Observable @MainActor
final class SettingsPaneBridge {
    var requestedPane: SettingsPane?
    var isMounted = false

    func request(_ pane: SettingsPane) {
        self.requestedPane = pane
    }

    func consumeRequestedPane() -> SettingsPane? {
        let pane = self.requestedPane
        self.requestedPane = nil
        return pane
    }
}

private struct SettingsPaneBridgeKey: EnvironmentKey {
    static let defaultValue: SettingsPaneBridge? = nil
}

extension EnvironmentValues {
    var settingsPaneBridge: SettingsPaneBridge? {
        get { self[SettingsPaneBridgeKey.self] }
        set { self[SettingsPaneBridgeKey.self] = newValue }
    }
}

/// Owns the single Settings window. The full-size content style is present
/// before the root view is attached, so the sidebar material runs behind the
/// traffic lights just as it does in Firstlight.
@MainActor
final class OtoSettingsWindowController: NSObject, NSWindowDelegate {
    private static let frameAutosaveName = NSWindow.FrameAutosaveName("OtoSettingsWindow")

    private let rootView: SettingsRoot
    private(set) var window: NSWindow?
    let paneBridge = SettingsPaneBridge()
    private var lastFrame: NSRect?

    init(rootView: SettingsRoot) {
        self.rootView = rootView
    }

    func show(pane: SettingsPane? = nil) {
        if let pane {
            paneBridge.request(pane)
        }
        if window == nil { makeWindow() }
        guard let window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        if let pane, paneBridge.isMounted {
            NotificationCenter.default.post(name: .otoSelectSettingsPane, object: pane.rawValue)
        }
    }

    func close() {
        if let window {
            NotificationCenter.default.post(name: .otoSettingsWindowWillHide, object: window)
            lastFrame = window.frame
            window.saveFrame(usingName: Self.frameAutosaveName)
        }
        paneBridge.isMounted = false
        window?.close()
        window = nil
    }

    private func makeWindow() {
        let contentSize = NSSize(width: SettingsRoot.width, height: SettingsRoot.height)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: contentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        // Full-window translucent vibrancy owned by AppKit (Radian-style):
        // hosting NSVisualEffectView as the window's contentView and placing
        // NSHostingView inside it with `safeAreaRegions = []` + autoresizing
        // eliminates NSHostingView's `invalidateSafeAreaInsets()` constraint
        // feedback loop when switching Settings panes.
        let visualEffect = NSVisualEffectView(frame: NSRect(origin: .zero, size: contentSize))
        visualEffect.material = .hudWindow
        visualEffect.blendingMode = .behindWindow
        visualEffect.state = .active
        visualEffect.isEmphasized = false
        visualEffect.autoresizingMask = [.width, .height]

        let hostedRoot = rootView.environment(\.settingsPaneBridge, paneBridge)
        let hostView = NSHostingView(rootView: hostedRoot)
        hostView.sizingOptions = []
        hostView.safeAreaRegions = []
        hostView.frame = visualEffect.bounds
        hostView.autoresizingMask = [.width, .height]
        visualEffect.addSubview(hostView)

        window.contentView = visualEffect
        window.title = SettingsWindowLocator.windowTitle
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isMovableByWindowBackground = true
        // Settings is a fixed-shape utility window: full screen would stretch
        // a two-column form across the display, and the green button would
        // promise a mode this window can't honour. Refuse the capability and
        // grey the button — ⌃⌘F and the View menu follow the same flag.
        window.collectionBehavior.remove(.fullScreenPrimary)
        window.collectionBehavior.insert(.fullScreenNone)
        window.standardWindowButton(.zoomButton)?.isEnabled = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.contentMinSize = NSSize(width: SettingsRoot.minimumWidth, height: SettingsRoot.minimumHeight)
        window.contentMaxSize = NSSize(width: SettingsRoot.maximumWidth, height: .greatestFiniteMagnitude)
        window.maxSize = NSSize(width: SettingsRoot.maximumWidth, height: .greatestFiniteMagnitude)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.setContentSize(contentSize)
        window.setFrameAutosaveName(Self.frameAutosaveName)
        if let lastFrame {
            window.setFrame(lastFrame, display: false)
        } else if !window.setFrameUsingName(Self.frameAutosaveName) {
            window.center()
        }
        self.window = window
    }

    func windowDidBecomeKey(_ notification: Notification) {
        // AppKit revalidates the titlebar buttons on focus changes; the zoom
        // button must stay refused for the window's whole life.
        window?.standardWindowButton(.zoomButton)?.isEnabled = false
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === window else { return true }
        NotificationCenter.default.post(name: .otoSettingsWindowWillHide, object: sender)
        lastFrame = sender.frame
        sender.saveFrame(usingName: Self.frameAutosaveName)
        // Hide instead of tearing down NSHostingView + NSVisualEffectView so
        // reopening Settings is instantaneous with zero reload flicker.
        sender.orderOut(nil)
        return false
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, closing === window else { return }
        lastFrame = closing.frame
        closing.saveFrame(usingName: Self.frameAutosaveName)
        paneBridge.isMounted = false
        window = nil
    }
}
