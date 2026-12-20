//
//  SettingsRoot.swift
//  Oto
//
//  Native macOS settings shell: system sidebar, sidebar search, toolbar
//  navigation history, and feature panes backed by the existing stores.
//

import SwiftUI
import AppKit

/// The sidebar's order is deliberate: most-used first, the personal library
/// in the middle, the rarely-visited tail last. `allCases` is declaration
/// order, so the rail, search results and the probe walk all follow it.
enum SettingsPane: String, Hashable, CaseIterable, Identifiable {
    case general
    case dictation
    case intelligence
    case dictionary
    case snippets
    case history
    case privacy
    case about

    var id: Self { self }

    var title: String {
        switch self {
        case .general: "General"
        case .dictation: "Dictation"
        case .dictionary: "Dictionary"
        case .snippets: "Snippets"
        case .history: "History"
        case .privacy: "Privacy"
        case .intelligence: "Intelligence"
        case .about: "About"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .dictation: "mic.fill"
        case .dictionary: "text.book.closed.fill"
        case .snippets: "text.quote"
        case .history: "clock"
        case .privacy: "hand.raised.fill"
        case .intelligence: "sparkles"
        case .about: "info.circle"
        }
    }

    /// Balanced, clean macOS-style squircle badge tints (rich without neon,
    /// zero purple).
    var badgeColor: Color {
        switch self {
        case .general: Color(red: 0.14, green: 0.49, blue: 0.92)      // Crisp Blue
        case .dictation: Color(red: 0.90, green: 0.30, blue: 0.28)    // Warm Coral
        case .intelligence: Color(red: 0.88, green: 0.25, blue: 0.46) // Rich Rose
        case .dictionary: Color(red: 0.93, green: 0.55, blue: 0.12)   // Rich Amber
        case .snippets: Color(red: 0.18, green: 0.74, blue: 0.36)     // Rich Emerald
        case .history: Color(red: 0.15, green: 0.64, blue: 0.82)      // Ocean Teal
        case .privacy: Color(red: 0.14, green: 0.49, blue: 0.92)      // Crisp Blue
        case .about: Color(red: 0.50, green: 0.51, blue: 0.54)        // Graphite Grey
        }
    }

    struct SidebarSection: Identifiable {
        let id: String
        let title: String?
        let panes: [SettingsPane]
    }

    static let sidebarSections: [SidebarSection] = [
        SidebarSection(id: "core", title: nil, panes: [.general, .dictation, .intelligence]),
        SidebarSection(id: "library", title: "Library", panes: [.dictionary, .snippets, .history]),
        SidebarSection(id: "app", title: "Oto", panes: [.privacy, .about]),
    ]

    /// Search covers the visible destination name plus the settings people
    /// are likely to look for in that destination.
    var searchTerms: String {
        let terms: String
        switch self {
        case .general:
            terms = "launch login dock flow bar position colour live preview captions streaming catcher media mute sounds"
        case .dictation:
            terms = "speech engine cohere model download shortcut microphone airpods stereo permissions offline speech cleanup filler punctuation reversals self-corrections formatting smart spacing spoken line breaks"
        case .dictionary:
            terms = "spoken words replacements rules apps learn corrections sound-alike"
        case .snippets:
            terms = "saved text expansion clipboard apps"
        case .history:
            terms = "transcripts retention remember delete"
        case .privacy:
            terms = "microphone accessibility speech local data"
        case .intelligence:
            terms = "apple intelligence writing polish rewrite cleanup transforms per-app"
        case .about:
            terms = "about version build bundle identifier copyright"
        }
        return "\(title) \(terms)"
    }

    func matches(search query: String) -> Bool {
        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedQuery.isEmpty else { return true }
        let words = normalizedQuery
            .localizedLowercase
            .split(whereSeparator: \.isWhitespace)
        let searchable = searchTerms.localizedLowercase
        return words.allSatisfy { searchable.contains($0) }
    }
}

/// Radian / macOS-native 22×22 rounded-square icon badge: crisp `.medium`
/// SF Symbol (no heavy shadow or cramped `.semibold` fill blobs) over a
/// clean vertical tint sheen with a 0.5pt top highlight rim.
private struct SettingsPaneIconBadge: View {
    let pane: SettingsPane
    var size: CGFloat = 22

    var body: some View {
        let radius = size * (6.0 / 22.0)
        ZStack {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            pane.badgeColor.opacity(0.90),
                            pane.badgeColor,
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [Color.white.opacity(0.24), Color.white.opacity(0.04)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.5
                        )
                )
            Image(systemName: pane.symbol)
                .font(.system(size: size * (13.0 / 22.0), weight: .medium))
                .symbolRenderingMode(.monochrome)
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

private struct SidebarRowFramesKey: PreferenceKey {
    static let defaultValue: [SettingsPane: CGRect] = [:]
    static func reduce(value: inout [SettingsPane: CGRect], nextValue: () -> [SettingsPane: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

/// Reference box decoupling `RadianSettingsSidebarList`'s local arrow-key
/// monitor from stale SwiftUI struct snapshots while keeping closure lifetimes
/// broken on teardown.
@MainActor
private final class SidebarArrowMonitorBox {
    var token: Any?
    var onMove: ((Int) -> Void)?

    isolated deinit {
        remove()
    }

    func remove() {
        onMove = nil
        if let token {
            NSEvent.removeMonitor(token)
            self.token = nil
        }
    }
}

/// Radian-exact animated Settings sidebar:
/// - Exact binary-measured metrics: 38pt row height, 12pt horizontal inset,
///   20pt section top spacing, 6pt header bottom spacing, 22×22 icon badges,
///   12pt continuous selector pill radius, 0.07 hover fill.
/// - Single always-mounted floating selector pill positioned from measured row
///   frames so it glides & bends mid-flight across rows and section headers on
///   an interruptible velocity-preserving spring (no view destroy/recreate).
private struct RadianSettingsSidebarList: View {
    let items: [SettingsPane]
    let isSearching: Bool
    @Binding var selection: SettingsPane

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var highlightedPane: SettingsPane?
    @State private var rowFrames: [SettingsPane: CGRect] = [:]
    @State private var hasPlacedSelector = false
    @State private var arrowMonitorBox = SidebarArrowMonitorBox()

    private var activeSelection: SettingsPane {
        highlightedPane ?? selection
    }

    private var selectorSpring: Animation? {
        reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.82, blendDuration: 0.10)
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 2) {
                if isSearching {
                    ForEach(items) { pane in
                        row(for: pane)
                    }
                } else {
                    ForEach(SettingsPane.sidebarSections) { section in
                        if let title = section.title {
                            Text(title)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 10)
                                .padding(.top, 20)
                                .padding(.bottom, 6)
                        }
                        ForEach(section.panes) { pane in
                            row(for: pane)
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 14)
            .coordinateSpace(name: "settingsSidebarSpace")
            .onPreferenceChange(SidebarRowFramesKey.self) { frames in
                if rowFrames != frames {
                    rowFrames = frames
                }
                if !hasPlacedSelector, frames[activeSelection] != nil {
                    var snap = Transaction()
                    snap.disablesAnimations = true
                    withTransaction(snap) {
                        hasPlacedSelector = true
                    }
                }
            }
            .background(alignment: .topLeading) {
                if let rect = rowFrames[activeSelection] {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(
                            colorScheme == .dark
                                ? Color.white.opacity(0.13)
                                : Color.black.opacity(0.085)
                        )
                        .frame(width: rect.width, height: rect.height)
                        .offset(x: rect.minX, y: rect.minY)
                        .animation(hasPlacedSelector ? selectorSpring : nil, value: activeSelection)
                        .allowsHitTesting(false)
                }
            }
        }
        .focusable(false)
        .onKeyPress(.upArrow) {
            moveSelection(by: -1)
            return .handled
        }
        .onKeyPress(.downArrow) {
            moveSelection(by: 1)
            return .handled
        }
        .onAppear {
            highlightedPane = selection
            syncArrowMonitorHandler()
            installArrowKeyMonitor()
        }
        .onDisappear {
            removeArrowKeyMonitor()
        }
        .onReceive(NotificationCenter.default.publisher(for: .otoSettingsWindowWillHide)) { _ in
            removeArrowKeyMonitor()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            if (note.object as? NSWindow)?.title == SettingsWindowLocator.windowTitle {
                syncArrowMonitorHandler()
                installArrowKeyMonitor()
            }
        }
        .onChange(of: selection) { _, newValue in
            highlightedPane = newValue
            syncArrowMonitorHandler()
        }
        .onChange(of: items) { _, _ in
            syncArrowMonitorHandler()
        }
        .onChange(of: isSearching) { _, _ in
            syncArrowMonitorHandler()
        }
        .accessibilityLabel("Settings sections")
    }

    private func row(for pane: SettingsPane) -> some View {
        let isSelected = activeSelection == pane

        return Button {
            highlightedPane = pane
            var plain = Transaction()
            plain.disablesAnimations = true
            withTransaction(plain) {
                selection = pane
            }
        } label: {
            HStack(spacing: 9) {
                SettingsPaneIconBadge(pane: pane, size: 22)
                Text(pane.title)
                    .font(.system(size: 13.5, weight: .regular))
                    .foregroundStyle(isSelected ? Color.primary : Color.primary.opacity(0.78))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(height: 38)
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: SidebarRowFramesKey.self,
                        value: [pane: proxy.frame(in: .named("settingsSidebarSpace"))]
                    )
                }
            }
        }
        .buttonStyle(SidebarRowPressStyle(reduceMotion: reduceMotion))
        .accessibilityLabel(pane.title)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    private func moveSelection(by delta: Int) {
        let ordered = isSearching ? items : SettingsPane.sidebarSections.flatMap(\.panes)
        guard let idx = ordered.firstIndex(of: selection) else { return }
        let next = min(max(idx + delta, 0), ordered.count - 1)
        guard next != idx else { return }
        let target = ordered[next]
        highlightedPane = target
        var plain = Transaction()
        plain.disablesAnimations = true
        withTransaction(plain) {
            selection = target
        }
    }

    /// Handles Up/Down arrows for the Settings sidebar without hijacking text
    /// inputs, popups, sliders, or sheets. Because the sidebar list keeps
    /// `.focusable(false)`, SwiftUI's `.onKeyPress` alone never fires unless a
    /// row already owns focus.
    private func syncArrowMonitorHandler() {
        arrowMonitorBox.onMove = { delta in
            moveSelection(by: delta)
        }
    }

    private func installArrowKeyMonitor() {
        guard arrowMonitorBox.token == nil else { return }
        let box = arrowMonitorBox
        box.token = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak box] event in
            guard event.keyCode == 125 || event.keyCode == 126 else { return event }
            let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
            guard mods.isEmpty else { return event }
            guard let window = event.window,
                  window.title == SettingsWindowLocator.windowTitle,
                  window.isKeyWindow,
                  window.attachedSheet == nil
            else { return event }
            if let responder = window.firstResponder,
               responder is NSText || responder is NSTextField || responder is NSPopUpButton || responder is NSSlider
            {
                return event
            }
            box?.onMove?(event.keyCode == 126 ? -1 : 1)
            return nil
        }
    }

    private func removeArrowKeyMonitor() {
        arrowMonitorBox.remove()
    }
}

private struct SidebarRowPressStyle: ButtonStyle {
    let reduceMotion: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.985 : 1.0)
            .animation(reduceMotion ? nil : .spring(duration: 0.16, bounce: 0), value: configuration.isPressed)
    }
}

struct SettingsRoot: View {
    let dispatch: ShortcutDispatch
    @Bindable var uiState: SettingsUIState
    let login: any LoginItemManaging
    let coordinator: DictationCoordinator
    let dictionary: DictionaryStore
    let snippets: SnippetStore
    let history: HistoryStore
    let polish: any PolishServing
    let transforms: TransformDispatch
    let updater: AppUpdater

    nonisolated static let width: CGFloat = 720
    nonisolated static let height: CGFloat = 600
    nonisolated static let minimumWidth: CGFloat = 660
    nonisolated static let minimumHeight: CGFloat = 480
    nonisolated static let maximumWidth: CGFloat = 860
    nonisolated static let minimumSidebarWidth: CGFloat = 170
    nonisolated static let sidebarWidth: CGFloat = 180

    @State private var selection: SettingsPane = SettingsRoot.initialPane
    @State private var searchText = ""
    /// The visible pane's master control (switch or add button), rendered in
    /// the detail column's top-right corner. Panes publish; the root renders.
    @State private var chrome = SettingsChrome()
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.settingsPaneBridge) private var paneBridge

    /// Probe-only entry point: `OTO_SETTINGS_PANE=intelligence` opens that
    /// pane so the screenshot probe can capture it. Absent in normal use.
    private static var initialPane: SettingsPane {
#if DEBUG
        if let raw = ProcessInfo.processInfo.environment["OTO_SETTINGS_PANE"],
           let pane = SettingsPane(rawValue: raw)
        {
            return pane
        }
#endif
        return .dictation
    }

    /// One selection path for every entry point (sidebar, search, history):
    /// the old pane's accessory is cleared before the new pane appears, so a
    /// `+` can never leak into a pane that has none.
    private var sidebarSelection: Binding<SettingsPane> {
        Binding(
            get: { self.selection },
            set: { self.select($0) }
        )
    }

    private var filteredPanes: [SettingsPane] {
        SettingsPane.allCases.filter { $0.matches(search: searchText) }
    }

    var body: some View {
        let accessory = self.chrome.accessory
        return HStack(spacing: 0) {
            sidebarContent
                .frame(width: 204)
                .background {
                    colorScheme == .dark
                        ? Color.white.opacity(0.03)
                        : Color.white.opacity(0.14)
                }

            // Crisp 1pt full-height vertical hairline divider (Radian-style).
            Rectangle()
                .fill(colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.08))
                .frame(width: 1)

            VStack(spacing: 0) {
                // Radian-style frameless pane header aligned on the exact same
                // vertical centerline as the window's traffic lights.
                HStack(spacing: 9) {
                    SettingsPaneIconBadge(pane: selection, size: 22)
                    Text(selection.title)
                        .font(.system(size: 16, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary)
                    Spacer(minLength: 0)
                    if let accessory {
                        self.accessoryView(accessory)
                    }
                }
                .padding(.horizontal, 26)
                .frame(height: 52)

                detailContent
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            // Subtle frosted veil over AppKit's `.hudWindow` NSVisualEffectView
            // so the behind-window blur stays richly frosted and legible.
            colorScheme == .dark
                ? Color(white: 0.14).opacity(0.24)
                : Color(white: 0.98).opacity(0.32)
        }
        .task {
            uiState.ensureLoaded()
        }
        .onAppear {
            paneBridge?.isMounted = true
            if let pending = paneBridge?.consumeRequestedPane() {
                var plain = Transaction()
                plain.disablesAnimations = true
                withTransaction(plain) {
                    self.select(pending)
                }
            }
        }
        .onChange(of: paneBridge?.requestedPane) { _, requested in
            guard requested != nil, let pane = paneBridge?.consumeRequestedPane() else { return }
            self.select(pane)
        }
#if DEBUG
        // Probe-only: lets the screenshot walk visit panes without a mouse.
        .onReceive(NotificationCenter.default.publisher(for: .otoProbeSelectPane)) { note in
            guard let raw = note.object as? String,
                  let pane = SettingsPane(rawValue: raw)
            else { return }
            self.select(pane)
        }
        // Probe-only: seeds the sidebar search so a typed search state can be
        // captured (the list collapses to "No results").
        .onReceive(NotificationCenter.default.publisher(for: .otoProbeSearch)) { note in
            guard let text = note.object as? String else { return }
            searchText = text
        }
#endif
        .onReceive(NotificationCenter.default.publisher(for: .otoSelectSettingsPane)) { note in
            guard let raw = note.object as? String,
                  let pane = SettingsPane(rawValue: raw)
            else { return }
            _ = paneBridge?.consumeRequestedPane()
            self.select(pane)
        }
        // Granting happens in System Settings, so coming back must refresh
        // permissions immediately without re-running heavy probes every switch.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            uiState.refreshOnActivate()
        }
    }

    private var sidebarContent: some View {
        VStack(spacing: 0) {
            // Breathing room for the macOS traffic lights (top-left), matching
            // Radian's clean sidebar layout with no search bar clutter.
            Spacer()
                .frame(height: 48)

            RadianSettingsSidebarList(
                items: filteredPanes,
                isSearching: !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                selection: self.sidebarSelection
            )
            .onChange(of: filteredPanes) { _, panes in
                guard let first = panes.first, !panes.contains(selection) else { return }
                select(first, recordHistory: false)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .font(.system(size: 13))
        .fontDesign(.rounded)
    }

    private var detailContent: some View {
        // Switch panes immediately with no opacity/offset fade-in delay so
        // navigating the sidebar feels instantaneous with zero reload flicker.
        paneContent
            .font(.system(size: 13))
            .fontDesign(.rounded)
            .controlSize(.regular)
            .textFieldStyle(.roundedBorder)
            .background(Color.clear)
    }

    /// The pane's master control, in the titlebar's trailing cluster. A real
    /// on/off is a switch; the pane's primary action is a toolbar button, so
    /// it inherits the same glass circle as back/forward and sits on their
    /// baseline. Sized by the toolbar, never by a fixed frame: the old 28 pt
    /// frame plus large control size overflowed the 30 pt titlebar controls
    /// and read as a second, heavier button (reported 2026-10-29).
    @ViewBuilder
    private func accessoryView(_ accessory: SettingsChrome.Accessory) -> some View {
        switch accessory {
        case .toggle(let isOn, let help, let set):
            Toggle(help, isOn: Binding(get: { isOn }, set: { set($0) }))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .help(help)
        case .action(let symbol, let help, let run):
            Button(action: run) {
                Image(systemName: symbol)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(help)
            .accessibilityLabel(help)
        }
    }

    @ViewBuilder
    private var paneContent: some View {
        switch selection {
        case .general:
            GeneralPane(login: login)
        case .dictation:
            DictationPane(dispatch: dispatch, uiState: uiState)
        case .dictionary:
            DictionaryPane(
                coordinator: coordinator, dictionary: dictionary,
                dispatch: dispatch, chrome: chrome
            )
        case .snippets:
            SnippetsPane(
                snippets: snippets,
                dispatch: dispatch,
                chrome: chrome,
                onSnippetsChanged: { updated in
                    Task { await coordinator.setSnippets(updated) }
                }
            )
        case .history:
            HistoryPane(history: history, dispatch: dispatch, chrome: chrome)
        case .privacy:
            PrivacyPane(uiState: uiState)
        case .intelligence:
            IntelligencePane(polish: polish, transforms: transforms, chrome: chrome)
        case .about:
            AboutPane(updater: updater)
        }
    }

    /// One selection path: clears the old pane's accessory before switching.
    private func select(_ destination: SettingsPane, recordHistory: Bool = true) {
        guard destination != self.selection else { return }
        self.chrome.publish(nil)
        self.selection = destination
    }
}
