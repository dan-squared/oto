//
//  DictionaryPane.swift
//  Oto
//
//  Spoken-form → replacement rules. Every control binds the real store;
//  the sheet carries validation; deletion confirms.
//
//  A rule is one line and a cluster of actions. The scope it applies in and
//  whether it is on live behind the info button — the row itself stays a
//  readable sentence.
//

import SwiftUI

struct DictionaryPane: View {
    let coordinator: DictationCoordinator
    let dictionary: DictionaryStore
    let dispatch: ShortcutDispatch
    let chrome: SettingsChrome

    @State private var editingRule: DictionaryRule?
    @State private var addingRule = false
    @State private var showClearDictionaryConfirm = false
    @State private var infoRuleID: UUID?
    @AppStorage(CorrectionLearnerSettings.defaultsKey) private var learnFromCorrections = true

    var body: some View {
        VStack(spacing: 0) {
            if dictionary.saveFailed { SaveFailureNote() }
            if dictionary.rules.isEmpty {
                VStack(spacing: 0) {
                    OtoPaneCanvas {
                        OtoEmptyState(
                            symbol: "character.book.closed",
                            title: "Your words, your way",
                            message: "Teach Oto how you say things. A spoken form becomes the replacement every time you dictate.",
                            chips: [
                                .init(symbol: "person.text.rectangle", label: "Names", color: .crimson),
                                .init(symbol: "textformat.abc", label: "Jargon", color: .ocean),
                                .init(symbol: "arrow.right", label: "Shorthand", color: .violet),
                            ],
                            actionTitle: "Add your first rule",
                            action: { addingRule = true },
                            footnote: dictationFootnote("Applies whenever you dictate with")
                        )
                    }
                    Divider().opacity(0.5)
                    learnFromCorrectionsRow
                        .padding(.horizontal, 34)
                        .padding(.vertical, 12)
                }
            } else {
                OtoPaneForm {
                    Section {
                        ForEach(dictionary.rules) { rule in
                            self.row(for: rule)
                        }
                    }

                    Section {
                        learnFromCorrectionsRow
                        HStack(spacing: 12) {
                            Spacer(minLength: 0)
                            Button("Clear All…", role: .destructive) { showClearDictionaryConfirm = true }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .tint(.red)
                        }
                        OtoPanelNote("Whole words only — never inside links or paths. App rules win in their app.")
                    }
                }
            }
        }
        .onAppear { publishAccessory() }
        .onChange(of: dictionary.rules.count) { _, _ in publishAccessory() }
#if DEBUG
        // Probe-only (never posted in normal use): opens the first rule's
        // details so the popover anchor can be checked from a real capture.
        .onReceive(NotificationCenter.default.publisher(for: .otoProbeOpenInfo)) { _ in
            infoRuleID = dictionary.rules.first?.id
        }
        .onReceive(NotificationCenter.default.publisher(for: .otoProbeCloseInfo)) { _ in
            infoRuleID = nil
        }
#endif
        .sheet(isPresented: $addingRule) {
            DictionaryRuleEditor(rule: nil, dictionary: dictionary) { saved in
                addingRule = false
                if saved != nil { pushRules() }
            }
        }
        .sheet(item: $editingRule) { rule in
            DictionaryRuleEditor(rule: rule, dictionary: dictionary) { saved in
                editingRule = nil
                if saved != nil { pushRules() }
            }
        }
        .confirmationDialog(
            "Delete all dictionary rules?",
            isPresented: $showClearDictionaryConfirm,
            titleVisibility: .visible
        ) {
            let count = dictionary.rules.count
            Button("Delete \(count) \(count == 1 ? "rule" : "rules")", role: .destructive) {
                Task {
                    await dictionary.clearAll()
                    pushRules()
                }
            }
        } message: {
            Text("This removes every dictionary rule on this Mac. Cannot be undone.")
        }
    }

    private var learnFromCorrectionsRow: some View {
        VStack(alignment: .leading, spacing: 3) {
            Toggle("Learn from corrections", isOn: $learnFromCorrections)
                .accessibilityIdentifier("LearnFromCorrectionsToggle")
                .frame(maxWidth: .infinity)
            Text("Automatically adds names and terms you manually fix right after dictating.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Row

    private func row(for rule: DictionaryRule) -> some View {
        HStack(spacing: 10) {
            Text("\"\(rule.spoken)\" → \"\(rule.replacement)\"")
                .font(.system(size: 13))
                .lineLimit(1)
                .truncationMode(.middle)
                .opacity(rule.isEnabled ? 1 : 0.45)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { editingRule = rule }

            OtoRowActions {
                OtoRowButton(symbol: "info.circle", help: "Rule details") {
                    infoRuleID = rule.id
                }
                // Anchored to the button that opens it: the glass arrow must
                // point at the eye, never at the row's leading edge.
                .popover(isPresented: self.infoBinding(for: rule.id), arrowEdge: .top) {
                    OtoInfoPopover(
                        title: rule.spoken,
                        rows: [
                            .init(label: "Applies in", value: rule.bundleIDs.isEmpty
                                ? "Everywhere"
                                : InstalledApps.names(for: rule.bundleIDs)),
                            .init(label: "Status", value: rule.isEnabled ? "On" : "Off"),
                        ],
                        note: "Becomes “\(rule.replacement)”"
                    )
                }
                OtoRowButton(symbol: "pencil", help: "Edit rule") {
                    editingRule = rule
                }
                OtoRowButton(symbol: "trash", help: "Delete rule", danger: true) {
                    Task {
                        await dictionary.remove(id: rule.id)
                        pushRules()
                    }
                }
            }
        }
    }

    private func infoBinding(for id: UUID) -> Binding<Bool> {
        Binding(
            get: { infoRuleID == id },
            set: { if !$0, infoRuleID == id { infoRuleID = nil } }
        )
    }

    // MARK: - Plumbing

    /// The add action takes the corner: it is this pane's master control, and
    /// the empty state's button does exactly the same thing.
    private func publishAccessory() {
        chrome.publish(.action(symbol: "plus", help: "Add rule") { addingRule = true })
    }

    /// The real hold key, so the footnote teaches the gesture the app is
    /// actually using.
    private func dictationFootnote(_ lead: String) -> OtoEmptyFootnote {
        let keys = KeyNames.chips(for: dispatch.configuration.hold.kind)
        return keys.isEmpty
            ? OtoEmptyFootnote(lead: "\(lead) your shortcut.")
            : OtoEmptyFootnote(lead: lead, keys: keys, tail: ".")
    }

    private func pushRules() {
        Task { await coordinator.setDictionaryRules(dictionary.rules) }
    }
}

// MARK: - Rule editor sheet

private struct DictionaryRuleEditor: View {
    let rule: DictionaryRule?
    let dictionary: DictionaryStore
    let onDone: (DictionaryRule?) -> Void

    @State private var spoken = ""
    @State private var replacement = ""
    @State private var scopeGlobal = true
    @State private var bundleIDs: [String] = []
    @State private var isEnabled = true
    @State private var isSaving = false
    @State private var error: String?
    @State private var warning: String?

    var body: some View {
        Form {
            Section("Rule") {
                LabeledContent("What you say") {
                    OtoInputWell(placeholder: "Spoken phrase", text: $spoken)
                }
                LabeledContent("Replacement") {
                    OtoInputWell(placeholder: "Written text", text: $replacement)
                }
                // Scope is picked, never typed: names are what people know.
                OtoAppScopePicker(isGlobal: $scopeGlobal, bundleIDs: $bundleIDs)
                Toggle("Enabled", isOn: $isEnabled)
            }
            if let warning {
                Text(warning).font(.caption).foregroundStyle(.secondary)
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            HStack {
                Button("Cancel", role: .cancel) { onDone(nil) }
                    .disabled(isSaving)
                Spacer()
                Button(isSaving ? "Saving…" : "Save") { save() }
                    .buttonStyle(.borderedProminent)
                    .disabled(isSaving)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 420, minHeight: 320)
        .onAppear { seed() }
        .onChange(of: spoken) { _, _ in recomputeWarning() }
        .onChange(of: scopeGlobal) { _, _ in recomputeWarning() }
        .onChange(of: bundleIDs) { _, _ in recomputeWarning() }
        .onChange(of: isEnabled) { _, _ in recomputeWarning() }
    }

    private func seed() {
        if let rule {
            spoken = rule.spoken
            replacement = rule.replacement
            scopeGlobal = rule.bundleIDs.isEmpty
            bundleIDs = rule.bundleIDs
            isEnabled = rule.isEnabled
        }
        recomputeWarning()
    }

    private func recomputeWarning() {
        let trimmed = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            warning = nil
            return
        }
        let draft = DictionaryRule(
            id: rule?.id ?? UUID(),
            spoken: spoken,
            replacement: replacement,
            bundleIDs: scopeGlobal ? [] : bundleIDs,
            isEnabled: isEnabled
        )
        warning = dictionary.precedenceWarning(for: draft)
    }

    private func save() {
        guard !isSaving else { return }
        error = nil
        isSaving = true
        Task {
            defer { isSaving = false }
            let scope: AppScope = scopeGlobal ? .global : .apps(bundleIDs)
            if let rule {
                var edited = rule
                edited.spoken = spoken
                edited.replacement = replacement
                edited.isEnabled = isEnabled
                switch await dictionary.update(edited, scope: scope) {
                case .success(let saved): onDone(saved)
                case .failure(let failure): error = failure.errorDescription
                }
            } else {
                switch await dictionary.add(
                    spoken: spoken, replacement: replacement,
                    scope: scope, isEnabled: isEnabled
                ) {
                case .success(let saved): onDone(saved)
                case .failure(let failure): error = failure.errorDescription
                }
            }
        }
    }
}
