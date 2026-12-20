//
//  HistoryPane.swift
//  Oto
//
//  Opt-in history, final text only. Recovery is Copy + manual paste (the
//  person picks target and timing) — no re-post path in this pane.
//
//  A row is the words and three quiet actions. The app, the time and the
//  cleanup state are facts, not headline copy: they live behind the info
//  button instead of under every transcript.
//

import AppKit
import SwiftUI

/// Per-view memo for the filtered list and resolved app names. `version` +
/// `query` + entry identities gate recomputation so unrelated state tweaks
/// (copy flash, popover) don't re-filter the whole history or re-query
/// LaunchServices for app names.
@MainActor
private final class HistoryPaneCache {
    private var lastVersion: UInt64 = .max
    private var lastQuery = ""
    private var lastCount = -1
    private var lastFirstID: UUID?
    private var lastLastID: UUID?
    private var lastResult: [HistoryEntry] = []
    private var appNames: [String: String] = [:]

    func filtered(_ entries: [HistoryEntry], query: String, version: UInt64) -> [HistoryEntry] {
        let firstID = entries.first?.id
        let lastID = entries.last?.id
        if version == lastVersion, query == lastQuery, entries.count == lastCount,
           firstID == lastFirstID,
           lastID == lastLastID
        {
            return lastResult
        }
        lastVersion = version
        lastQuery = query
        lastCount = entries.count
        lastFirstID = firstID
        lastLastID = lastID
        lastResult = HistoryFilter.filter(entries, query: query)
        return lastResult
    }

    func appName(for bundleID: String?) -> String {
        let key = bundleID ?? ""
        if let cached = appNames[key] { return cached }
        let resolved = AppNames.displayName(forBundleID: bundleID)
        appNames[key] = resolved
        return resolved
    }
}

struct HistoryPane: View {
    let history: HistoryStore
    let dispatch: ShortcutDispatch
    let chrome: SettingsChrome

    @AppStorage("app.Oto.historyEnabled") private var historyEnabled = false
    @State private var showClearConfirm = false
    @State private var showDisableConfirm = false
    @State private var feedback: String?
    @State private var feedbackTask: Task<Void, Never>?
    @State private var historyPage = 1
    @State private var searchQuery = ""
    @State private var debouncedQuery = ""
    @State private var searchTask: Task<Void, Never>?
    @FocusState private var searchFocused: Bool
    @State private var infoEntryID: UUID?
    @State private var copyFlash = OtoCopyFlash()
    @State private var cache = HistoryPaneCache()

    private var filteredEntries: [HistoryEntry] {
        cache.filtered(
            history.entries,
            query: debouncedQuery,
            version: history.entriesVersion
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            if history.saveFailed { SaveFailureNote() }
            if !historyEnabled && history.entries.isEmpty {
                OtoPaneCanvas {
                    OtoEmptyState(
                        symbol: "clock.arrow.circlepath",
                        title: "History is off",
                        message: "Oto keeps nothing. Turn it on and your last \(HistoryStore.maxEntries) transcripts stay here, on this Mac, until you clear them.",
                        chips: Self.chips,
                        actionTitle: "Turn On History",
                        action: { setHistoryEnabled(true) },
                        footnote: OtoEmptyFootnote(lead: "Nothing is uploaded. Turning it off again stops new saves and keeps what is already here.")
                    )
                }
            } else if history.entries.isEmpty {
                OtoPaneCanvas {
                    OtoEmptyState(
                        symbol: "clock.arrow.circlepath",
                        title: "Nothing here yet",
                        message: "Finished dictation lands here with the words, the app you were in, and the time.",
                        chips: Self.chips,
                        footnote: holdFootnote()
                    )
                }
            } else {
                if !historyEnabled {
                    HStack(spacing: 10) {
                        Image(systemName: "pause.circle")
                            .foregroundStyle(.secondary)
                        Text("History is off — new dictations aren’t saved. Existing entries stay here until you clear them.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Button("Turn On") {
                            setHistoryEnabled(true)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 34)
                    .padding(.vertical, 8)
                    .background(Color.primary.opacity(0.04))
                }
                self.list
            }
        }
        .onAppear {
            publishAccessory()
        }
        .onDisappear {
            cancelTransientTasks()
        }
        .onReceive(NotificationCenter.default.publisher(for: .otoSettingsWindowWillHide)) { _ in
            cancelTransientTasks()
        }
        .onChange(of: historyEnabled) { _, new in
            history.setEnabled(new)
            if !new {
                historyPage = 1
                searchQuery = ""
                debouncedQuery = ""
                searchTask?.cancel()
                searchTask = nil
            }
            publishAccessory()
        }
        .onChange(of: searchQuery) { _, newValue in
            searchTask?.cancel()
            if newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                debouncedQuery = ""
                historyPage = 1
                searchTask = nil
                return
            }
            searchTask = Task {
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
                debouncedQuery = newValue
                historyPage = 1
            }
        }
        .onChange(of: history.entries.count) { _, _ in
            historyPage = HistoryPage.clampedPage(historyPage, total: filteredEntries.count)
            publishAccessory()
        }
        .onChange(of: filteredEntries.count) { _, newCount in
            historyPage = HistoryPage.clampedPage(historyPage, total: newCount)
        }
#if DEBUG
        // Probe-only (never posted in normal use): lets the screenshot walk
        // open the first row's details and copy it, so the arrow anchor and
        // the copied tick can be verified from a real window capture.
        .onReceive(NotificationCenter.default.publisher(for: .otoProbeOpenInfo)) { _ in
            infoEntryID = history.entries.first?.id
        }
        .onReceive(NotificationCenter.default.publisher(for: .otoProbeCloseInfo)) { _ in
            infoEntryID = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: .otoProbeCopyFirst)) { _ in
            if let first = history.entries.first { copyEntry(first) }
        }
#endif
        .confirmationDialog(
            "Delete all history on this Mac?",
            isPresented: $showClearConfirm,
            titleVisibility: .visible
        ) {
            let count = history.entries.count
            Button("Delete \(count) \(count == 1 ? "entry" : "entries")", role: .destructive) {
                Task {
                    await history.clearAll()
                    historyPage = 1
                    searchQuery = ""
                    debouncedQuery = ""
                }
            }
        } message: {
            Text("This removes every remembered transcript on this Mac. Cannot be undone.")
        }
        .confirmationDialog(
            "Turn off History?",
            isPresented: $showDisableConfirm,
            titleVisibility: .visible
        ) {
            let count = history.entries.count
            Button("Delete \(count) \(count == 1 ? "entry" : "entries")", role: .destructive) {
                Task { await history.clearAll() }
                historyEnabled = false
                historyPage = 1
            }
            Button("Turn off, keep entries") {
                historyEnabled = false
            }
            Button("Cancel", role: .cancel) {
                publishAccessory()
            }
        } message: {
            Text("Off stops new saves. Existing entries stay on this Mac until cleared.")
        }
    }

    // MARK: - List

    private var list: some View {
        let filtered = filteredEntries
        let pageCount = HistoryPage.pageCount(total: filtered.count)
        return VStack(spacing: 0) {
            self.searchBar
                .padding(.horizontal, 34)
                .padding(.top, 6)
                .padding(.bottom, 10)

            if filtered.isEmpty {
                OtoPaneCanvas {
                    VStack(spacing: 10) {
                        Text("No matching transcripts")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Button("Clear search") {
                            searchQuery = ""
                            debouncedQuery = ""
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .frame(maxWidth: .infinity)
                }
            } else {
                OtoPaneForm {
                    Section {
                        ForEach(HistoryPage.slice(items: filtered, page: historyPage)) { entry in
                            self.row(for: entry)
                        }
                    }
                }

                Divider()
                    .opacity(0.5)

                self.footerBar(filteredCount: filtered.count, pageCount: pageCount)
            }
        }
        .background(Color.clear)
    }

    private func footerBar(filteredCount: Int, pageCount: Int) -> some View {
        HStack(spacing: 10) {
            Button("Clear All…", role: .destructive) {
                showClearConfirm = true
            }
            .buttonStyle(.borderless)
            .font(.system(size: 12))
            .foregroundStyle(.red)

            if let feedback {
                Text(feedback)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .transition(.opacity)
            }

            Spacer(minLength: 0)

            if pageCount > 1 {
                let slots = HistoryPage.visibleSlots(current: historyPage, totalPages: pageCount)
                HStack(spacing: 2) {
                    Button {
                        if historyPage > 1 { historyPage -= 1 }
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 24, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(historyPage <= 1 ? .quaternary : .secondary)
                    .disabled(historyPage <= 1)
                    .accessibilityLabel("Previous page")

                    ForEach(Array(slots.enumerated()), id: \.offset) { _, slot in
                        switch slot {
                        case .page(let number):
                            self.pageButton(number: number, isCurrent: number == historyPage)
                        case .ellipsis:
                            Text("…")
                                .font(.system(size: 12))
                                .foregroundStyle(.tertiary)
                                .frame(width: 18, height: 22)
                        }
                    }

                    Button {
                        if historyPage < pageCount { historyPage += 1 }
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 24, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(historyPage >= pageCount ? .quaternary : .secondary)
                    .disabled(historyPage >= pageCount)
                    .accessibilityLabel("Next page")
                }
            } else {
                Text("\(filteredCount) \(filteredCount == 1 ? "entry" : "entries")")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
        }
        .padding(.horizontal, 34)
        .padding(.vertical, 10)
        .background(Color.clear)
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
            TextField(
                "",
                text: $searchQuery,
                prompt: Text("Search transcripts or apps").foregroundStyle(.tertiary)
            )
            .labelsHidden()
            .textFieldStyle(.plain)
            .font(.system(size: 13))
            .focused($searchFocused)
            .frame(maxWidth: .infinity)
            .accessibilityLabel("Search transcripts or apps")
            if !searchQuery.isEmpty {
                Button {
                    searchQuery = ""
                    debouncedQuery = ""
                    searchFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 32)
        .background(Color.primary.opacity(0.06), in: Capsule())
        .overlay(
            Capsule().strokeBorder(
                searchFocused ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.10),
                lineWidth: searchFocused ? 1.2 : 0.75
            )
        )
        .contentShape(Capsule())
        .onTapGesture {
            searchFocused = true
        }
    }

    private func row(for entry: HistoryEntry) -> some View {
        HStack(spacing: 10) {
            Text(entry.finalText)
                .font(.system(size: 13))
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())

            OtoRowActions {
                OtoRowButton(
                    symbol: self.copyFlash.isCopied(entry.id) ? "checkmark" : "doc.on.doc",
                    help: self.copyFlash.isCopied(entry.id) ? "Copied" : "Copy transcript",
                    tint: self.copyFlash.isCopied(entry.id) ? OtoStatus.Tone.ok.color : OtoPalette.ink
                ) {
                    copyEntry(entry)
                }
                OtoRowButton(symbol: "info.circle", help: "Transcript details") {
                    infoEntryID = entry.id
                }
                .popover(isPresented: self.infoBinding(for: entry.id), arrowEdge: .top) {
                    OtoInfoPopover(
                        title: cache.appName(for: entry.bundleIdentifier),
                        rows: [
                            .init(
                                label: "Saved",
                                value: entry.createdAt.formatted(date: .abbreviated, time: .shortened)
                            ),
                            .init(
                                label: "Cleanup",
                                value: entry.wasCleaned ? "Cleaned with Apple Intelligence" : "Original wording"
                            ),
                        ],
                        actionTitle: entry.wasCleaned && entry.rawText != nil ? "Undo AI edit" : nil,
                        action: entry.wasCleaned && entry.rawText != nil ? { undoCleanup(entry) } : nil
                    )
                }
                OtoRowButton(symbol: "trash", help: "Delete transcript", danger: true) {
                    Task { await history.remove(id: entry.id) }
                }
            }
        }
    }

    private func infoBinding(for id: UUID) -> Binding<Bool> {
        Binding(
            get: { infoEntryID == id },
            set: { if !$0, infoEntryID == id { infoEntryID = nil } }
        )
    }

    @ViewBuilder
    private func pageButton(number: Int, isCurrent: Bool) -> some View {
        Button {
            historyPage = number
        } label: {
            Text("\(number)")
                .font(.system(size: 12, weight: isCurrent ? .semibold : .regular))
                .monospacedDigit()
                .frame(minWidth: 24, minHeight: 22)
                .padding(.horizontal, 4)
                .foregroundStyle(isCurrent ? Color.white : .secondary)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isCurrent ? Color.accentColor : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Page \(number)")
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    // MARK: - Plumbing

    /// The switch takes the window's top-right corner, the way the reference
    /// puts it. It routes through `setHistoryEnabled`, so turning off with
    /// entries on file still asks first and the switch never lies.
    private func publishAccessory() {
        chrome.publish(
            .toggle(isOn: historyEnabled, help: "Remember transcripts") { new in
                setHistoryEnabled(new)
            }
        )
    }

    private func holdFootnote() -> OtoEmptyFootnote {
        let keys = KeyNames.chips(for: dispatch.configuration.hold.kind)
        return keys.isEmpty
            ? OtoEmptyFootnote(lead: "Dictate anywhere and it appears here.")
            : OtoEmptyFootnote(lead: "Hold", keys: keys, tail: "to dictate.")
    }

    private static let chips: [OtoEmptyChip] = [
        .init(symbol: "text.alignleft", label: "Last \(HistoryStore.maxEntries)", color: .crimson),
        .init(symbol: "calendar", label: "\(HistoryStore.maxAgeDays) days", color: .ocean),
        .init(symbol: "lock", label: "On this Mac", color: .violet),
    ]

    /// History toggle with disable disclosure (retention honesty):
    /// turning off with entries on file asks first — off stops new
    /// saves but never deletes, and the panic-toggle must say so.
    /// Empty store flips directly, no dialog.
    private func cancelTransientTasks() {
        feedbackTask?.cancel()
        feedbackTask = nil
        searchTask?.cancel()
        searchTask = nil
    }

    private func setHistoryEnabled(_ new: Bool) {
        if !new, !history.entries.isEmpty {
            showDisableConfirm = true
            return
        }
        historyEnabled = new
    }

    private func copyEntry(_ entry: HistoryEntry) {
        // Copy is an explicit command: it writes straight through (no
        // overwrite confirm — removed 2026-10-31). History keeps the text.
        ClipboardWrite.text(entry.finalText)
        // The row's own glyph becomes the tick — no status line underneath.
        self.copyFlash.flash(entry.id)
    }

    /// Undo AI edit (E1): restores the raw wording on a cleaned entry.
    private func undoCleanup(_ entry: HistoryEntry) {
        feedbackTask?.cancel()
        feedbackTask = Task {
            await history.undoCleanup(id: entry.id)
            guard !Task.isCancelled else { return }
            self.feedback = "Original wording restored."
            // Nothing else owns this line: let it leave on its own instead of
            // lingering as chrome under the list.
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            if self.feedback == "Original wording restored." { self.feedback = nil }
        }
    }
}
