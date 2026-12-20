//
//  RealTextInsertion.swift
//  Oto
//

import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import os
import Synchronization

/// Hidden A/B seam for keystroke-shape experiments (8b Slice 3): three
/// UserDefaults keys with today-value defaults. Read once at composition
/// (app launch) — the matrix flips values via `defaults write` + relaunch,
/// zero rebuilds. No UI, deliberately: winners graduate to real defaults,
/// losers die with data. Defaults byte-identical to today — the seam
/// itself changes nothing (pinned by test).
struct InsertionExperiment: Sendable, Equatable {
    /// Synthetic event source: private-state (today) vs system-default
    /// (null source, the Hex shape).
    var useDefaultEventSource: Bool
    /// Gap between the Cmd-V sub-events, ns (today 10M; 0 = Hex shape:
    /// back-to-back posts).
    var keyStepNs: UInt64
    /// Transcript linger before clipboard restore, ns (today 100M;
    /// Hex uses 500M for slow readers).
    var restoreDelayNs: UInt64

    nonisolated static let sourceKey = "app.Oto.xpEventSource"
    nonisolated static let keyStepKey = "app.Oto.xpKeyStepNs"
    nonisolated static let restoreDelayKey = "app.Oto.xpRestoreDelayNs"

    nonisolated static func current(defaults: UserDefaults = .standard) -> InsertionExperiment {
        let source = defaults.string(forKey: sourceKey) ?? "private"
        let keyStep = defaults.object(forKey: keyStepKey) as? UInt64
        let restore = defaults.object(forKey: restoreDelayKey) as? UInt64
        return InsertionExperiment(
            useDefaultEventSource: source == "default",
            keyStepNs: keyStep ?? InsertionTimings().keyStep,
            restoreDelayNs: restore ?? InsertionTimings().restoreDelay
        )
    }
}

/// Synthetic keystroke event source. Private-state is today's HID path;
/// system-default (null source) is the Hex shape under test.
enum SyntheticEventSource: Sendable {
    case privateState
    case systemDefault
}

/// Paste timings. Yap-tuned starting values against the same app classes
/// (Chromium async clipboard readers); the device matrix tunes from data,
/// never from guesses.
struct InsertionTimings: Equatable, Sendable {
    /// Clipboard write → Cmd-V breather for the pasteboard server round-trip.
    /// Kept small: the write-verify poll below is the real guard, this only
    /// avoids hammering the server in a tight loop.
    var prePasteDelay: UInt64 = 30_000_000
    /// Budget for the write-verify poll: insertion fails closed rather than
    /// post ahead of an invisible write (how stale content gets pasted).
    var verifyBudget: UInt64 = 300_000_000
    var verifyPoll: UInt64 = 5_000_000
    /// Transcript linger before the old clipboard is restored for unverifiable
    /// async readers (Chromium/Electron/web editors). 500 ms matches Hex's
    /// battle-tested window so slow pasteboard readers never paste stale data.
    /// Native apps whose `AXNumberOfCharacters` grows still restore immediately.
    var restoreDelay: UInt64 = 500_000_000
    /// Cap for the held-modifier drain (our default trigger IS a modifier).
    var modifierTimeout: UInt64 = 600_000_000
    var modifierPoll: UInt64 = 15_000_000
    /// Target reactivation settle before the keystroke. Serves as the FLOOR
    /// of the readiness wait (see `readyBudget`), not as a blind sleep.
    var reactivateSettle: UInt64 = 120_000_000
    /// Readiness wait ceiling: keep checking "is the target frontmost" up to
    /// here, then post anyway. Advisory only — the pre-post frontmost guard
    /// owns refusal, so expiry must never strand a session.
    var readyBudget: UInt64 = 400_000_000
    var readyPoll: UInt64 = 15_000_000
    /// Post-paste delivery verification: base budget, growth per KB of text
    /// (bigger pastes render slower), hard ceiling, poll interval.
    var deliveryBudget: UInt64 = 500_000_000
    var deliveryPerKB: UInt64 = 15_000_000
    var deliveryBudgetCap: UInt64 = 1_500_000_000
    var deliveryPoll: UInt64 = 5_000_000
    /// Gap between the four Cmd-V sub-events.
    var keyStep: UInt64 = 5_000_000
}

/// The live edge, injected so tests script every gate without hardware.
/// Production uses `.live`; tests use fakes + a scratch pasteboard.
struct InsertionEvents: Sendable {
    var isTrusted: @Sendable () -> Bool
    /// Whether the OS will deliver a synthetic keystroke at all
    /// (`CGPreflightPostEventAccess`). Distinct from Accessibility: a grant
    /// can read AX while posting stays blocked, and a dropped post used to
    /// be reported as success. Defaulted for tests and fakes that script the
    /// other gates.
    var postingAuthorized: @Sendable () -> Bool = { true }
    var reactivate: @Sendable (pid_t) -> Bool
    var currentModifiers: @Sendable () -> NSEvent.ModifierFlags
    /// Advisory focus read, used ONCE pre-post as a race guard (no retries,
    /// no activation loop — those failed as policy, not timing). Never gates
    /// the common path on its own; see `insert()`.
    var frontmostPID: @Sendable () -> pid_t?
    /// Bundle ID of the currently frontmost app (used by `retryPostToFrontmost`
    /// to check caret-opacity without bypassing injected test seams).
    var frontmostBundleID: @Sendable () -> String? = { nil }
    /// Whether Oto itself owns focus (menu/Settings open). Disambiguates the
    /// fail-closed reasons: "close Oto UI + Retry" vs "switch back + Retry".
    var otoFrontmost: @Sendable () -> Bool
    /// THE delivery route: full 4-event Cmd-V into the HID tap (where hardware
    /// events enter — the device-proven path). Addressed `postToPid` delivery
    /// was tried and reverted: it drives no paste in any tested app (§9).
    /// Returns false when no event could be created (nil source/event) so
    /// callers fail closed instead of claiming a post that never existed.
    var postPaste: @Sendable () async -> Bool
    /// Selection-grab route for `SelectionGrabber`: full 4-event Cmd-C
    /// through the same tap. Same fail-closed contract as `postPaste`.
    var postCopy: @Sendable () async -> Bool
    /// Undo route for `replaceLast`: full 4-event Cmd-Z through the same tap.
    /// Same fail-closed contract as `postPaste`. The caller guarantees the
    /// strict window (seconds after its own paste, zero intervening input).
    var postUndo: @Sendable () async -> Bool
    /// Optional Unicode burst typing route (borrowed from Hex): used when a
    /// target app dynamically matches Chromium 155–156 (whose pasteboard
    /// observer races synthetic Cmd-V) so dictation still lands without
    /// hardcoding browser bundle IDs. Nil on scripted test fakes unless wired.
    var typeText: (@Sendable (String) async -> Bool)? = nil
    /// Resolves whether `pid` requires direct Unicode typing instead of
    /// clipboard paste (default false in scripted tests; `.live` inspects the
    /// running bundle's embedded Chromium framework dynamically).
    var prefersDirectTyping: @Sendable (pid_t) -> Bool = { _ in false }
    /// Character immediately before the focused field's insertion point, for
    /// Hex-style Smart Spacing. Default nil in scripted tests; `.live` uses
    /// `caretContext` below to get both prefix and suffix in one AX lookup.
    var charBeforeCaret: @Sendable (pid_t) -> Character? = { _ in nil }
    /// Surrounding caret context (`prefix` before caret + `suffix` after caret)
    /// for Smart Spacing + cursor-aware mid-sentence insertion. Nil in legacy
    /// scripted tests so `charBeforeCaret` mocks continue to work identically.
    var caretContext: (@Sendable (pid_t) -> CaretContext?)? = nil
    /// Bounded async caret context read accepting an optional `CaretElementSeed`
    /// captured during `LiveFocusCheck` (saves redundant AX IPCs while keeping
    /// a ~200 ms `ClaimGate` timeout). Default nil so scripted test fakes keep
    /// using `caretContext` / `charBeforeCaret` unchanged.
    var caretContextSeeded: (@Sendable (pid_t, CaretElementSeed?) async -> CaretContext?)? = nil
    var sleep: @Sendable (UInt64) async -> Void

    static var live: InsertionEvents {
        InsertionEvents(
            isTrusted: { AXIsProcessTrusted() },
            postingAuthorized: { CGPreflightPostEventAccess() },
            reactivate: { pid in
                guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
                guard !app.isActive else { return true }
                return app.activate()
            },
            currentModifiers: {
                Self.modifierFlags(from: CGEventSource.flagsState(.combinedSessionState))
            },
            frontmostPID: { NSWorkspace.shared.frontmostApplication?.processIdentifier },
            frontmostBundleID: { NSWorkspace.shared.frontmostApplication?.bundleIdentifier },
            otoFrontmost: {
                NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                    == Bundle.main.bundleIdentifier
            },
            postPaste: { await Self.postFullCommandV(key: PasteKeycodeResolver.keyCode(for: "v")) },
            postCopy: { await Self.postFullCommandV(key: PasteKeycodeResolver.keyCode(for: "c")) },
            postUndo: { await Self.postFullCommandV(key: PasteKeycodeResolver.keyCode(for: "z")) },
            // Off-main: a long burst posts hundreds of CGEvents; keep the
            // runloop free while the awaited detached task still orders
            // completion before the caller proceeds.
            typeText: { text in
                await Task.detached(priority: .userInitiated) {
                    DirectTextTyping.postBurst(text)
                }.value
            },
            prefersDirectTyping: { pid in ChromiumRaceDetector.shouldTypeInsteadOfPaste(pid: pid) },
            charBeforeCaret: { pid in
                guard SmartSpacing.isEnabled() else { return nil }
                return SmartSpacing.charBeforeCaret(pid: pid)
            },
            caretContext: { pid in
                guard SmartSpacing.isEnabled() else { return nil }
                return SmartSpacing.caretContext(pid: pid)
            },
            caretContextSeeded: { pid, seed in
                guard SmartSpacing.isEnabled() else { return nil }
                return await SmartSpacing.caretContextAsync(pid: pid, seed: seed)
            },
            sleep: { try? await Task.sleep(nanoseconds: $0) }
        )
    }

    /// Converts live WindowServer modifier state (`CGEventSource.flagsState`)
    /// into `NSEvent.ModifierFlags` so held-modifier draining sees real
    /// hardware state even when Oto is not the active app.
    nonisolated static func modifierFlags(from cgFlags: CGEventFlags) -> NSEvent.ModifierFlags {
        var result: NSEvent.ModifierFlags = []
        if cgFlags.contains(.maskCommand) { result.insert(.command) }
        if cgFlags.contains(.maskShift) { result.insert(.shift) }
        if cgFlags.contains(.maskAlternate) { result.insert(.option) }
        if cgFlags.contains(.maskControl) { result.insert(.control) }
        if cgFlags.contains(.maskSecondaryFn) { result.insert(.function) }
        return result
    }

    /// Full Command-letter as four events (Command `.flagsChanged` down, key
    /// down/up, Command `.flagsChanged` up) on a private source. V by default;
    /// Z powers the guarded undo step of `replaceLast`. A lone letter with
    /// `.maskCommand` works natively, but Chromium rebuilds modifier state from
    /// the raw stream and needs genuine Command flag transitions or the paste
    /// silently does nothing. If cancelled mid-sequence after Command down, any
    /// remaining letter press is skipped and Command up is still posted so
    /// Command can never stick.
    /// Every event carries the Oto synthetic marker (`kCGEventSourceUserData`)
    /// so device trails and the HID tap distinguish Oto keystrokes from hardware.
    nonisolated static let syntheticMarker: Int64 = 0x4F54_4F // "OTO"
    nonisolated static func postFullCommandV(
        key: CGKeyCode = CGKeyCode(kVK_ANSI_V),
        step: UInt64 = 10_000_000,
        source: SyntheticEventSource = .privateState
    ) async -> Bool {
        let eventSource: CGEventSource?
        switch source {
        case .privateState:
            guard let created = CGEventSource(stateID: .privateState) else { return false }
            eventSource = created
        case .systemDefault:
            eventSource = nil
        }
        eventSource?.setLocalEventsFilterDuringSuppressionState(
            [.permitLocalMouseEvents, .permitSystemDefinedEvents],
            state: .eventSuppressionStateSuppressionInterval
        )
        let commandFlags = CGEventFlags(
            rawValue: CGEventFlags.maskCommand.rawValue | 0x0000_0008
        )
        let commandKey = CGKeyCode(kVK_Command)
        let vKey = key

        func postModifier(flags: CGEventFlags) -> Bool {
            guard let event = CGEvent(
                keyboardEventSource: eventSource, virtualKey: commandKey, keyDown: false
            ) else {
                return false
            }
            event.type = .flagsChanged
            event.flags = flags
            event.setIntegerValueField(.eventSourceUserData, value: Self.syntheticMarker)
            event.post(tap: .cghidEventTap)
            return true
        }

        func postKey(_ keyCode: CGKeyCode, down: Bool, flags: CGEventFlags) -> Bool {
            guard let event = CGEvent(
                keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: down
            ) else {
                return false
            }
            event.flags = flags
            event.setIntegerValueField(.eventSourceUserData, value: Self.syntheticMarker)
            event.post(tap: .cghidEventTap)
            return true
        }

        guard postModifier(flags: commandFlags) else { return false }
        var posted = true
        var keyPressed = false
        do {
            if step > 0 { try await Task.sleep(nanoseconds: step) }
            try Task.checkCancellation()
            if postKey(vKey, down: true, flags: commandFlags) {
                keyPressed = true
            } else {
                posted = false
            }
            if step > 0 { try await Task.sleep(nanoseconds: step) }
            if !postKey(vKey, down: false, flags: commandFlags) { posted = false }
            keyPressed = false
            if step > 0 { try await Task.sleep(nanoseconds: step) }
        } catch {
            if keyPressed {
                _ = postKey(vKey, down: false, flags: commandFlags)
            }
            _ = postModifier(flags: [])
            return false
        }
        if !postModifier(flags: []) { posted = false }
        return posted
    }
}

/// Pure gate ordering: trust → paste. Unit-tested without hardware; the
/// live edge is proven by the device matrix only. Secure input is
/// deliberately NOT a gate: the OS delivers synthetic paste while it is
/// held (Hex posts unconditionally and lands; password managers fill
/// under it daily), so refusing on the global flag only strands sessions
/// whose target is nowhere near the holder. Secure password FIELDS still
/// refuse one layer down, via the focus check's `.secureField` verdict
/// (subrole-gated, pre-clipboard, transcript kept).
enum InsertionDecision: Equatable, Sendable {
    // Explicit: compared in decision tests from any domain (Swift 6).
    nonisolated static func == (lhs: InsertionDecision, rhs: InsertionDecision) -> Bool {
        switch (lhs, rhs) {
        case (.proceed, .proceed),
            (.refuseUntrusted, .refuseUntrusted),
            (.refusePostingBlocked, .refusePostingBlocked):
            return true
        default:
            return false
        }
    }

    case proceed
    case refuseUntrusted
    /// Accessibility may be granted while the WindowServer still refuses to
    /// deliver synthetic events. Posting then is a silent no-op, so it is
    /// refused here instead of reported as an insert.
    case refusePostingBlocked

    nonisolated static func next(
        isTrusted: Bool, postingAuthorized: Bool = true
    ) -> InsertionDecision {
        if !isTrusted { return .refuseUntrusted }
        if !postingAuthorized { return .refusePostingBlocked }
        return .proceed
    }

    nonisolated static func shouldRestore(
        wroteChangeCount: Int, wroteMarker: String,
        currentChangeCount: Int, currentMarker: String?
    ) -> Bool {
        currentChangeCount == wroteChangeCount && currentMarker == wroteMarker
    }
}

/// Real insertion (Phase 4). Gated clipboard + HID Cmd-V with guarded
/// restore; every failure keeps the transcript recoverable and the clipboard
/// untouched. No System Events route (no Automation permission, per plan);
/// no AX value-set writing (whole-value replace risk); no addressed
/// `postToPid` delivery (tried §9, drives no paste anywhere). The terminal
/// `.inserted` means "posted", never "proven" — delivery is unverifiable.
@MainActor
final class RealTextInsertion: TextInserting {
    private let events: InsertionEvents
    private let timings: InsertionTimings
    private let pasteboard: NSPasteboard
    /// Void-paste guard (catcher fix): read-only editable-focus check,
    /// injected so tests script verdicts without AX. Defaults live.
    private let focusCheck: any FocusChecking
    /// Post-paste delivery check (v7): proves the caret moved where the app
    /// publishes the required text attributes; `.unverifiable` elsewhere.
    private let deliveryCheck: any DeliveryChecking
    /// Insertion trail: gates, reactivate attempts, restores. Pids and bundle
    /// IDs only — transcript text is never logged.
    private let log = Logger(subsystem: "app.Oto", category: "insertion")
    /// Shared clipboard-restore coordinator (also shared with `LiveSelectionGrabber`
    /// in production) so overlapping dictation/transform operations preserve the
    /// user's true original clipboard.
    private let clipboardOwner: SharedClipboardOwner
    /// Exact post-SmartSpacing text from the latest successful `.inserted` call.
    private var lastFormattedInsertedText: String?

    init(
        events: InsertionEvents = .live,
        timings: InsertionTimings = InsertionTimings(),
        pasteboard: NSPasteboard = .general,
        focusCheck: any FocusChecking = LiveFocusCheck(),
        deliveryCheck: any DeliveryChecking = LiveDeliveryCheck(),
        clipboardOwner: SharedClipboardOwner = SharedClipboardOwner()
    ) {
        self.events = events
        self.timings = timings
        self.pasteboard = pasteboard
        self.focusCheck = focusCheck
        self.deliveryCheck = deliveryCheck
        self.clipboardOwner = clipboardOwner
    }

    /// Minimum restore floor (50 ms) when delivery reported `.landed` via caret
    /// movement alone without positive `AXNumberOfCharacters` growth.
    nonisolated static let caretOnlyRestoreFloorNs: UInt64 = 50_000_000

    func insert(_ text: String, into target: TargetApplication) async -> InsertionResult {
        await insert(text, into: target, locale: nil, isSnippet: false)
    }

    func insert(_ text: String, into target: TargetApplication, locale: Locale?) async -> InsertionResult {
        await insert(text, into: target, locale: locale, isSnippet: false)
    }

    func lastInsertedText() async -> String? {
        lastFormattedInsertedText
    }

    func insert(
        _ text: String,
        into target: TargetApplication,
        locale: Locale?,
        isSnippet: Bool
    ) async -> InsertionResult {
        await insert(text, into: target, locale: locale, isSnippet: isSnippet, isCancelled: { false })
    }

    func insert(
        _ text: String,
        into target: TargetApplication,
        locale: Locale?,
        isSnippet: Bool,
        isCancelled: @escaping @Sendable () -> Bool
    ) async -> InsertionResult {
        if isCancelled() {
            log.info("cancelled: aborting insert before pre-post gates")
            return .recoverableFailure(reason: "Cancelled")
        }
        // Same gates, same tail, same words as always — now shared so
        // replaceLast cannot drift from the proven policy. Covered by the
        // unchanged 02 recovery table.
        switch await readyPID(into: target, context: .insert) {
        case .refused(let result):
            return result
        case .ready(let pid, let caretSeed):
            if isCancelled() {
                log.info("cancelled: aborting insert after focus gate")
                return .recoverableFailure(reason: "Cancelled")
            }
            let caretOpaque = CaretOpaqueApps.isOpaque(target.bundleIdentifier)
            let formatted: String
            if caretOpaque {
                formatted = text
            } else if let seededProvider = events.caretContextSeeded {
                let context = await seededProvider(pid, caretSeed)
                formatted = SmartSpacing.apply(
                    to: text,
                    context: context,
                    locale: locale,
                    preserveCaseAndPunctuation: isSnippet
                )
            } else if let contextProvider = events.caretContext {
                let context = await SmartSpacing.caretContextAsync(provider: contextProvider, pid: pid)
                formatted = SmartSpacing.apply(
                    to: text,
                    context: context,
                    locale: locale,
                    preserveCaseAndPunctuation: isSnippet
                )
            } else {
                let provider = events.charBeforeCaret
                let previous = await Task.detached(priority: .userInitiated) {
                    provider(pid)
                }.value
                formatted = SmartSpacing.apply(
                    to: text,
                    characterBeforeCaret: previous
                )
            }
            if isCancelled() {
                log.info("cancelled: aborting insert before delivery")
                return .recoverableFailure(reason: "Cancelled")
            }
            if let direct = await postDirectIfPreferred(
                formatted, pid: pid, context: .insert, isCancelled: isCancelled
            ) {
                if case .inserted = direct { lastFormattedInsertedText = formatted }
                return direct
            }
            let result = await placeOrDirectType(
                formatted,
                pid: pid,
                context: .insert,
                caretOpaque: caretOpaque,
                isCancelled: isCancelled
            )
            if case .inserted = result { lastFormattedInsertedText = formatted }
            return result
        }
    }

    /// Guarded undo-last-paste + insert replacement (swap/undo flows). Gates,
    /// tail, and restore discipline are the shared `insert` machinery; only
    /// the undo step and the failure words are new. The undo is
    /// unverifiable by nature — the caller owns the strict window (seconds
    /// after its own paste, zero intervening input) that makes the undo top
    /// near-certainly ours.
    func replaceLast(_ text: String, into target: TargetApplication) async -> InsertionResult {
        switch await readyPID(into: target, context: .replace) {
        case .refused(let result):
            return result
        case .ready(let pid, _):
            guard events.frontmostPID() == pid else {
                log.error("replace: focus left target \(pid, privacy: .public) before undo, failing closed")
                return .recoverableFailure(reason: focusFailureReason(switchedReason:
                    "The target app lost focus just before replacing. Nothing was changed — the original text stands."
                ))
            }
            PasteKeycodeResolver.warmLayoutCacheOnMainThread()
            guard await events.postUndo() else {
                log.error("replace: no undo keystroke created, clipboard untouched")
                return .recoverableFailure(reason:
                    "The replacement could not be applied. Nothing was changed — the original text stands."
                )
            }
            await events.sleep(timings.reactivateSettle)
            if let direct = await postDirectIfPreferred(text, pid: pid, context: .replace, isCancelled: { false }) {
                return direct
            }
            return await placeOrDirectType(
                text,
                pid: pid,
                context: .replace,
                caretOpaque: CaretOpaqueApps.isOpaque(target.bundleIdentifier),
                isCancelled: { false }
            )
        }
    }
    /// Plain selection replacement (E2 transforms): the caller's selection
    /// is still selected, so a guarded paste overwrites exactly it. Gates,
    /// tail, and restore discipline are the shared `insert` machinery; only
    /// the failure words are selection-honest. No undo step (unlike
    /// `replaceLast`) — native Cmd+Z in the target app is the undo path.
    func replaceSelection(_ text: String, into target: TargetApplication) async -> InsertionResult {
        switch await readyPID(into: target, context: .replaceSelection) {
        case .refused(let result):
            return result
        case .ready(let pid, _):
            if let direct = await postDirectIfPreferred(text, pid: pid, context: .replaceSelection, isCancelled: { false }) {
                return direct
            }
            return await placeOrDirectType(
                text,
                pid: pid,
                context: .replaceSelection,
                caretOpaque: CaretOpaqueApps.isOpaque(target.bundleIdentifier),
                isCancelled: { false }
            )
        }
    }

    /// Captures the original clipboard and refuses to overwrite it when
    /// `wasTruncatedOrSkipped` (>20 MB or promised files): tries direct
    /// Unicode typing first, and fails closed without calling
    /// `placeOnClipboard` / `clearContents()` if direct typing is unavailable
    /// or fails.
    private func placeOrDirectType(
        _ text: String,
        pid: pid_t,
        context: PostContext,
        caretOpaque: Bool,
        isCancelled: @escaping @Sendable () -> Bool
    ) async -> InsertionResult {
        let saved = captureOriginalClipboard()
        if isCancelled() {
            log.info("cancelled: aborting before clipboard write")
            return .recoverableFailure(reason: "Cancelled")
        }
        if saved.wasTruncatedOrSkipped {
            if let direct = await postDirectUnconditionally(
                text, pid: pid, context: context, isCancelled: isCancelled
            ) {
                return direct
            }
            log.error("clipboard truncated/skipped and direct typing unavailable; failing closed without touching clipboard")
            return .recoverableFailure(reason: truncatedClipboardReason(context))
        }
        if isCancelled() {
            log.info("cancelled: aborting before placeOnClipboard")
            return .recoverableFailure(reason: "Cancelled")
        }
        let receipt = placeOnClipboard(text)
        return await postPlacedText(
            text, pid: pid, saved: saved, receipt: receipt, context: context,
            caretOpaque: caretOpaque, isCancelled: isCancelled
        )
    }

    /// Direct Unicode burst typing path (borrowed from Hex): bypasses clipboard
    /// paste for targets dynamically detected as Chromium 155–156 (where
    /// synthetic Cmd+V races Chromium's pasteboard change notification).
    /// Runs the same frontmost + trust + posting-authorized guards as clipboard
    /// paste, never touches the clipboard.
    private func postDirectIfPreferred(
        _ text: String,
        pid: pid_t,
        context: PostContext,
        isCancelled: @escaping @Sendable () -> Bool
    ) async -> InsertionResult? {
        guard events.typeText != nil else { return nil }
        let check = events.prefersDirectTyping
        let prefersDirect = await Task.detached(priority: .userInitiated) {
            check(pid)
        }.value
        guard prefersDirect else { return nil }
        return await postDirectUnconditionally(text, pid: pid, context: context, isCancelled: isCancelled)
    }

    private func postDirectUnconditionally(
        _ text: String,
        pid: pid_t,
        context: PostContext,
        isCancelled: @escaping @Sendable () -> Bool
    ) async -> InsertionResult? {
        guard let typeText = events.typeText else {
            return nil
        }
        if isCancelled() {
            log.info("cancelled: aborting before direct Unicode burst")
            return .recoverableFailure(reason: "Cancelled")
        }
        guard events.frontmostPID() == pid else {
            log.error("race: focus left target \(pid, privacy: .public) pre-type, failing closed")
            switch context {
            case .insert:
                return .recoverableFailure(reason: focusFailureReason(switchedReason:
                    "The target app lost focus just before pasting. Nothing was pasted — the transcript is kept for recovery."
                ))
            case .replace:
                return .recoverableFailure(reason: focusFailureReason(switchedReason:
                    "The target app lost focus just before pasting. The previous paste may have been undone — switch back and press ⌘⇧Z, or use Retry paste."
                ))
            case .replaceSelection:
                return .recoverableFailure(reason: focusFailureReason(switchedReason:
                    "The target app lost focus just before pasting. The replacement was not pasted — your text stands as it was."
                ))
            }
        }
        guard events.isTrusted() else {
            return .recoverableFailure(reason:
                "Accessibility permission is required to insert text. Nothing was pasted — the transcript is kept for recovery."
            )
        }
        guard events.postingAuthorized() else {
            return .recoverableFailure(reason: postingBlockedReason(context, undoAlreadyRan: context == .replace))
        }
        if isCancelled() {
            log.info("cancelled: aborting right before postBurst")
            return .recoverableFailure(reason: "Cancelled")
        }
        guard await typeText(text) else {
            log.error("direct-type: failed to create unicode keystrokes for target \(pid, privacy: .public)")
            return .recoverableFailure(reason:
                "The keystroke could not be posted. Nothing was pasted — the transcript is kept for recovery."
            )
        }
        log.info("posted direct Unicode burst for target \(pid, privacy: .public) chars=\(text.count, privacy: .public)")
        return .inserted
    }
    /// Post context: identical posting policy, but failure words must be
    /// honest about what already happened. A failed insert pasted nothing;
    /// a failed replace may already have undone the original.
    private enum PostContext {
        case insert
        case replace
        case replaceSelection
    }

    /// Outcome of the shared pre-post gates.
    private enum PostReady {
        case ready(pid: pid_t, caretSeed: CaretElementSeed?)
        case refused(InsertionResult)
    }

    /// Shared pre-post gates (trust → pid → reactivate → settle → modifiers
    /// → focus). Identical policy for insert and replace; only the failure
    /// words differ per context. Clipboard untouched on every refusal.
    private func readyPID(into target: TargetApplication, context: PostContext) async -> PostReady {
        switch InsertionDecision.next(
            isTrusted: events.isTrusted(),
            postingAuthorized: events.postingAuthorized()
        ) {
        case .refuseUntrusted:
            switch context {
            case .insert:
                log.info("refused: accessibility untrusted, clipboard untouched")
                return .refused(.recoverableFailure(reason:
                    "Accessibility permission is required to insert text. Nothing was pasted — the transcript is kept for recovery."
                ))
            case .replace:
                log.info("replace refused: accessibility untrusted, clipboard untouched")
                return .refused(.recoverableFailure(reason:
                    "Accessibility permission is required to replace text. Nothing was changed — the original text stands."
                ))
            case .replaceSelection:
                log.info("replaceSelection refused: accessibility untrusted, clipboard untouched")
                return .refused(.recoverableFailure(reason:
                    "Accessibility permission is required to replace the selection. Nothing was changed — your text stands as it was."
                ))
            }
        case .refusePostingBlocked:
            log.info("refused: synthetic posting blocked, clipboard untouched")
            return .refused(.recoverableFailure(reason: postingBlockedReason(context)))
        case .proceed:
            break
        }

        guard let pid = target.processIdentifier else {
            switch context {
            case .insert:
                log.error("refused: no pid on target, clipboard untouched")
                return .refused(.recoverableFailure(reason:
                    "No target app was captured. Nothing was pasted — the transcript is kept for recovery."
                ))
            case .replace:
                log.error("replace refused: no pid on target, clipboard untouched")
                return .refused(.recoverableFailure(reason:
                    "No target app was captured. Nothing was changed — the original text stands."
                ))
            case .replaceSelection:
                log.error("replaceSelection refused: no pid on target, clipboard untouched")
                return .refused(.recoverableFailure(reason:
                    "No target app was captured. Nothing was changed — your text stands as it was."
                ))
            }
        }

        let alreadyFrontmost = events.frontmostPID() == pid
        let accepted = events.reactivate(pid)
        log.info("reactivate: target \(pid, privacy: .public) activate=\(accepted, privacy: .public) alreadyFrontmost=\(alreadyFrontmost, privacy: .public)")
        guard accepted else {
            switch context {
            case .insert:
                return .refused(.recoverableFailure(reason: focusFailureReason(switchedReason:
                    "The target app is no longer in front. Nothing was pasted — switch back and use Retry paste, or copy the kept transcript."
                )))
            case .replace:
                return .refused(.recoverableFailure(reason: focusFailureReason(switchedReason:
                    "The target app is no longer in front. Nothing was changed — the original text stands."
                )))
            case .replaceSelection:
                return .refused(.recoverableFailure(reason: focusFailureReason(switchedReason:
                    "The target app is no longer in front. Nothing was changed — your text stands as it was."
                )))
            }
        }
        await waitForReadiness(pid: pid, alreadyFrontmost: alreadyFrontmost)
        await waitForModifiersToClear()

        let focusResult = await focusCheck.editableFocusWithCaretSeed(for: pid)
        switch focusResult.verdict {
        case .editable, .unknown:
            break
        case .noField:
            log.info("diverted: no editable focus in target \(pid, privacy: .public), clipboard untouched")
            return .refused(.noEditableField)
        case .secureField:
            switch context {
            case .insert:
                log.info("refused: secure password field in target \(pid, privacy: .public), clipboard untouched")
                return .refused(.recoverableFailure(reason:
                    "The focused field is a secure password field. Nothing was pasted — the transcript is kept; copy and paste it manually if you intend it there."
                ))
            case .replace:
                log.info("replace refused: secure password field in target \(pid, privacy: .public), clipboard untouched")
                return .refused(.recoverableFailure(reason:
                    "The focused field is a secure password field. Nothing was changed — the original text stands."
                ))
            case .replaceSelection:
                log.info("replaceSelection refused: secure password field in target \(pid, privacy: .public), clipboard untouched")
                return .refused(.recoverableFailure(reason:
                    "The focused field is a secure password field. Nothing was changed — your text stands as it was."
                ))
            }
        }
        return .ready(pid: pid, caretSeed: focusResult.caretSeed)
    }

    /// Shared post tail: pre-paste breather → write-verify → single-read
    /// race guard → trust re-gate → post → guarded restore. `insert()` takes
    /// the identical path it always did (same order, same words); only the
    /// failure copy differs per context.
    private func postPlacedText(
        _ text: String, pid: pid_t,
        saved: PasteboardSnapshot.CaptureResult,
        receipt: PasteboardReceipt, context: PostContext,
        caretOpaque: Bool,
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) async -> InsertionResult {
        // One poll tick only: waitForClipboard below polls visibility with a
        // 300 ms budget — the old blind 30 ms pre-sleep was pure latency
        // whenever the write landed instantly (the common case).
        await events.sleep(min(timings.prePasteDelay, timings.verifyPoll))

        if isCancelled() {
            log.info("cancelled: restoring clipboard before verify")
            restoreIfStillOwned(saved: saved, receipt: receipt)
            return .recoverableFailure(reason: "Cancelled")
        }

        guard await waitForClipboard(text: text, marker: receipt.marker) else {
            log.error("verify: clipboard write never visible, failing closed")
            restoreIfStillOwned(saved: saved, receipt: receipt)
            switch context {
            case .insert:
                return .recoverableFailure(reason:
                    "The clipboard was unavailable. Nothing was pasted — the transcript is kept for recovery."
                )
            case .replace:
                return .recoverableFailure(reason:
                    "The clipboard was unavailable. The previous paste may have been undone — press ⌘⇧Z to restore it, or use Retry paste."
                )
            case .replaceSelection:
                return .recoverableFailure(reason:
                    "The clipboard was unavailable. The replacement was not pasted — your text stands as it was."
                )
            }
        }

        if isCancelled() {
            log.info("cancelled: restoring clipboard after verify")
            restoreIfStillOwned(saved: saved, receipt: receipt)
            return .recoverableFailure(reason: "Cancelled")
        }

        guard events.frontmostPID() == pid else {
            log.error("race: focus left target \(pid, privacy: .public) pre-post, failing closed")
            restoreIfStillOwned(saved: saved, receipt: receipt)
            switch context {
            case .insert:
                return .recoverableFailure(reason: focusFailureReason(switchedReason:
                    "The target app lost focus just before pasting. Nothing was pasted — the transcript is kept for recovery."
                ))
            case .replace:
                return .recoverableFailure(reason: focusFailureReason(switchedReason:
                    "The target app lost focus just before pasting. The previous paste may have been undone — switch back and press ⌘⇧Z, or use Retry paste."
                ))
            case .replaceSelection:
                return .recoverableFailure(reason: focusFailureReason(switchedReason:
                    "The target app lost focus just before pasting. The replacement was not pasted — your text stands as it was."
                ))
            }
        }

        guard events.isTrusted() else {
            log.info("refused: accessibility revoked pre-post, clipboard restored")
            restoreIfStillOwned(saved: saved, receipt: receipt)
            switch context {
            case .insert:
                return .recoverableFailure(reason:
                    "Accessibility permission is required to insert text. Nothing was pasted — the transcript is kept for recovery."
                )
            case .replace:
                return .recoverableFailure(reason:
                    "Accessibility permission is required to replace text. The previous paste may have been undone — press ⌘⇧Z to restore it, or use Retry paste."
                )
            case .replaceSelection:
                return .recoverableFailure(reason:
                    "Accessibility permission is required to replace the selection. The replacement was not pasted — your text stands as it was."
                )
            }
        }

        // The OS's own answer to "will this post reach the tap". Checked
        // here as well as pre-flight: a grant can be revoked mid-session,
        // and a dropped post must never be reported as an insert.
        guard events.postingAuthorized() else {
            log.info("refused: synthetic posting blocked pre-post, clipboard restored")
            restoreIfStillOwned(saved: saved, receipt: receipt)
            return .recoverableFailure(reason: postingBlockedReason(context, undoAlreadyRan: context == .replace))
        }

        // Capture the caret BEFORE posting (off MainActor with a hard timeout):
        // the probe re-reads this same element afterwards, so a change cannot
        // be another field's caret. A caret-opaque terminal/IDE is skipped
        // outright so stale samples never manufacture a false failure.
        let probe: DeliveryProbe = caretOpaque
            ? .unavailable
            : await deliveryCheck.probeAsync(for: pid)

        // Re-verify frontmost after async AX probe (up to 300ms) so focus
        // loss during probing never posts Cmd+V into a different app.
        guard events.frontmostPID() == pid else {
            log.error("race: focus left target \(pid, privacy: .public) during delivery probe, failing closed")
            restoreIfStillOwned(saved: saved, receipt: receipt)
            switch context {
            case .insert:
                return .recoverableFailure(reason: focusFailureReason(switchedReason:
                    "The target app lost focus just before pasting. Nothing was pasted — the transcript is kept for recovery."
                ))
            case .replace:
                return .recoverableFailure(reason: focusFailureReason(switchedReason:
                    "The target app lost focus just before pasting. The previous paste may have been undone — switch back and press ⌘⇧Z, or use Retry paste."
                ))
            case .replaceSelection:
                return .recoverableFailure(reason: focusFailureReason(switchedReason:
                    "The target app lost focus just before pasting. The replacement was not pasted — your text stands as it was."
                ))
            }
        }

        if isCancelled() {
            log.info("cancelled: restoring clipboard before postPaste")
            restoreIfStillOwned(saved: saved, receipt: receipt)
            return .recoverableFailure(reason: "Cancelled")
        }

        PasteKeycodeResolver.warmLayoutCacheOnMainThread()
        guard await events.postPaste() else {
            log.error("post: no keystroke created, failing closed")
            restoreIfStillOwned(saved: saved, receipt: receipt)
            switch context {
            case .insert:
                return .recoverableFailure(reason:
                    "The keystroke could not be posted. Nothing was pasted — the transcript is kept for recovery."
                )
            case .replace:
                return .recoverableFailure(reason:
                    "The keystroke could not be posted. The previous paste may have been undone — press ⌘⇧Z to restore it, or use Retry paste."
                )
            case .replaceSelection:
                return .recoverableFailure(reason:
                    "The keystroke could not be posted. The replacement was not pasted — your text stands as it was."
                )
            }
        }
        log.info("posted HID Cmd-V for target \(pid, privacy: .public)")

        let budget = DeliveryVerification.budget(
            base: timings.deliveryBudget,
            perKB: timings.deliveryPerKB,
            cap: timings.deliveryBudgetCap,
            utf8Count: text.utf8.count
        )
        let (delivery, elapsedMs) = await verifyDelivery(probe, budget: budget)
        log.info("delivery=\(String(describing: delivery.outcome), privacy: .public) grew=\(delivery.characterCountGrew, privacy: .public) elapsed=\(elapsedMs, privacy: .public)ms chars=\(text.count, privacy: .public) caretOpaque=\(caretOpaque, privacy: .public)")

        // Restore follows the evidence: positive character-count growth proves
        // the app already consumed the paste (restore immediately); caret-only
        // movement keeps a short 50ms restore floor so async readers finish;
        // anything else keeps the configured grace.
        if delivery.outcome == .landed, delivery.characterCountGrew {
            restoreNow(saved: saved, receipt: receipt)
        } else if delivery.outcome == .landed {
            // Caret-only landing: the 50 ms floor covers async readers
            // without holding the user's clipboard hostage for the full grace.
            scheduleRestore(saved: saved, receipt: receipt, delay: Self.caretOnlyRestoreFloorNs)
        } else {
            scheduleRestore(saved: saved, receipt: receipt)
        }

        // Only positive proof of "nothing moved" fails the session. An
        // unverifiable app (web editor) keeps the pre-v7 behaviour, because
        // a catcher over text that is already in the document is the exact
        // failure v6 removed.
        if delivery.outcome == .notLanded {
            return .recoverableFailure(reason: notDeliveredReason(context))
        }
        return .inserted
    }

    /// User-driven recovery post (production menu until the Flow Bar). FOCUS
    /// gates are deliberately absent: the person switched back to the target
    /// app themselves and pressed the button — they are the check. Trust
    /// is NOT waivable (a physical precondition for posting, not a policy
    /// judgment): without it the keystroke never exists while the caller
    /// reports success. Clipboard discipline + write-verify + guarded
    /// restore are kept. Returns true when the keystroke was posted
    /// (delivery itself remains unverified, as always).
    /// Retry outcome, per cause — the menu names the failure instead of
    /// bundling causes (Phase 12: honesty over brevity).
    enum RetryOutcome: Equatable, Sendable {
        case posted
        case refusedNoAccessibility
        case refusedPostingBlocked
        case refusedOtoFrontmost
        /// Focus left the app that was frontmost when the retry began
        /// (the user switched apps mid-probe) — distinct from Oto itself
        /// being frontmost so the recovery UI can name the right cause.
        case focusChanged
        case clipboardUnavailable
        case pasteFailed
        /// The post was delivered but the caret proved nothing moved.
        case notDelivered

        nonisolated static func == (lhs: RetryOutcome, rhs: RetryOutcome) -> Bool {
            switch (lhs, rhs) {
            case (.posted, .posted), (.refusedNoAccessibility, .refusedNoAccessibility),
                 (.refusedPostingBlocked, .refusedPostingBlocked),
                 (.refusedOtoFrontmost, .refusedOtoFrontmost),
                 (.focusChanged, .focusChanged),
                 (.clipboardUnavailable, .clipboardUnavailable), (.pasteFailed, .pasteFailed),
                 (.notDelivered, .notDelivered):
                return true
            default:
                return false
            }
        }
    }

    func retryPostToFrontmost(_ text: String) async -> RetryOutcome {
        guard events.isTrusted() else {
            log.info("retry: refused, accessibility untrusted")
            return .refusedNoAccessibility
        }
        guard events.postingAuthorized() else {
            log.info("retry: refused, synthetic posting blocked")
            return .refusedPostingBlocked
        }
        guard !events.otoFrontmost() else {
            log.info("retry: refused, Oto itself is frontmost")
            return .refusedOtoFrontmost
        }
        await waitForModifiersToClear()
        let frontPID = events.frontmostPID()
        let frontBundleID = events.frontmostBundleID()
        log.info("retry: posting to frontmost \(frontBundleID ?? "?", privacy: .public) (\(frontPID ?? -1, privacy: .public))")
        if let frontPID, let typeText = events.typeText {
            let check = events.prefersDirectTyping
            let prefersDirect = await Task.detached(priority: .userInitiated) {
                check(frontPID)
            }.value
            if prefersDirect {
                if await typeText(text) {
                    log.info("retry: posted direct Unicode burst to target \(frontPID, privacy: .public) chars=\(text.count, privacy: .public)")
                    return .posted
                }
                return .pasteFailed
            }
        }
        let saved = captureOriginalClipboard()
        if saved.wasTruncatedOrSkipped {
            if let frontPID, let typeText = events.typeText,
               events.isTrusted(), events.postingAuthorized(),
               !events.otoFrontmost(), events.frontmostPID() == frontPID
            {
                if await typeText(text) {
                    log.info("retry: posted direct Unicode burst to protect oversized clipboard \(frontPID, privacy: .public) chars=\(text.count, privacy: .public)")
                    return .posted
                }
            }
            log.error("retry: clipboard truncated/skipped and direct typing unavailable; leaving clipboard untouched")
            return .clipboardUnavailable
        }
        let receipt = placeOnClipboard(text)
        await events.sleep(min(timings.prePasteDelay, timings.verifyPoll))
        guard await waitForClipboard(text: text, marker: receipt.marker) else {
            restoreIfStillOwned(saved: saved, receipt: receipt)
            return .clipboardUnavailable
        }
        let caretOpaque = CaretOpaqueApps.isOpaque(frontBundleID)
        let probe: DeliveryProbe
        if caretOpaque {
            probe = .unavailable
        } else if let frontPID {
            probe = await deliveryCheck.probeAsync(for: frontPID)
        } else {
            probe = .unavailable
        }
        // Re-verify frontmost after async clipboard/delivery probes so focus
        // loss during retry never posts Cmd+V into Oto or a switched app.
        guard !events.otoFrontmost(),
              frontPID == nil || events.frontmostPID() == frontPID
        else {
            log.error("retry: focus moved away during probe, failing closed")
            restoreIfStillOwned(saved: saved, receipt: receipt)
            return events.otoFrontmost() ? .refusedOtoFrontmost : .focusChanged
        }
        PasteKeycodeResolver.warmLayoutCacheOnMainThread()
        guard await events.postPaste() else {
            log.info("retry: no keystroke created")
            restoreIfStillOwned(saved: saved, receipt: receipt)
            return .pasteFailed
        }
        let budget = DeliveryVerification.budget(
            base: timings.deliveryBudget,
            perKB: timings.deliveryPerKB,
            cap: timings.deliveryBudgetCap,
            utf8Count: text.utf8.count
        )
        let (delivery, elapsedMs) = await verifyDelivery(probe, budget: budget)
        log.info("retry: delivery=\(String(describing: delivery.outcome), privacy: .public) grew=\(delivery.characterCountGrew, privacy: .public) elapsed=\(elapsedMs, privacy: .public)ms caretOpaque=\(caretOpaque, privacy: .public)")
        if delivery.outcome == .landed, delivery.characterCountGrew {
            restoreNow(saved: saved, receipt: receipt)
        } else if delivery.outcome == .landed {
            scheduleRestore(saved: saved, receipt: receipt, delay: Self.caretOnlyRestoreFloorNs)
        } else {
            scheduleRestore(saved: saved, receipt: receipt)
        }
        return delivery.outcome == .notLanded ? .notDelivered : .posted
    }

    // MARK: - Private

    /// Writes text + session marker + NSPasteboard.org transient/auto-generated
    /// tags atomically in a single item so clipboard managers ignore transient
    /// dictation traffic. The change count is read AFTER the write.
    private func placeOnClipboard(_ text: String) -> PasteboardReceipt {
        let marker = UUID().uuidString
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setString(marker, forType: PasteboardReceipt.markerType)
        item.setData(Data(), forType: PasteboardReceipt.transientType)
        item.setData(Data(), forType: PasteboardReceipt.autoGeneratedType)
        pasteboard.writeObjects([item])
        return PasteboardReceipt(marker: marker, changeCount: pasteboard.changeCount)
    }

    /// Guarded synchronous restore for early-failure paths: never clobbers a
    /// concurrent user copy that landed before the failure triggered.
    private func restoreIfStillOwned(
        saved: PasteboardSnapshot.CaptureResult,
        receipt: PasteboardReceipt
    ) {
        guard receipt.stillOwned(by: pasteboard) else { return }
        PasteboardSnapshot.restore(saved, to: pasteboard)
    }

    /// Bounded write-verify: the post must never run ahead of an invisible
    /// clipboard write (that pastes stale content). The loop body is a pure
    /// reader so tests script immediate/late/never visibility; production
    /// reads the live pasteboard.
    private func waitForClipboard(text: String, marker: String) async -> Bool {
        let pasteboard = pasteboard
        return await Self.pollForMatch(
            budget: timings.verifyBudget,
            poll: timings.verifyPoll,
            sleep: events.sleep,
            read: {
                pasteboard.string(forType: .string) == text
                    && pasteboard.string(forType: PasteboardReceipt.markerType) == marker
            }
        )
    }

    /// Names the fix the person can apply: Oto-frontmost (close menu/Settings,
    /// then Retry) vs a genuine switch (switch back, then Retry). Gate logic
    /// is untouched — this only words the failure.
    private func focusFailureReason(switchedReason: String) -> String {
        guard events.otoFrontmost() else { return switchedReason }
        return "Oto itself is in front (menu or Settings open). Close it, switch back to the target app, and use Retry paste — the transcript is kept."
    }

    static func pollForMatch(
        budget: UInt64,
        poll: UInt64,
        sleep: (UInt64) async -> Void,
        read: () -> Bool
    ) async -> Bool {
        if read() { return true }
        let clock = ContinuousClock()
        let deadline = clock.now + .nanoseconds(Int64(clamping: budget))
        while clock.now < deadline {
            if Task.isCancelled { return false }
            await sleep(poll)
            if read() { return true }
        }
        return read()
    }

    private func waitForModifiersToClear() async {
        let watched: NSEvent.ModifierFlags = [.command, .shift, .option, .control, .function]
        let clock = ContinuousClock()
        let deadline = clock.now + .nanoseconds(Int64(clamping: timings.modifierTimeout))
        while clock.now < deadline {
            if Task.isCancelled { return }
            if events.currentModifiers().intersection(watched).isEmpty { return }
            await events.sleep(timings.modifierPoll)
        }
        // Budget exhausted with modifiers still held: Sticky Keys users
        // legitimately hold modifiers here, so failing closed would strand
        // valid sessions — proceed and log loudly instead. The mistype
        // hazard above stands; this line is its device-matrix witness.
        log.error("modifiers: still held after timeout, posting anyway")
    }

    /// Readiness wait (v7): activation is a condition, not a duration.
    /// Advisory only — budget expiry still posts, and the pre-post frontmost
    /// guard owns refusal with its better message.
    private func waitForReadiness(pid: pid_t, alreadyFrontmost: Bool = false) async {
        let floor: UInt64 = alreadyFrontmost ? 0 : timings.reactivateSettle
        let clock = ContinuousClock()
        let started = clock.now
        while true {
            if Task.isCancelled { return }
            let elapsed = Self.nanoseconds(from: clock.now - started)
            let frontmost = events.frontmostPID() == pid
            if InsertionReadiness.shouldPost(
                elapsedNanoseconds: elapsed,
                floor: floor,
                budget: timings.readyBudget,
                isFrontmost: frontmost
            ) {
                log.info("ready pid=\(pid, privacy: .public) frontmost=\(frontmost, privacy: .public) elapsed=\(elapsed / 1_000_000, privacy: .public)ms post-auth=\(self.events.postingAuthorized(), privacy: .public)")
                return
            }
            await events.sleep(timings.readyPoll)
        }
    }

    /// Delivery poll off the main actor: AX reads into another process can
    /// block, and the failure path runs for the whole budget. Bounded by the
    /// budget, so it needs no cancellation.
    private func verifyDelivery(
        _ probe: DeliveryProbe, budget: UInt64
    ) async -> (DeliveryResult, Int) {
        let poll = timings.deliveryPoll
        let sleep = events.sleep
        let clock = ContinuousClock()
        let started = clock.now
        let result = await Task.detached(priority: .userInitiated) {
            await DeliveryVerification.verifyDetailed(
                probe: probe, budget: budget, poll: poll, sleep: sleep
            )
        }.value
        let elapsedMs = Int(Self.nanoseconds(from: clock.now - started) / 1_000_000)
        return (result, elapsedMs)
    }

    private nonisolated static func nanoseconds(from duration: Duration) -> UInt64 {
        let (seconds, attoseconds) = duration.components
        guard seconds >= 0 else { return 0 }
        let secNs = UInt64(seconds).multipliedReportingOverflow(by: 1_000_000_000)
        if secNs.overflow { return UInt64.max }
        let subNs = UInt64(max(0, attoseconds) / 1_000_000_000)
        let total = secNs.partialValue.addingReportingOverflow(subNs)
        return total.overflow ? UInt64.max : total.partialValue
    }

    /// Refusal words for a blocked synthetic post. Names the permission the
    /// person can change; never claims the text went anywhere.
    private func postingBlockedReason(_ context: PostContext, undoAlreadyRan: Bool = false) -> String {
        switch context {
        case .insert:
            return "macOS is not delivering Oto's synthetic keystrokes, so nothing was pasted. The transcript is kept — check Accessibility for Oto in System Settings, then use Retry paste."
        case .replace:
            if undoAlreadyRan {
                return "macOS is not delivering Oto's synthetic keystrokes, so the replacement could not be pasted. The previous paste may have been undone — press ⌘⇧Z to restore it, or use Retry paste."
            }
            return "macOS is not delivering Oto's synthetic keystrokes, so the replacement was not applied. The text is kept — check Accessibility for Oto in System Settings, then use Retry paste."
        case .replaceSelection:
            return "macOS is not delivering Oto's synthetic keystrokes, so the replacement was not applied. Your text stands as it was — the transcript is kept."
        }
    }

    /// Failure words when the caret proved nothing moved. Explicitly says the
    /// text was not inserted twice: the paste was delivered but refused.
    private func notDeliveredReason(_ context: PostContext) -> String {
        switch context {
        case .insert:
            return "The text did not appear in the target app. It was posted once — the transcript is kept: copy it, or switch back and press Retry paste."
        case .replace:
            return "The replacement did not appear in the target app. The previous paste may have been undone — press ⌘⇧Z to restore it, copy the text, or press Retry paste."
        case .replaceSelection:
            return "The replacement did not appear in the target app. Your text stands as it was — copy the transcript, or press Retry paste."
        }
    }

    /// Failure words when the clipboard cannot be losslessly snapshotted
    /// (>20 MB or promised files) and direct typing is unavailable/fails.
    private func truncatedClipboardReason(_ context: PostContext) -> String {
        switch context {
        case .insert:
            return "Your clipboard holds oversized or promised-file content that Oto will not overwrite. Nothing was pasted — the transcript is kept for recovery."
        case .replace:
            return "Your clipboard holds oversized or promised-file content that Oto will not overwrite. The previous paste may have been undone — press ⌘⇧Z to restore it, or copy the kept text."
        case .replaceSelection:
            return "Your clipboard holds oversized or promised-file content that Oto will not overwrite. Your text stands as it was — the transcript is kept."
        }
    }

    private func restoreNow(
        saved: PasteboardSnapshot.CaptureResult, receipt: PasteboardReceipt
    ) {
        clipboardOwner.cancelPending()
        restoreIfStillOwned(saved: saved, receipt: receipt)
    }

    /// One bounded Task per insertion (not per event): restores the previous
    /// clipboard only if nobody touched it since — a user copy in between
    /// wins, and our text stays available for manual paste. `delay` nil uses
    /// the configured grace; v7 passes 0 once delivery is proven.
    /// Captures the user's true original clipboard, reusing any pending
    /// delayed restore snapshot if the pasteboard still holds our previous
    /// transient dictation text.
    private func captureOriginalClipboard() -> PasteboardSnapshot.CaptureResult {
        clipboardOwner.adoptOrCapture(from: pasteboard)
    }

    private func scheduleRestore(
        saved: PasteboardSnapshot.CaptureResult,
        receipt: PasteboardReceipt,
        delay: UInt64? = nil
    ) {
        clipboardOwner.scheduleRestore(
            saved: saved,
            receipt: receipt,
            to: pasteboard,
            delay: delay ?? timings.restoreDelay,
            sleep: events.sleep
        )
    }
}

/// Dynamic Chromium 155–156 clipboard-race detector (borrowed from Hex).
/// Chromium 155 and 156 on macOS can drop a synthetic Cmd+V that races its own
/// pasteboard change notification (upstream CL 8217390, fixed by CL 8503629 in
/// 157). Inspects `<bundle>/Contents/Frameworks/*Framework.framework/Versions/*`
/// dynamically so every Chromium browser (Chrome, Brave, Arc, Edge, Helium,
/// Dia, etc.) is covered without hardcoding browser bundle IDs.
enum ChromiumRaceDetector: Sendable {
    nonisolated static let affectedMajors: ClosedRange<Int> = 155...156

    nonisolated private static let cache = Mutex<[URL: Bool]>([:])

    nonisolated static func shouldTypeInsteadOfPaste(pid: pid_t) -> Bool {
        guard let bundleURL = NSRunningApplication(processIdentifier: pid)?.bundleURL else {
            return false
        }
        if let cached = cache.withLock({ $0[bundleURL] }) {
            return cached
        }
        let result = hasClipboardRace(bundleURL: bundleURL)
        cache.withLock { $0[bundleURL] = result }
        return result
    }

    nonisolated static func hasClipboardRace(bundleURL: URL) -> Bool {
        let frameworksDir = bundleURL.appendingPathComponent("Contents/Frameworks", isDirectory: true)
        guard let frameworks = try? FileManager.default.contentsOfDirectory(
            at: frameworksDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return false
        }
        for framework in frameworks where framework.lastPathComponent.hasSuffix("Framework.framework") {
            let versionsDir = framework.appendingPathComponent("Versions", isDirectory: true)
            // Resolve the active `Current` symlink first so updated Chrome 157+
            // with a leftover `156.x` sibling directory isn't misclassified.
            let currentURL = versionsDir.appendingPathComponent("Current")
            if let resolved = try? FileManager.default.destinationOfSymbolicLink(atPath: currentURL.path),
               let major = chromiumMajorVersion(URL(fileURLWithPath: resolved).lastPathComponent)
            {
                if affectedMajors.contains(major) {
                    return true
                }
                continue
            }
            guard let versions = try? FileManager.default.contentsOfDirectory(
                at: versionsDir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }
            if let highest = versions.compactMap({ chromiumMajorVersion($0.lastPathComponent) }).max(),
               affectedMajors.contains(highest)
            {
                return true
            }
        }
        return false
    }

    nonisolated static func chromiumMajorVersion(_ name: String) -> Int? {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        let nums = parts.compactMap { Int($0) }
        guard nums.count == 4 else { return nil }
        return nums[0]
    }
}

/// Synthesized Unicode burst typing (borrowed from Hex): chunks text into
/// Quartz's 20-UTF-16-unit maximum without splitting surrogate pairs, and sends
/// Shift+Return for line breaks so chat composers insert newlines instead of
/// sending. Every event carries `InsertionEvents.syntheticMarker`.
enum DirectTextTyping: Sendable {
    nonisolated static let maxUTF16Units = 20

    nonisolated enum Stroke: Equatable, Sendable {
        case text([UInt16])
        case lineBreak
    }

    nonisolated static func strokes(for text: String) -> [Stroke] {
        var result: [Stroke] = []
        var units: [UInt16] = []
        var scalars = text.unicodeScalars.makeIterator()
        var pending = scalars.next()

        while let scalar = pending {
            pending = scalars.next()
            if scalar == "\r" || scalar == "\n" {
                if scalar == "\r", pending == "\n" {
                    pending = scalars.next()
                }
                if !units.isEmpty {
                    result.append(.text(units))
                    units.removeAll(keepingCapacity: true)
                }
                result.append(.lineBreak)
                continue
            }
            let encoded = Array(scalar.utf16)
            if units.count + encoded.count > maxUTF16Units, !units.isEmpty {
                result.append(.text(units))
                units.removeAll(keepingCapacity: true)
            }
            units.append(contentsOf: encoded)
        }
        if !units.isEmpty {
            result.append(.text(units))
        }
        return result
    }

    nonisolated static func postBurst(_ text: String) -> Bool {
        let source = CGEventSource(stateID: .privateState)
        var events: [CGEvent] = []
        for stroke in strokes(for: text) {
            switch stroke {
            case .text(let units):
                for down in [true, false] {
                    guard let ev = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else {
                        return false
                    }
                    ev.flags = []
                    units.withUnsafeBufferPointer { buf in
                        if let base = buf.baseAddress {
                            ev.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: base)
                        }
                    }
                    ev.setIntegerValueField(.eventSourceUserData, value: InsertionEvents.syntheticMarker)
                    events.append(ev)
                }
            case .lineBreak:
                let shiftKey = CGKeyCode(kVK_Shift)
                let returnKey = CGKeyCode(kVK_Return)
                guard let shiftDown = CGEvent(keyboardEventSource: source, virtualKey: shiftKey, keyDown: false),
                      let retDown = CGEvent(keyboardEventSource: source, virtualKey: returnKey, keyDown: true),
                      let retUp = CGEvent(keyboardEventSource: source, virtualKey: returnKey, keyDown: false),
                      let shiftUp = CGEvent(keyboardEventSource: source, virtualKey: shiftKey, keyDown: false)
                else { return false }
                shiftDown.type = .flagsChanged
                // Stamp NX_DEVICELSHIFTKEYMASK (0x0000_0002, IOLLEvent.h:254)
                // alongside .maskShift: a private-state CGEventSource starts
                // with zero device bits, and Chromium/Electron composers check
                // the device-dependent Shift bit to distinguish Shift+Return
                // (newline) from plain Return (send).
                let deviceLeftShift = CGEventFlags(rawValue: 0x0000_0002)
                let shiftFlags = shiftDown.flags.union(.maskShift).union(deviceLeftShift)
                shiftDown.flags = shiftFlags
                retDown.flags = shiftFlags
                retUp.flags = shiftFlags
                shiftUp.type = .flagsChanged
                shiftUp.flags = []
                for ev in [shiftDown, retDown, retUp, shiftUp] {
                    ev.setIntegerValueField(.eventSourceUserData, value: InsertionEvents.syntheticMarker)
                    events.append(ev)
                }
            }
        }
        for ev in events {
            ev.post(tap: .cghidEventTap)
        }
        return true
    }
}

/// Lightweight text window immediately around the focused field's insertion
/// point, read in a single AX lookup when `SmartSpacing.isEnabled()`.
nonisolated struct CaretContext: Equatable, Sendable {
    /// Up to 32 UTF-16 units immediately before the caret.
    let prefix: String
    /// Up to 8 UTF-16 units immediately after the caret.
    let suffix: String

    nonisolated init(prefix: String, suffix: String = "") {
        self.prefix = prefix
        self.suffix = suffix
    }

    nonisolated static func == (lhs: CaretContext, rhs: CaretContext) -> Bool {
        lhs.prefix == rhs.prefix && lhs.suffix == rhs.suffix
    }
}

/// Optional Smart Spacing & Cursor-Aware Mid-Sentence Insertion:
/// inspects the text immediately around the focused element's insertion point
/// via `AXSelectedTextRange` and `AXStringForRange`, prepending a leading space
/// when needed, matching mid-sentence capitalization, and stripping stray
/// trailing periods when text continues on the same line after the cursor.
enum SmartSpacing: Sendable {
    nonisolated static let defaultsKey = "app.Oto.smartSpacing"
    nonisolated static let axTimeoutSeconds: Float = 0.20
    nonisolated static let caretContextTimeoutNanoseconds: UInt64 = 200_000_000

    private nonisolated final class ClaimGate: Sendable {
        private let claimed = Mutex(false)
        nonisolated init() {}
        nonisolated func claim() -> Bool {
            claimed.withLock { value in
                guard !value else { return false }
                value = true
                return true
            }
        }
    }

    nonisolated static func caretContextAsync(
        pid: pid_t,
        seed: CaretElementSeed? = nil,
        timeoutNanoseconds: UInt64 = caretContextTimeoutNanoseconds
    ) async -> CaretContext? {
        guard pid > 0, pid != ProcessInfo.processInfo.processIdentifier else {
            return nil
        }
        return await withCheckedContinuation { continuation in
            let gate = ClaimGate()
            let timeoutTask = Task {
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                guard !Task.isCancelled else { return }
                if gate.claim() {
                    continuation.resume(returning: nil)
                }
            }
            DispatchQueue.global(qos: .userInitiated).async {
                let result = caretContext(pid: pid, seed: seed)
                timeoutTask.cancel()
                if gate.claim() {
                    continuation.resume(returning: result)
                }
            }
        }
    }

    nonisolated static func caretContextAsync(
        provider: @escaping @Sendable (pid_t) -> CaretContext?,
        pid: pid_t,
        timeoutNanoseconds: UInt64 = caretContextTimeoutNanoseconds
    ) async -> CaretContext? {
        await withCheckedContinuation { continuation in
            let gate = ClaimGate()
            let timeoutTask = Task {
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                guard !Task.isCancelled else { return }
                if gate.claim() {
                    continuation.resume(returning: nil)
                }
            }
            DispatchQueue.global(qos: .userInitiated).async {
                let result = provider(pid)
                timeoutTask.cancel()
                if gate.claim() {
                    continuation.resume(returning: result)
                }
            }
        }
    }

    nonisolated static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: defaultsKey) != nil else { return true }
        return defaults.bool(forKey: defaultsKey)
    }

    nonisolated static func setEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: defaultsKey)
    }

    /// Pure spacing rule (ported from Hex `paste.rs:828-851`).
    nonisolated static func apply(to text: String, characterBeforeCaret previous: Character?) -> String {
        guard let previous, needsLeadingSpace(previous: previous, text: text) else {
            return text
        }
        return " " + text
    }

    /// Full cursor-aware spacing + mid-sentence adaptation.
    /// `locale == nil` keeps the legacy English-only heuristic; a known
    /// non-English locale skips mid-sentence lowercasing entirely (German
    /// capitalizes nouns mid-sentence — lowercasing corrupts them).
    /// `preserveCaseAndPunctuation` skips mid-sentence lowercasing and
    /// trailing-period stripping for verbatim voice-triggered snippets.
    nonisolated static func apply(
        to text: String,
        context: CaretContext?,
        locale: Locale? = nil,
        preserveCaseAndPunctuation: Bool = false
    ) -> String {
        guard !text.isEmpty, let context else { return text }

        var adapted = text
        let midSentence = isMidSentence(prefix: context.prefix)
        if midSentence && !preserveCaseAndPunctuation {
            let language = locale?.language.languageCode?.identifier.lowercased()
            if language == nil || language == "en" {
                adapted = lowercaseLeadingWordIfAppropriate(adapted)
            }
        }

        let sameLineSuffix = sameLineFollowingText(context.suffix)
        let hasTextAfterCaret = sameLineSuffix.contains { !$0.isWhitespace }
        if midSentence && hasTextAfterCaret && !preserveCaseAndPunctuation {
            adapted = stripSingleTrailingPeriod(adapted)
        }

        if let previous = context.prefix.last, needsLeadingSpace(previous: previous, text: adapted) {
            adapted = " " + adapted
        }

        if hasTextAfterCaret,
           let next = sameLineSuffix.first,
           needsTrailingSpace(text: adapted, nextCharacter: next)
        {
            adapted += " "
        }

        return adapted
    }

    /// True when the current line before the caret ends in the middle of a
    /// sentence/clause (after a word, number, comma, or semicolon — never at
    /// line start or after terminal punctuation, colons, dashes, or openers).
    nonisolated static func isMidSentence(prefix: String) -> Bool {
        let currentLine: Substring
        if let nl = prefix.lastIndex(where: { $0 == "\n" || $0 == "\r" }) {
            currentLine = prefix[prefix.index(after: nl)...]
        } else {
            currentLine = prefix[...]
        }
        guard let lastNonSpace = currentLine.last(where: { !$0.isWhitespace }) else {
            return false
        }
        if lastNonSpace.isLetter || lastNonSpace.isNumber {
            return true
        }
        return lastNonSpace == "," || lastNonSpace == ";"
    }

    private nonisolated static func sameLineFollowingText(_ suffix: String) -> Substring {
        if let nl = suffix.firstIndex(where: { $0 == "\n" || $0 == "\r" }) {
            return suffix[..<nl]
        }
        return suffix[...]
    }

    private nonisolated static func lowercaseLeadingWordIfAppropriate(_ text: String) -> String {
        guard let first = text.first, first.isUppercase else { return text }

        var wordEnd = text.startIndex
        while wordEnd < text.endIndex {
            let ch = text[wordEnd]
            if ch.isLetter || ch == "'" || ch == "’" || ch == "-" {
                wordEnd = text.index(after: wordEnd)
            } else {
                break
            }
        }
        let firstWord = String(text[..<wordEnd])
        guard !firstWord.isEmpty else { return text }

        // Preserve pronoun "I" and its contractions ("I'm", "I've", "I'll", "I'd").
        if protectedPronounI.contains(firstWord) {
            return text
        }
        // Preserve acronyms & camelCase / PascalCase tokens ("API", "SwiftUI", "GitHub").
        if firstWord.dropFirst().contains(where: \.isUppercase) {
            return text
        }
        // Preserve common proper nouns (days, months, languages, Apple/Oto terms).
        if protectedProperNouns.contains(firstWord) {
            return text
        }

        let loweredFirst = String(first).lowercased()
        return loweredFirst + text.dropFirst()
    }

    private nonisolated static func stripSingleTrailingPeriod(_ text: String) -> String {
        guard text.hasSuffix("."), !text.hasSuffix("..") else { return text }
        let stripped = String(text.dropLast())
        return stripped.isEmpty ? text : stripped
    }

    private nonisolated static func needsTrailingSpace(text: String, nextCharacter: Character) -> Bool {
        guard let last = text.last, !last.isWhitespace else { return false }
        return nextCharacter.isLetter || nextCharacter.isNumber
    }

    private nonisolated static let protectedPronounI: Set<String> = [
        "I", "I'm", "I’m", "I've", "I’ve", "I'll", "I’ll", "I'd", "I’d",
    ]

    private nonisolated static let protectedProperNouns: Set<String> = [
        "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday",
        "January", "February", "March", "April", "May", "June",
        "July", "August", "September", "October", "November", "December",
        "English", "French", "Spanish", "German", "Italian", "Portuguese",
        "Japanese", "Chinese", "Korean", "Arabic", "Russian", "Hindi",
        "Apple", "Google", "Microsoft", "Amazon", "Meta", "OpenAI", "Anthropic",
        "Mac", "Xcode", "Safari", "Slack", "Zoom", "Oto",
    ]

    nonisolated static func needsLeadingSpace(previous: Character, text: String) -> Bool {
        guard let first = text.first else { return false }
        if first.isWhitespace || isClosingPunctuation(first) {
            return false
        }
        if previous.isLetter || previous.isNumber {
            return true
        }
        return leadingSpacePunctuation.contains(previous)
    }

    private nonisolated static let leadingSpacePunctuation: Set<Character> = [
        ".", ",", ";", ":", "!", "?", "…", ")", "]", "}", "”", "’", "»",
    ]

    private nonisolated static let closingPunctuation: Set<Character> = [
        ",", ".", "?", "!", ";", ":", ")", "]", "}",
    ]

    private nonisolated static func isClosingPunctuation(_ ch: Character) -> Bool {
        closingPunctuation.contains(ch)
    }

    /// Reads the single character immediately before the insertion point of
    /// `pid`'s focused text element (ported from Hex `accessibility.rs:514-529`).
    nonisolated static func charBeforeCaret(pid: pid_t) -> Character? {
        caretContext(pid: pid)?.prefix.last
    }

    /// Reads up to 32 UTF-16 units before and 8 UTF-16 units after the caret
    /// in a single focused-element AX lookup. When `seed` matches `pid`,
    /// reuses the already-fetched element and role/subrole/selection range from
    /// `LiveFocusCheck`. Returns `nil` for Oto's own process, secure password
    /// fields, non-zero selections, or apps that do not expose `AXStringForRange`.
    nonisolated static func caretContext(pid: pid_t, seed: CaretElementSeed? = nil) -> CaretContext? {
        guard pid > 0,
              pid != ProcessInfo.processInfo.processIdentifier,
              AXIsProcessTrusted()
        else { return nil }

        func focusedElement(from root: AXUIElement) -> AXUIElement? {
            AXUIElementSetMessagingTimeout(root, axTimeoutSeconds)
            var raw: CFTypeRef?
            guard AXUIElementCopyAttributeValue(
                root, kAXFocusedUIElementAttribute as CFString, &raw
            ) == .success,
                let raw,
                CFGetTypeID(raw) == AXUIElementGetTypeID()
            else { return nil }
            return unsafeDowncast(raw, to: AXUIElement.self)
        }

        let focused: AXUIElement
        let role: String?
        let subrole: String?
        let selection: CFRange
        let documentLength: Int?

        if let seed, seed.pid == pid,
           let seedLoc = seed.selectionLocation,
           let seedLen = seed.selectionLength
        {
            // Reuse focus element + role/subrole/selection already fetched by
            // `LiveFocusCheck`, paying only `kAXNumberOfCharactersAttribute`.
            focused = seed.element.element
            AXUIElementSetMessagingTimeout(focused, axTimeoutSeconds)
            role = seed.role
            subrole = seed.subrole
            if role == (kAXSecureTextFieldSubrole as String)
                || subrole == (kAXSecureTextFieldSubrole as String)
            {
                return nil
            }
            guard seedLoc >= 0, seedLoc != kCFNotFound, seedLen == 0 else { return nil }
            selection = CFRange(location: seedLoc, length: seedLen)
            var lenRaw: CFTypeRef?
            if AXUIElementCopyAttributeValue(
                focused, kAXNumberOfCharactersAttribute as CFString, &lenRaw
            ) == .success {
                documentLength = (lenRaw as? NSNumber)?.intValue
            } else {
                documentLength = nil
            }
        } else {
            let resolved: AXUIElement?
            if let seed, seed.pid == pid {
                resolved = seed.element.element
            } else {
                let app = AXUIElementCreateApplication(pid)
                var candidate = focusedElement(from: app)
                if candidate == nil {
                    // Some apps answer the system-wide read but not their own
                    // app-element focused read (same Shape D asymmetry the focus
                    // gate reconciles). Accept the system-wide element ONLY when
                    // its owner pid verifies — never inspect another app's caret.
                    let wide = AXUIElementCreateSystemWide()
                    if let wideFocused = focusedElement(from: wide) {
                        var owner: pid_t = 0
                        if AXUIElementGetPid(wideFocused, &owner) == .success, owner == pid {
                            candidate = wideFocused
                        }
                    }
                }
                resolved = candidate
            }
            guard let el = resolved else { return nil }
            focused = el
            AXUIElementSetMessagingTimeout(focused, axTimeoutSeconds)

            // One batched IPC for role/subrole/selection/document length.
            let batch = AXBatchRead.values(focused, [
                kAXRoleAttribute,
                kAXSubroleAttribute,
                kAXSelectedTextRangeAttribute,
                kAXNumberOfCharactersAttribute,
            ])

            role = batch[0] as? String
            subrole = batch[1] as? String
            // Never inspect secure password fields.
            if role == (kAXSecureTextFieldSubrole as String)
                || subrole == (kAXSecureTextFieldSubrole as String)
            {
                return nil
            }

            let rangeObj = batch[2] as AnyObject
            guard CFGetTypeID(rangeObj) == AXValueGetTypeID() else { return nil }
            var decoded = CFRange()
            guard AXValueGetValue(unsafeDowncast(rangeObj, to: AXValue.self), .cfRange, &decoded),
                  decoded.location >= 0,
                  decoded.location != kCFNotFound,
                  decoded.length == 0
            else { return nil }
            selection = decoded
            documentLength = (batch[3] as? NSNumber)?.intValue
        }

        var prefix = ""
        var stringRangeUnsupported = false
        if selection.location > 0 {
            let candidates = [min(32, selection.location), min(8, selection.location), min(2, selection.location), 1]
            var tried = Set<Int>()
            prefixLoop: for units in candidates where units > 0 && tried.insert(units).inserted {
                switch axStringResult(for: focused, location: selection.location - units, length: units) {
                case .success(let str):
                    if !str.isEmpty {
                        prefix = str
                        break prefixLoop
                    }
                case .unsupported:
                    stringRangeUnsupported = true
                    break prefixLoop
                case .failure:
                    continue
                }
            }
        }

        var suffix = ""
        if !stringRangeUnsupported, documentLength.map({ selection.location < $0 }) ?? true {
            let remaining = documentLength.map { max(0, $0 - selection.location) }
            let candidates = [8, 2, 1].map { units in remaining.map { min(units, $0) } ?? units }
            var tried = Set<Int>()
            suffixLoop: for units in candidates where units > 0 && tried.insert(units).inserted {
                switch axStringResult(for: focused, location: selection.location, length: units) {
                case .success(let str):
                    suffix = str
                    break suffixLoop
                case .unsupported:
                    stringRangeUnsupported = true
                    break suffixLoop
                case .failure:
                    continue
                }
            }
        }

        if prefix.isEmpty && suffix.isEmpty && selection.location > 0 {
            return nil
        }
        return CaretContext(prefix: prefix, suffix: suffix)
    }

    private nonisolated enum AXStringResult {
        case success(String)
        case unsupported
        case failure
    }

    private nonisolated static func axStringResult(
        for element: AXUIElement,
        location: Int,
        length: Int
    ) -> AXStringResult {
        guard location >= 0, length > 0 else { return .failure }
        var queryRange = CFRange(location: location, length: length)
        guard let param = AXValueCreate(.cfRange, &queryRange) else { return .failure }
        var strRaw: CFTypeRef?
        let status = AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXStringForRangeParameterizedAttribute as CFString,
            param,
            &strRaw
        )
        guard status == .success else {
            switch status {
            case .parameterizedAttributeUnsupported, .attributeUnsupported, .notImplemented:
                return .unsupported
            default:
                return .failure
            }
        }
        guard let str = strRaw as? String else { return .failure }
        return .success(str)
    }
}
