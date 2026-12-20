//
//  DictationPane.swift
//  Oto
//
//  Everything that makes dictation work: speech assets, shortcut, microphone,
//  and a safe field to try it in. Permissions are not repeated here — Privacy
//  is their one home (round 2, 2026-10-31). Every row binds a real backend;
//  rows without backends do not exist here.
//

import AppKit
import Carbon.HIToolbox
import SwiftUI

private enum KeyboardSettingsLink {
    nonisolated static func candidates() -> [URL] {
        [
            "x-apple.systempreferences:com.apple.Keyboard-Settings.extension",
            "x-apple.systempreferences:com.apple.preference.keyboard",
            "x-apple.systempreferences:",
        ].compactMap(URL.init(string:))
    }
}

struct DictationPane: View {
    let dispatch: ShortcutDispatch
    let uiState: SettingsUIState

    @State private var capturePopoverSlot: ShortcutSlot?
    @State private var shortcutMessage: String?
    /// Row snapshots of the two live kinds. `ShortcutDispatch` is not
    /// observable, so the rows read these (seeded in `init`, refreshed on
    /// every recorder change) — the pane body then redraws even while the
    /// recorder popover is still open.
    @State private var holdKind: ShortcutTrigger.Kind
    @State private var handsFreeKind: ShortcutTrigger.Kind
    @State private var fnUsage: SystemFnUsage = SystemFnUsage.read()
    @AppStorage(SmartSpacing.defaultsKey) private var smartSpacingEnabled = true
    @AppStorage(SpeechCleanupSettings.smartCleanupKey) private var smartCleanupEnabled = true
    @AppStorage(SpeechCleanupSettings.spokenFormattingKey) private var spokenFormatting = false
    @AppStorage(AirPodsStereoSettings.defaultsKey) private var keepAirPodsInStereo = false

    @State private var confirmDeleteCohere = false
    @State private var confirmDeleteCleanupV3 = false
    @State private var cachedPickerLocales: [PickerLocaleOption] = []
    @State private var cachedLocaleNames: [String: String] = [:]
    @State private var cachedSystemLabel = "System"

    init(dispatch: ShortcutDispatch, uiState: SettingsUIState) {
        self.dispatch = dispatch
        self.uiState = uiState
        _holdKind = State(initialValue: dispatch.configuration.hold.kind)
        _handsFreeKind = State(initialValue: dispatch.configuration.handsFree.kind)
    }

    var body: some View {
        OtoPaneForm {
            // No "Dictation" header — the sidebar already says it.

            Section {
                Picker("Engine", selection: engineSelection) {
                    ForEach(SpeechEngine.allCases) { engine in
                        Text(engine.displayName).tag(engine)
                    }
                }
                .help("Choose the on-device speech recognition engine")

                switch uiState.selectedEngine {
                case .appleSpeech:
                    Picker("Language", selection: languageSelection) {
                        Text(cachedSystemLabel)
                            .tag(SpeechLocalePreference.systemTag)
                        if !cachedPickerLocales.isEmpty {
                            Divider()
                            ForEach(cachedPickerLocales, id: \.tag) { option in
                                Text(cachedLocaleNames[option.tag] ?? option.tag)
                                    .tag(option.tag)
                            }
                        }
                    }
                    .disabled(uiState.isPreparing)

                    LabeledContent("Readiness") {
                        if uiState.isPreparing {
                            OtoProgressStatus(progress: uiState.prepareProgress) {
                                uiState.cancelPrepare()
                            }
                        } else {
                            switch uiState.speechReadiness {
                            case .ready:
                                OtoStatus(text: "Ready", tone: .ok)
                            case .microphoneDenied:
                                OtoStatus(text: "Microphone needed", tone: .warn)
                            case .unsupportedLocale:
                                OtoStatus(text: "Unavailable", tone: .warn)
                            case .assetsPreparing:
                                OtoStatusAction(text: "Preparing…", tone: .idle, busy: true) {}
                            case .assetsNotPrepared:
                                // The state is the button: one control, no second
                                // "Prepare" button under a "Not prepared" pill.
                                OtoStatusAction(
                                    text: "Not prepared",
                                    tone: .warn,
                                    help: "Download the on-device speech model for this language"
                                ) {
                                    Task { await uiState.runPrepare() }
                                }
                            case nil:
                                OtoStatus(text: "Checking…", tone: .idle)
                            }
                        }
                    }
                    if !uiState.speechReady {
                        OtoPanelNote(uiState.prepareFeedback ?? uiState.readinessText)
                    }

                case .cohereNano:
                    Picker("Language", selection: cohereLanguageSelection) {
                        ForEach(CohereLanguagePreference.allCases) { lang in
                            Text(lang.displayName).tag(lang)
                        }
                    }
                    .help("Explicit language gives best accuracy on short clips under 4 seconds")

                    cohereModelRow

                    OtoPanelNote(cohereFootnote)
                }
            } header: {
                Text("Speech")
            }
#if DEBUG
            .onReceive(NotificationCenter.default.publisher(for: .otoProbeOpenRecorder)) { note in
                // Probe-only (never posted in normal use): opens a recorder so
                // the popover's footer and ⌫ path can be captured.
                guard let raw = note.object as? String else { return }
                capturePopoverSlot = raw == "handsFree" ? .handsFree : .hold
            }
#endif
            .onAppear {
                // Keep pane appear lightweight: sync in-memory shortcut state
                // and fast synchronous permissions without re-firing CoreAudio
                // HAL enumeration or Cohere disk scans on every pane switch.
                syncFromDispatch()
                rebuildLocaleCache()
                uiState.refreshPermissions()
                let latestFn = SystemFnUsage.read()
                if fnUsage != latestFn { fnUsage = latestFn }
            }
            .onChange(of: uiState.supportedLocales) { _, _ in
                rebuildLocaleCache()
            }
            .onChange(of: uiState.selectedLocaleIdentifier) { _, _ in
                rebuildLocaleCache()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                let latestFn = SystemFnUsage.read()
                if fnUsage != latestFn { fnUsage = latestFn }
            }
            .onReceive(NotificationCenter.default.publisher(for: .otoSettingsWindowWillHide)) { _ in
                if capturePopoverSlot != nil {
                    capturePopoverSlot = nil
                    dispatch.setSuspended(false)
                }
            }

            // One row per shortcut: the grouped Form draws the same divider
            // between them that every other section gets. A single VStack
            // row read as one control with two keycaps.
            Section("Shortcut") {
                shortcutRow("Push-to-talk", slot: .hold)
                shortcutRow("Hands-free", slot: .handsFree)

                // Teaching, not a control: double-tapping the hold key is the
                // only route into hands-free without a second shortcut, and
                // Settings was silent about it (only onboarding said so). One
                // short line, same weight as the conditional warning below,
                // naming the key as recorded — never a hard-coded glyph.
                if holdKind != .unassigned {
                    Label(
                        "Double-tap \(KeyNames.shortLabel(for: holdKind)) to record without holding.",
                        systemImage: "hand.tap"
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("DoubleTapHint")
                }

                if requiresAccessibility && uiState.hasCheckedPermissions && !uiState.axTrusted {
                    HStack(spacing: 8) {
                        Label("Requires Accessibility", systemImage: "hand.raised")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        OtoStatusAction(
                            text: "Accessibility Settings",
                            tone: .warn,
                            help: "Open System Settings → Privacy & Security → Accessibility"
                        ) {
                            uiState.requestAccessibilityPrompt()
                            uiState.refreshPermissions()
                            if !uiState.axTrusted,
                               let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
                            {
                                SettingsLinkOpener.open([url])
                            }
                            uiState.startAccessibilityTrustPolling()
                        }
                    }
                }

                if usesFnKey && fnUsage != .none {
                    HStack(spacing: 8) {
                        Label(
                            "Set “Press 🌐 key to” → “Do Nothing” in Keyboard Settings for instant fn dictation.",
                            systemImage: "globe"
                        )
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        Button("Keyboard Settings") {
                            SettingsLinkOpener.open(KeyboardSettingsLink.candidates())
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                if let shortcutMessage {
                    Label(shortcutMessage, systemImage: "exclamationmark.circle")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            Section {
                Picker("Input", selection: microphoneSelection) {
                    ForEach(uiState.inputDevices) { device in
                        Text(device.name).tag(device.uid)
                    }
                }
                .disabled(uiState.inputDevices.isEmpty)
                .help("Choose the Mac's default input device")
                MicStatusRow(uiState: uiState, title: "Status")
                toggleRow(
                    "Keep AirPods in stereo",
                    isOn: $keepAirPodsInStereo,
                    note: "Keeps supported AirPods in high-quality stereo while dictating instead of switching to call audio.",
                    identifier: "AirPodsStereoToggle"
                )
                .onChange(of: keepAirPodsInStereo) { _, _ in
                    uiState.reconcileAirPodsStereo()
                }
                OtoPanelNote("Sets the Mac's input — every app follows it.")
            } header: {
                Text("Microphone")
            }

            Section {
                toggleRow(
                    "Clean up speech",
                    isOn: $smartCleanupEnabled,
                    note: "Removes filler words, self-corrections, and repeated words, and fixes punctuation automatically.",
                    identifier: "SmartCleanupToggle"
                )
                if smartCleanupEnabled {
                    cleanupV3ModelRow
                    OtoPanelNote(cleanupV3Footnote)
                }
            } header: {
                Text("Speech Cleanup")
            }

            Section {
                toggleRow(
                    "Smart spacing",
                    isOn: $smartSpacingEnabled,
                    note: "Adds spaces and matches mid-sentence capitalization at your cursor.",
                    identifier: "SmartSpacingToggle"
                )
                toggleRow(
                    "Spoken line breaks",
                    isOn: $spokenFormatting,
                    note: "Say “new line” or “new paragraph” to insert line breaks.",
                    identifier: "SpokenFormattingToggle"
                )
            } header: {
                Text("Formatting")
            }

            DictationTrialSection()
        }
    }

    // MARK: - Shortcut

    private func syncFromDispatch() {
        holdKind = dispatch.configuration.hold.kind
        handsFreeKind = dispatch.configuration.handsFree.kind
    }

    private var requiresAccessibility: Bool {
        func needsAX(_ kind: ShortcutTrigger.Kind) -> Bool {
            switch kind {
            case .modifierHold, .functionKey: return true
            case .combo, .unassigned: return false
            }
        }
        return needsAX(holdKind) || needsAX(handsFreeKind)
    }

    private var usesFnKey: Bool {
        let fn = ShortcutTrigger.Kind.modifierHold(keyCode: UInt16(kVK_Function))
        return holdKind == fn || handsFreeKind == fn
    }

    private func shortcutRow(_ title: String, slot: ShortcutSlot) -> some View {
        let kind = slot == .hold ? holdKind : handsFreeKind
        let chips = KeyNames.chips(for: kind)

        return HStack(spacing: 8) {
            Text(title)
                .frame(maxWidth: .infinity, alignment: .leading)

            OtoShortcutField(
                chips: chips,
                active: capturePopoverSlot == slot,
                recordLabel: "Record \(title) shortcut",
                onRecord: {
                    shortcutMessage = nil
                    capturePopoverSlot = slot
                }
            )
            .disabled(capturePopoverSlot != nil && capturePopoverSlot != slot)
            .help("Click to record a shortcut")
            .popover(isPresented: capturePopoverBinding(for: slot), arrowEdge: .top) {
                ShortcutCapturePopover(
                    dispatch: dispatch,
                    slot: slot,
                    onChange: syncFromDispatch,
                    onClose: {
                        capturePopoverSlot = nil
                        syncFromDispatch()
                    }
                )
            }
        }
    }

    private func capturePopoverBinding(for slot: ShortcutSlot) -> Binding<Bool> {
        Binding(
            get: { capturePopoverSlot == slot },
            set: { if !$0, capturePopoverSlot == slot { capturePopoverSlot = nil } }
        )
    }

    private struct PickerLocaleOption: Equatable {
        let tag: String
        let locale: Locale
    }

    private func rebuildLocaleCache() {
        var options = uiState.supportedLocales.map {
            PickerLocaleOption(tag: $0.identifier(.bcp47), locale: $0)
        }
        if let selected = uiState.selectedLocaleIdentifier,
           !selected.isEmpty,
           !options.contains(where: { $0.tag == selected })
        {
            options.insert(
                PickerLocaleOption(tag: selected, locale: Locale(identifier: selected)),
                at: 0
            )
        }
        let names = SpeechLocalePreference.displayNames(for: options.map(\.locale))
        let systemLabel: String
        if let resolved = SpeechLocaleMatching.bestMatch(for: .current, in: uiState.supportedLocales) {
            let name = names[resolved.identifier(.bcp47)]
                ?? SpeechLocalePreference.displayName(for: resolved)
            systemLabel = "System (\(name))"
        } else {
            systemLabel = "System"
        }
        cachedPickerLocales = options
        cachedLocaleNames = names
        cachedSystemLabel = systemLabel
    }

    private var languageSelection: Binding<String> {
        Binding(
            get: { uiState.selectedLocaleIdentifier ?? SpeechLocalePreference.systemTag },
            set: { tag in
                uiState.selectLocale(tag.isEmpty ? nil : tag)
            }
        )
    }

    private var engineSelection: Binding<SpeechEngine> {
        Binding(
            get: { uiState.selectedEngine },
            set: { uiState.setSpeechEngine($0) }
        )
    }

    private var cohereLanguageSelection: Binding<CohereLanguagePreference> {
        Binding(
            get: { uiState.cohereLanguage },
            set: { uiState.setCohereLanguage($0) }
        )
    }

    @ViewBuilder
    private var cohereModelRow: some View {
        switch uiState.cohereModelState {
        case .notInstalled:
            LabeledContent("Model") {
                OtoStatusAction(
                    text: "Download (\(Self.formatBytes(CohereModelManifest.totalExpectedBytes)))",
                    tone: .warn,
                    help: "Download Cohere Transcribe 2 Nano for offline Apple Neural Engine transcription"
                ) {
                    uiState.startOrResumeCohereDownload()
                }
            }

        case .downloading(let done, let total):
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text("Model")
                    Spacer(minLength: 8)
                    if done == 0 {
                        Text("Connecting…")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("\(Self.formatBytes(done)) of \(Self.formatBytes(total)) · \(Int((uiState.cohereModelState.progressFraction * 100).rounded()))%")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Button("Cancel") {
                        uiState.cancelCohereDownload()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                if done == 0 {
                    ProgressView()
                        .progressViewStyle(.linear)
                } else {
                    ProgressView(value: uiState.cohereModelState.progressFraction)
                        .progressViewStyle(.linear)
                }
            }

        case .interrupted(let done, let total, _):
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text("Model")
                    Spacer(minLength: 8)
                    Text("Paused · \(Self.formatBytes(done)) of \(Self.formatBytes(total))")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    Button("Resume") {
                        uiState.startOrResumeCohereDownload()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    Button("Cancel") {
                        uiState.cancelCohereDownload()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                ProgressView(value: uiState.cohereModelState.progressFraction)
                    .progressViewStyle(.linear)
            }

        case .verifying:
            LabeledContent("Model") {
                OtoStatusAction(text: "Verifying…", tone: .idle, busy: true) {}
            }

        case .optimizing:
            LabeledContent("Model") {
                OtoStatusAction(text: "Optimizing for Neural Engine…", tone: .idle, busy: true) {}
            }

        case .installed(let diskBytes):
            LabeledContent("Model") {
                HStack(spacing: 8) {
                    OtoStatus(text: "Ready · \(Self.formatBytes(diskBytes))", tone: .ok)
                    OtoActionPill(
                        "Remove",
                        destructive: true,
                        help: "Delete the downloaded Cohere model files from disk"
                    ) {
                        confirmDeleteCohere = true
                    }
                }
            }
            .alert("Remove Cohere Transcribe 2 Nano?", isPresented: $confirmDeleteCohere) {
                Button("Cancel", role: .cancel) {}
                Button("Remove", role: .destructive) {
                    uiState.deleteCohereModel()
                }
            } message: {
                Text("This removes the \(Self.formatBytes(diskBytes)) on-device model from your Mac. You can re-download it anytime.")
            }

        case .failed:
            LabeledContent("Model") {
                OtoStatusAction(
                    text: "Retry download",
                    tone: .warn,
                    help: "Retry downloading the Cohere Transcribe 2 Nano model"
                ) {
                    uiState.startOrResumeCohereDownload()
                }
            }
        }
    }

    private var cohereFootnote: String {
        switch uiState.cohereModelState {
        case .interrupted(_, _, let reason):
            return reason
        case .failed(let reason):
            return "Download failed: \(reason)"
        case .downloading:
            return "Downloading on-device Core ML weights. You can close Settings — progress continues in the background."
        case .verifying:
            return "Checking downloaded files before enabling offline transcription."
        case .optimizing:
            return "One-time Apple Neural Engine optimization (a few seconds) so your first dictation is instant."
        case .installed:
            return "Runs locally on the Apple Neural Engine (0% GPU). Automatically unloads after 15 minutes idle and works with Dictionary, Snippets, and Auto Cleanup."
        case .notInstalled:
            return "On-device 14-language model for Apple Neural Engine (~530 MB). Downloads never start automatically on shortcut press."
        }
    }

    private func toggleRow(
        _ title: String,
        isOn: Binding<Bool>,
        note: String,
        identifier: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Toggle(title, isOn: isOn)
                .accessibilityIdentifier(identifier)
                .frame(maxWidth: .infinity)
            Text(note)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var cleanupV3ModelRow: some View {
        switch uiState.cleanupV3ModelState {
        case .notInstalled:
            LabeledContent("Model") {
                OtoStatusAction(
                    text: "Download (\(Self.formatBytes(CleanupV3ModelArtifact.expectedBytes)))",
                    tone: .warn,
                    help: "Download the 30 MB on-device cleanup model for best accuracy"
                ) {
                    uiState.startCleanupV3Download()
                }
            }

        case .downloading(let done, let total):
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text("Model")
                    Spacer(minLength: 8)
                    if done == 0 {
                        Text("Connecting…")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("\(Self.formatBytes(done)) of \(Self.formatBytes(total)) · \(Int((uiState.cleanupV3ModelState.progressFraction * 100).rounded()))%")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Button("Cancel") {
                        uiState.cancelCleanupV3Download()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                if done == 0 {
                    ProgressView()
                        .progressViewStyle(.linear)
                } else {
                    ProgressView(value: uiState.cleanupV3ModelState.progressFraction)
                        .progressViewStyle(.linear)
                }
            }

        case .verifying:
            LabeledContent("Model") {
                OtoStatusAction(text: "Verifying…", tone: .idle, busy: true) {}
            }

        case .compiling:
            LabeledContent("Model") {
                OtoStatusAction(text: "Optimizing…", tone: .idle, busy: true) {}
            }

        case .installed(let diskBytes):
            LabeledContent("Model") {
                HStack(spacing: 8) {
                    OtoStatus(text: "Ready · \(Self.formatBytes(diskBytes))", tone: .ok)
                    OtoActionPill(
                        "Remove",
                        destructive: true,
                        help: "Delete the downloaded speech cleanup model from disk"
                    ) {
                        confirmDeleteCleanupV3 = true
                    }
                }
            }
            .alert("Remove Speech Cleanup Model?", isPresented: $confirmDeleteCleanupV3) {
                Button("Cancel", role: .cancel) {}
                Button("Remove", role: .destructive) {
                    uiState.deleteCleanupV3Model()
                }
            } message: {
                Text("This removes the \(Self.formatBytes(diskBytes)) on-device cleanup model from your Mac. You can re-download it anytime.")
            }

        case .failed:
            LabeledContent("Model") {
                OtoStatusAction(
                    text: "Retry download",
                    tone: .warn,
                    help: "Retry downloading the 30 MB on-device cleanup model"
                ) {
                    uiState.startCleanupV3Download()
                }
            }
        }
    }

    private var cleanupV3Footnote: String {
        switch uiState.cleanupV3ModelState {
        case .failed(let reason):
            return "Download failed: \(reason)"
        case .installed:
            return "Runs locally on this Mac in milliseconds. Works offline and adapts automatically to chat and writing apps."
        case .downloading, .verifying, .compiling:
            return "Installing the 30 MB on-device cleanup model. You can close Settings while it finishes."
        case .notInstalled:
            return "Download the 30 MB on-device model for best accuracy on fillers, self-corrections, punctuation, and numbers."
        }
    }

    private static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private var microphoneSelection: Binding<String> {
        Binding(
            get: { uiState.defaultInputUID ?? "" },
            set: { uid in
                guard let device = uiState.inputDevices.first(where: { $0.uid == uid }) else { return }
                _ = MicrophoneSelector.setDefaultInput(device)
                uiState.refreshMicrophones()
            }
        )
    }
}

/// Isolated "Try it" section so typing or focus changes never re-evaluate
/// the rest of `DictationPane`.
private struct DictationTrialSection: View {
    @State private var trialText = ""

    var body: some View {
        Section {
            OtoTextWell(
                text: $trialText,
                placeholder: "Click here and dictate to test…",
                font: .body,
                minHeight: 70
            )
            OtoPanelNote("Dictate anywhere, or here — Oto captures the frontmost app.")
        } header: {
            Text("Try it")
        }
    }
}
