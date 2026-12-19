//
//  SnippetsPane.swift
//  Oto
//
//  Saved expansions. Every control binds the real store; the sheet carries
//  validation.
//
//  One name, one preview line, one cluster: edit, delete. The expansion is
//  copied from the editor (the row stays a readable sentence); the scope it
//  applies in lives behind the pencil's sheet.
//

import SwiftUI

struct SnippetsPane: View {
    let snippets: SnippetStore
    let dispatch: ShortcutDispatch
    let chrome: SettingsChrome
    var onSnippetsChanged: (@MainActor ([Snippet]) -> Void)? = nil

    @State private var editingSnippet: Snippet?
    @State private var addingSnippet = false

    var body: some View {
        VStack(spacing: 0) {
            if snippets.saveFailed { SaveFailureNote() }
            if snippets.snippets.isEmpty {
                OtoPaneCanvas {
                    OtoEmptyState(
                        symbol: "text.quote",
                        title: "Text you say once, use often",
                        message: "Save the paragraph, the address, the signature. Copy it from here whenever you need it.",
                        chips: [
                            .init(symbol: "signature", label: "Signature", color: .crimson),
                            .init(symbol: "mappin.and.ellipse", label: "Address", color: .ocean),
                            .init(symbol: "link", label: "Meeting link", color: .violet),
                        ],
                        actionTitle: "Save your first snippet",
                        action: { addingSnippet = true },
                        footnote: dictationFootnote()
                    )
                }
            } else {
                OtoPaneForm {
                    Section {
                        ForEach(snippets.snippets) { snippet in
                            self.row(for: snippet)
                        }
                    }

                    Section {
                        OtoPanelNote("Manual by default. Turn on voice expansion in a snippet to expand it only when you dictate its exact name.")
                    }
                }
            }
        }
        .onAppear { publishAccessory() }
        .onChange(of: snippets.snippets.count) { _, _ in publishAccessory() }
        .sheet(isPresented: $addingSnippet) {
            SnippetEditor(snippet: nil, snippets: snippets) { saved in
                addingSnippet = false
                if saved { onSnippetsChanged?(snippets.snippets) }
            }
        }
        .sheet(item: $editingSnippet) { snippet in
            SnippetEditor(snippet: snippet, snippets: snippets) { saved in
                editingSnippet = nil
                if saved { onSnippetsChanged?(snippets.snippets) }
            }
        }
    }

    // MARK: - Row

    private func row(for snippet: Snippet) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(snippet.name)
                        .font(.system(size: 13))
                        .lineLimit(1)
                    if snippet.voiceTriggerEnabled {
                        Image(systemName: "waveform")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .help("Expands when dictated alone")
                            .accessibilityLabel("Expands when dictated alone")
                    }
                }
                Text(snippet.preview())
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture { editingSnippet = snippet }

            OtoRowActions {
                OtoRowButton(symbol: "pencil", help: "Edit snippet") {
                    editingSnippet = snippet
                }
                OtoRowButton(symbol: "trash", help: "Delete snippet", danger: true) {
                    Task {
                        await snippets.remove(id: snippet.id)
                        onSnippetsChanged?(snippets.snippets)
                    }
                }
            }
        }
    }

    // MARK: - Plumbing

    /// The add action takes the corner; the empty state's button mirrors it.
    private func publishAccessory() {
        chrome.publish(.action(symbol: "plus", help: "Add snippet") { addingSnippet = true })
    }

    /// Copy happens in the editor (the row no longer carries a copy button),
    /// so the footnote teaches the path that exists.
    private func dictationFootnote() -> OtoEmptyFootnote {
        let keys = KeyNames.chips(for: dispatch.configuration.hold.kind)
        return keys.isEmpty
            ? OtoEmptyFootnote(lead: "Copy from the menu bar, or enable voice expansion per snippet.")
            : OtoEmptyFootnote(lead: "Dictate first, then save the words here. Your key is", keys: keys, tail: ".")
    }
}

// MARK: - Snippet editor sheet

private struct SnippetEditor: View {
    let snippet: Snippet?
    let snippets: SnippetStore
    let onDone: (Bool) -> Void

    @State private var name = ""
    @State private var expansion = ""
    @State private var scopeGlobal = true
    @State private var bundleIDs: [String] = []
    @State private var voiceTriggerEnabled = false
    @State private var isSaving = false
    @State private var error: String?
    @State private var copiedFeedback = false

    var body: some View {
        Form {
            Section("Snippet") {
                LabeledContent("Name") {
                    OtoInputWell(placeholder: "Trigger name", text: $name)
                }
                OtoTextWell(
                    text: $expansion,
                    placeholder: "Expansion text…",
                    minHeight: 90
                )
                // Scope is picked, never typed (see DictionaryPane).
                OtoAppScopePicker(isGlobal: $scopeGlobal, bundleIDs: $bundleIDs)
                Toggle("Expand when dictated alone", isOn: $voiceTriggerEnabled)
                Text("Only expands when your entire dictation matches this name in the selected apps.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            HStack {
                Button("Cancel", role: .cancel) { onDone(false) }
                    .disabled(isSaving)
                Spacer()
                Button(copiedFeedback ? "Copied" : "Copy expansion") { copyDraft() }
                Button(isSaving ? "Saving…" : "Save") { save() }
                    .buttonStyle(.borderedProminent)
                    .disabled(isSaving)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 420, minHeight: 360)
        .onAppear { seed() }
    }

    private func seed() {
        if let snippet {
            name = snippet.name
            expansion = snippet.expansion
            scopeGlobal = snippet.bundleIDs.isEmpty
            bundleIDs = snippet.bundleIDs
            voiceTriggerEnabled = snippet.voiceTriggerEnabled
        }
    }

    private func copyDraft() {
        // Empty drafts refuse with guidance (writing "" would destroy the
        // clipboard for nothing). Copy is an explicit command, so a filled
        // draft writes straight through.
        guard !expansion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            error = "Enter the text to insert before copying."
            return
        }
        error = nil
        ClipboardWrite.text(expansion)
        copiedFeedback = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            copiedFeedback = false
        }
    }

    private func save() {
        guard !isSaving else { return }
        error = nil
        isSaving = true
        Task {
            defer { isSaving = false }
            let scope: AppScope = scopeGlobal ? .global : .apps(bundleIDs)
            let result: Result<Snippet, SnippetValidationError>
            if var snippet {
                snippet.name = name
                snippet.expansion = expansion
                snippet.voiceTriggerEnabled = voiceTriggerEnabled
                result = await snippets.update(snippet, scope: scope)
            } else {
                result = await snippets.add(
                    name: name,
                    expansion: expansion,
                    scope: scope,
                    voiceTriggerEnabled: voiceTriggerEnabled
                )
            }
            switch result {
            case .success: onDone(true)
            case .failure(let failure): error = failure.errorDescription
            }
        }
    }
}
