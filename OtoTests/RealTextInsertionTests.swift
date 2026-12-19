//
//  RealTextInsertionTests.swift
//  OtoTests
//
//  Phase 4: the real service with scripted events and a scratch pasteboard.
//  Posting is always a no-op here — these tests prove gating, HID delivery
//  discipline, clipboard verify/restore behavior, and the retry path, never a
//  real keystroke. Every test cites the contract clause it guards (02 =
//  recording workflows, 11 = reliability matrix, §9 = the postToPid-revert
//  analysis); a test that cannot name its clause does not belong.
//

import AppKit
import ApplicationServices
import Foundation
import Testing
@testable import Oto

private func scratchBoard() -> NSPasteboard {
    NSPasteboard(name: NSPasteboard.Name("oto-insert-\(UUID().uuidString)"))
}

/// Scriptable focus verdicts (catcher void-case fix): no AX, no hardware.
struct StubFocusCheck: FocusChecking {
    let verdict: EditableFocus
    nonisolated func editableFocus(for pid: pid_t) async -> EditableFocus { verdict }
}

/// Scriptable delivery probe (v7): the test flips a CaretBox in the post
/// hook, so "landed" / "not landed" are scripted without AX.
struct StubDeliveryCheck: DeliveryChecking {
    let scripted: DeliveryProbe
    nonisolated func probe(for pid: pid_t) -> DeliveryProbe { scripted }
}

/// Counts probes so a caret-opaque target can prove the question was never
/// asked (and therefore could not manufacture a false failure).
struct RecordingDeliveryCheck: DeliveryChecking {
    let calls: HookCount
    let scripted: DeliveryProbe
    nonisolated func probe(for pid: pid_t) -> DeliveryProbe {
        self.calls.bump()
        return self.scripted
    }
}

/// Test-only Sendable counter for the scripted `@Sendable` event hooks.
/// Swift 6 region isolation forbids mutating captured vars inside
/// concurrently-executing closures; the lock is the sharing proof, and the
/// main-actor test struct never touches the value off-domain.
final class HookCount: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func bump() {
        lock.lock()
        value += 1
        lock.unlock()
    }
    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private func scriptedEvents(
    trusted: Bool = true,
    postingAuthorized: Bool = true,
    reactivate: @escaping @Sendable (pid_t) -> Bool = { _ in true },
    frontmostPID: @escaping @Sendable () -> pid_t? = { 99999 },
    otoFrontmost: @escaping @Sendable () -> Bool = { false },
    postedHID: @escaping @Sendable () -> Void = {}
) -> InsertionEvents {
    InsertionEvents(
        isTrusted: { trusted },
        postingAuthorized: { postingAuthorized },
        reactivate: reactivate,
        currentModifiers: { [] },
        frontmostPID: frontmostPID,
        otoFrontmost: otoFrontmost,
        postPaste: { postedHID(); return true },
        postCopy: { postedHID(); return true },
        postUndo: { postedHID(); return true },
        sleep: { _ in }
    )
}

private func fastTimings(restore: UInt64 = 5_000_000) -> InsertionTimings {
    InsertionTimings(
        prePasteDelay: 0, verifyBudget: 10_000_000, verifyPoll: 1_000_000,
        restoreDelay: restore, modifierTimeout: 0, modifierPoll: 0,
        reactivateSettle: 0, keyStep: 0
    )
}

private func anyTarget() -> TargetApplication {
    TargetApplication(bundleIdentifier: "com.example.App", processIdentifier: 99999, windowIdentifier: nil)
}

private func ghosttyTarget() -> TargetApplication {
    TargetApplication(bundleIdentifier: "com.mitchellh.ghostty", processIdentifier: 99999, windowIdentifier: nil)
}

private func pidlessTarget() -> TargetApplication {
    TargetApplication(bundleIdentifier: "com.example.App", processIdentifier: nil, windowIdentifier: nil)
}

@MainActor
struct RealTextInsertionTests {
    // 02 recovery table, AX-denied row: recovery is an explicit Copy action,
    // never an auto-overwrite. changeCount equality proves ZERO writes (not
    // just equal strings); neither post route may fire and focus must never
    // even be read on a refusal.
    @Test func untrustedRefusalLeavesClipboardUntouched() async {
        let board = scratchBoard()
        board.clearContents()
        board.setString("mine", forType: .string)
        let before = board.changeCount
        let hid = HookCount()
        let reactivates = HookCount()
        let focusReads = HookCount()
        var events = scriptedEvents(trusted: false, postedHID: { hid.bump() })
        let baseReactivate = events.reactivate
        events.reactivate = { reactivates.bump(); return baseReactivate($0) }
        let baseFront = events.frontmostPID
        events.frontmostPID = { focusReads.bump(); return baseFront() }
        let service = RealTextInsertion(
            events: events, timings: fastTimings(), pasteboard: board
        )
        let result = await service.insert("hello", into: anyTarget())
        guard case .recoverableFailure(let reason) = result else {
            Issue.record("expected recoverableFailure, got \(result)")
            return
        }
        #expect(reason.contains("Accessibility"))
        #expect(board.changeCount == before)
        #expect(board.string(forType: .string) == "mine")
        #expect(board.string(forType: PasteboardReceipt.markerType) == nil)
        #expect(hid.count == 0)
        #expect(reactivates.count == 0)
        #expect(focusReads.count == 0)
    }

    // Secure FIELD row (replaces the old global secure-input refusal, which
    // Hex device-proved unnecessary — the OS delivers synthetic paste
    // while secure input is held): a focused password field refuses with
    // the transcript kept for explicit manual paste. Automation never
    // fills passwords by itself. Same untouched proof as every refusal.
    @Test func secureFieldRefusesLeavingClipboardUntouched() async {
        let board = scratchBoard()
        board.clearContents()
        board.setString("mine", forType: .string)
        let before = board.changeCount
        let hid = HookCount()
        let service = RealTextInsertion(
            events: scriptedEvents(postedHID: { hid.bump() }),
            timings: fastTimings(), pasteboard: board,
            focusCheck: StubFocusCheck(verdict: .secureField)
        )
        let result = await service.insert("secret words", into: anyTarget())
        guard case .recoverableFailure(let reason) = result else {
            Issue.record("expected recoverableFailure, got \(result)")
            return
        }
        #expect(reason.contains("password"))
        #expect(board.changeCount == before)
        #expect(board.string(forType: .string) == "mine")
        #expect(board.string(forType: PasteboardReceipt.markerType) == nil)
        #expect(hid.count == 0)
    }

    // §9: nil pid means capture found no frontmost app (locked screen, login
    // window) — nowhere safe to paste. Fail closed before any side effect.
    @Test func pidlessTargetFailsClosedUntouched() async {
        let board = scratchBoard()
        board.clearContents()
        board.setString("mine", forType: .string)
        let before = board.changeCount
        let hid = HookCount()
        let reactivates = HookCount()
        var events = scriptedEvents(postedHID: { hid.bump() })
        let base = events.reactivate
        events.reactivate = { reactivates.bump(); return base($0) }
        let service = RealTextInsertion(
            events: events, timings: fastTimings(), pasteboard: board
        )
        let result = await service.insert("dictated", into: pidlessTarget())
        guard case .recoverableFailure = result else {
            Issue.record("expected recoverableFailure, got \(result)")
            return
        }
        #expect(board.changeCount == before)
        #expect(hid.count == 0)
        #expect(reactivates.count == 0)
    }

    // §9 sandbox-valid proxy: `reactivate == false` is the sandboxed norm
    // after a switch — posting anyway would land in the WRONG app (02: never
    // substitute the frontmost app). Fail closed, clipboard pristine, and the
    // reason must point at the Retry escape hatch.
    @Test func refusedActivationFailsClosedUntouched() async {
        let board = scratchBoard()
        board.clearContents()
        board.setString("mine", forType: .string)
        let before = board.changeCount
        let hid = HookCount()
        let service = RealTextInsertion(
            events: scriptedEvents(
                reactivate: { _ in false },
                postedHID: { hid.bump() }
            ),
            timings: fastTimings(), pasteboard: board
        )
        let result = await service.insert("dictated", into: anyTarget())
        guard case .recoverableFailure(let reason) = result else {
            Issue.record("expected recoverableFailure, got \(result)")
            return
        }
        #expect(reason.contains("Retry"))
        #expect(reason.contains("no longer in front"))
        #expect(board.changeCount == before)
        #expect(board.string(forType: .string) == "mine")
        #expect(board.string(forType: PasteboardReceipt.markerType) == nil)
        #expect(hid.count == 0)
    }

    // §11: the same fail-closed branches must name the Oto-frontmost case
    // explicitly (close Oto UI + Retry) instead of the generic switch text.
    // Two tests because both branches route through the helper independently.
    @Test func otoFrontmostNamesItselfOnReactivateRefusal() async {
        let board = scratchBoard()
        let hid = HookCount()
        let service = RealTextInsertion(
            events: scriptedEvents(
                reactivate: { _ in false },
                otoFrontmost: { true },
                postedHID: { hid.bump() }
            ),
            timings: fastTimings(), pasteboard: board
        )
        let result = await service.insert("dictated", into: anyTarget())
        guard case .recoverableFailure(let reason) = result else {
            Issue.record("expected recoverableFailure, got \(result)")
            return
        }
        #expect(reason.contains("Oto itself"))
        #expect(hid.count == 0)
    }

    @Test func otoFrontmostNamesItselfOnFocusRace() async {
        let board = scratchBoard()
        board.clearContents()
        board.setString("mine", forType: .string)
        let hid = HookCount()
        let service = RealTextInsertion(
            events: scriptedEvents(
                frontmostPID: { 11111 },
                otoFrontmost: { true },
                postedHID: { hid.bump() }
            ),
            timings: fastTimings(), pasteboard: board,
            focusCheck: StubFocusCheck(verdict: .editable)
        )
        let result = await service.insert("dictated", into: anyTarget())
        guard case .recoverableFailure(let reason) = result else {
            Issue.record("expected recoverableFailure, got \(result)")
            return
        }
        #expect(reason.contains("Oto itself"))
        #expect(hid.count == 0)
        #expect(board.string(forType: .string) == "mine")
    }

    // Happy path (§9 gates all green): exactly one HID post, clipboard marked
    // for the guarded restore. The HID route is the device-proven one.
    @Test func proceedPostsHIDWhenActiveAndFrontmost() async {
        let board = scratchBoard()
        let hid = HookCount()
        let service = RealTextInsertion(
            events: scriptedEvents(postedHID: { hid.bump() }),
            timings: fastTimings(restore: 300_000_000), pasteboard: board,
            focusCheck: StubFocusCheck(verdict: .editable)
        )
        let result = await service.insert("dictated", into: anyTarget())
        #expect(result == .inserted)
        #expect(hid.count == 1)
        #expect(board.string(forType: .string) == "dictated")
        #expect(board.string(forType: PasteboardReceipt.markerType) != nil)
    }

    // §9 mid-settle race guard: focus leaves between the reactivate gate and
    // the post. No retries (refusals are policy, not timing) — restore
    // SYNCHRONOUSLY (no Task delay: assert immediately) and fail closed
    // rather than paste into the new frontmost app.
    @Test func focusRaceRestoresSynchronously() async {
        let board = scratchBoard()
        board.clearContents()
        board.setString("mine", forType: .string)
        let hid = HookCount()
        let service = RealTextInsertion(
            events: scriptedEvents(
                frontmostPID: { 11111 },
                postedHID: { hid.bump() }
            ),
            timings: fastTimings(), pasteboard: board,
            focusCheck: StubFocusCheck(verdict: .editable)
        )
        let result = await service.insert("dictated", into: anyTarget())
        guard case .recoverableFailure(let reason) = result else {
            Issue.record("expected recoverableFailure, got \(result)")
            return
        }
        #expect(reason.contains("lost focus"))
        #expect(hid.count == 0)
        #expect(board.string(forType: .string) == "mine")
        #expect(board.string(forType: PasteboardReceipt.markerType) == nil)
    }

    // The write-verify poll is the guard against posting ahead of an
    // invisible write (how stale content gets pasted). Pure-reader tests:
    // logic proven here, live pasteboard read wired in `insert`.
    @Test func clipboardPollPassesImmediatelyWhenVisible() async {
        var sleeps = 0
        let ok = await RealTextInsertion.pollForMatch(
            budget: 0, poll: 1_000_000,
            sleep: { _ in sleeps += 1 },
            read: { true }
        )
        #expect(ok)
        #expect(sleeps == 0)
    }

    @Test func clipboardPollWaitsForLateVisibility() async {
        var reads = 0
        var sleeps = 0
        let ok = await RealTextInsertion.pollForMatch(
            budget: 100_000_000, poll: 1_000_000,
            sleep: { _ in sleeps += 1 },
            read: { reads += 1; return reads >= 3 }
        )
        #expect(ok)
        #expect(sleeps >= 1)
    }

    @Test func clipboardPollFailsClosedWhenNeverVisible() async {
        var sleeps = 0
        let ok = await RealTextInsertion.pollForMatch(
            budget: 3_000_000, poll: 1_000_000,
            sleep: {
                sleeps += 1
                try? await Task.sleep(nanoseconds: $0)
            },
            read: { false }
        )
        #expect(!ok)
        #expect(sleeps <= 5)
    }

    // §9 retry contract: the USER is the check (switched back manually), so
    // policy gates are deliberately skipped — proven here by refusing every
    // gate (untrusted, dead activation, wrong focus) and still posting.
    // Clipboard discipline + restore are kept, not skipped.
    @Test func retryPostsWithoutFocusGates() async {
        // Retry skips FOCUS gates (the user is the check) but never trust:
        // without it the HID tap drops injected events silently.
        let board = scratchBoard()
        board.clearContents()
        board.setString("mine", forType: .string)
        let hid = HookCount()
        let service = RealTextInsertion(
            events: scriptedEvents(
                trusted: true,
                reactivate: { _ in false },
                frontmostPID: { 11111 },
                postedHID: { hid.bump() }
            ),
            timings: fastTimings(restore: 300_000_000), pasteboard: board,
            // Hermetic delivery: retry probes the REAL frontmost app, so on a
            // machine whose frontmost app has a focused caret the probe would
            // report `notLanded` and the test would assert the environment,
            // not the code. Unavailable probe = unverifiable = posted (the
            // same contract the shipped app relies on for apps that publish
            // no caret). Gate/paste/clipboard ownership is what this covers.
            deliveryCheck: StubDeliveryCheck(scripted: .unavailable)
        )
        let posted = await service.retryPostToFrontmost("kept words")
        #expect(posted == .posted)
        #expect(hid.count == 1)
        #expect(board.string(forType: .string) == "kept words")
        #expect(board.string(forType: PasteboardReceipt.markerType) != nil)
    }

    @Test func retryRefusesWithoutTrust() async {
        // Untrusted retry reports failure (never a phantom post): the
        // keystroke could not exist, so clipboard stays byte-identical.
        let board = scratchBoard()
        board.clearContents()
        board.setString("mine", forType: .string)
        let before = board.changeCount
        let hid = HookCount()
        let service = RealTextInsertion(
            events: scriptedEvents(trusted: false, postedHID: { hid.bump() }),
            timings: fastTimings(), pasteboard: board
        )
        #expect(await service.retryPostToFrontmost("kept words") == .refusedNoAccessibility)
        #expect(hid.count == 0)
        #expect(board.changeCount == before)
    }

    @Test func postCreationFailureFailsClosed() async {
        // Nil event source / uncreatable keystroke: the post reports
        // false, insertion fails closed with the clipboard restored —
        // never `.inserted` for a post that never existed.
        let board = scratchBoard()
        board.clearContents()
        board.setString("mine", forType: .string)
        var events = scriptedEvents()
        events.postPaste = { false }
        let service = RealTextInsertion(
            events: events, timings: fastTimings(), pasteboard: board,
            focusCheck: StubFocusCheck(verdict: .editable)
        )
        let result = await service.insert("unpostable", into: anyTarget())
        guard case .recoverableFailure(let reason) = result else {
            Issue.record("expected recoverableFailure, got \(result)")
            return
        }
        #expect(reason.contains("could not be posted"))
        #expect(board.string(forType: .string) == "mine")
    }

    @Test func prePostRegateRefusesRevokedTrust() async {
        // Trust revoked between the entry gate and the post (sudo prompt,
        // permission yank mid-session): the pre-post re-gate fails closed
        // with the clipboard restored, never a phantom `.inserted`. The
        // first trust read (entry) passes; all later reads refuse.
        let board = scratchBoard()
        board.clearContents()
        board.setString("mine", forType: .string)
        let hid = HookCount()
        let trustReads = HookCount()
        var events = scriptedEvents(postedHID: { hid.bump() })
        events.isTrusted = {
            trustReads.bump()
            return trustReads.count <= 1
        }
        let service = RealTextInsertion(
            events: events, timings: fastTimings(), pasteboard: board,
            focusCheck: StubFocusCheck(verdict: .editable)
        )
        let result = await service.insert("revoked", into: anyTarget())
        guard case .recoverableFailure(let reason) = result else {
            Issue.record("expected recoverableFailure, got \(result)")
            return
        }
        #expect(reason.contains("Accessibility"))
        #expect(hid.count == 0)
        #expect(board.string(forType: .string) == "mine")
    }

    // 11 clipboard-restoration acceptance: the transcript lingers only until
    // the guarded restore returns the prior clipboard, marker included.
    @Test func restoreReturnsPriorClipboardWhenUntouched() async {
        let board = scratchBoard()
        board.clearContents()
        board.setString("mine", forType: .string)
        let service = RealTextInsertion(
            events: scriptedEvents(), timings: fastTimings(), pasteboard: board,
            focusCheck: StubFocusCheck(verdict: .editable)
        )
        _ = await service.insert("dictated", into: anyTarget())
        // Restore runs on a bounded Task; poll briefly (test-only wait).
        var restored = false
        for _ in 0..<100 {
            try? await Task.sleep(nanoseconds: 5_000_000)
            if board.string(forType: .string) == "mine" { restored = true; break }
        }
        #expect(restored)
        #expect(board.string(forType: PasteboardReceipt.markerType) == nil)
    }

    // 01 §5 ownership rule: a user copy landing inside our restore window
    // wins — we leave their clipboard alone, transcript stays recoverable.
    @Test func userCopyInWindowSurvivesRestore() async {
        let board = scratchBoard()
        board.clearContents()
        board.setString("mine", forType: .string)
        let service = RealTextInsertion(
            events: scriptedEvents(), timings: fastTimings(), pasteboard: board,
            focusCheck: StubFocusCheck(verdict: .editable)
        )
        _ = await service.insert("dictated", into: anyTarget())
        // The person copies before our restore lands: theirs must survive.
        board.clearContents()
        board.setString("theirs", forType: .string)
        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(board.string(forType: .string) == "theirs")
    }

    // MARK: - Void-paste divert (catcher fix)

    @Test func focusRoleMapping() {
        // v6: divert only on positive evidence of a non-editable focus.
        // Text roles proceed; known widget roles divert; containers and
        // unrecognised roles proceed (measured: Muse answers with a
        // container, Chromium composers report a web area).
        // A focused element owned by another app is unknown too — the
        // frontmostPID race guard owns that failure, not this layer.
        #expect(EditableFocus.classify(role: "AXTextField") == .editable)
        #expect(EditableFocus.classify(role: "AXTextArea") == .editable)
        #expect(EditableFocus.classify(role: "AXComboBox") == .editable)
        #expect(EditableFocus.classify(role: "AXButton") == .noField)
        #expect(EditableFocus.classify(role: "AXStaticText") == .noField)
        #expect(EditableFocus.classify(role: "AXStaticText", hasEditableSignal: true) == .editable)
        #expect(EditableFocus.classify(role: "AXWebArea", publishesCaret: false) == .noField)
        #expect(EditableFocus.classify(role: "AXWebArea", publishesCaret: true) == .unknown)
        #expect(EditableFocus.classify(role: "AXWebArea", publishesCaret: false, hasEditableSignal: true) == .editable)
        #expect(EditableFocus.classify(role: "AXGroup", publishesCaret: false) == .unknown)
        #expect(EditableFocus.classify(role: "AXGroup", publishesCaret: true) == .unknown)
        // v7 measured shape (Windscribe): the focused element is the window
        // itself and publishes no caret — nothing inside the app has focus,
        // so the gate diverts before any paste is posted.
        #expect(EditableFocus.classify(role: "AXWindow", publishesCaret: false) == .noField)
        #expect(EditableFocus.classify(role: "AXWindow", publishesCaret: true) == .unknown)
        #expect(EditableFocus.classify(role: nil) == .unknown)
        #expect(EditableFocus.classify(role: "AXTextField", pidMatches: false) == .unknown)
        #expect(EditableFocus.classify(role: "AXButton", pidMatches: false) == .unknown)
        // Secure subrole (wire string pinned literally): a password field
        // refuses even though the role is text. Any other subrole — or
        // none — leaves the role verdict untouched.
        #expect(EditableFocus.classify(role: "AXTextField", subrole: "AXSecureTextField") == .secureField)
        #expect(EditableFocus.classify(role: "AXTextArea", subrole: "AXSecureTextField") == .secureField)
        #expect(EditableFocus.classify(role: "AXTextField", subrole: "AXUsernameField") == .editable)
        #expect(EditableFocus.classify(role: "AXTextField") == .editable)
        #expect(EditableFocus.classify(role: "AXButton", subrole: "AXSecureTextField") == .noField)
        #expect(LiveFocusCheck.timeoutNanoseconds == 700_000_000)
    }

    @Test func focusErrorMapping() {
        // v6: no-value means "the app did not answer", not "nothing is
        // editable" — measured on a live Claude composer (-25212). It
        // diverts only for desktop shells, where no field is the truth.
        #expect(EditableFocus.verdictForFocusError(.noValue) == .unknown)
        #expect(EditableFocus.verdictForFocusError(.noValue, bundleID: "com.apple.finder") == .noField)
        #expect(EditableFocus.verdictForFocusError(.noValue, bundleID: "com.apple.dock") == .noField)
        #expect(EditableFocus.verdictForFocusError(.failure) == .unknown)
        #expect(EditableFocus.verdictForFocusError(.invalidUIElement) == .unknown)
        #expect(EditableFocus.verdictForFocusError(.apiDisabled) == .unknown)
        #expect(EditableFocus.verdictForFocusError(.cannotComplete) == .unknown)
    }

    @Test func noEditableFocusDivertsPreClipboard() async {
        // Finder/desktop shape: focus with nowhere to paste diverts before
        // the clipboard is touched and posts nothing — recovery owns it.
        let board = scratchBoard()
        board.clearContents()
        board.setString("mine", forType: .string)
        let before = board.changeCount
        let hid = HookCount()
        let service = RealTextInsertion(
            events: scriptedEvents(postedHID: { hid.bump() }),
            timings: fastTimings(), pasteboard: board,
            focusCheck: StubFocusCheck(verdict: .noField)
        )
        #expect(await service.insert("void words", into: anyTarget()) == .noEditableField)
        #expect(board.changeCount == before)
        #expect(board.string(forType: .string) == "mine")
        #expect(board.string(forType: PasteboardReceipt.markerType) == nil)
        #expect(hid.count == 0)
    }

    @Test func unknownFocusTakesLegacyPath() async {
        // AX error/timeout must never regress insertion: unknown proceeds
        // through the full legacy path (write → verify → post).
        let board = scratchBoard()
        board.clearContents()
        board.setString("mine", forType: .string)
        let hid = HookCount()
        let service = RealTextInsertion(
            events: scriptedEvents(postedHID: { hid.bump() }),
            timings: fastTimings(restore: 0), pasteboard: board,
            focusCheck: StubFocusCheck(verdict: .unknown)
        )
        #expect(await service.insert("legacy words", into: anyTarget()) == .inserted)
        #expect(hid.count == 1)
    }

    // MARK: - replaceLast (swap/undo flows): same fail-closed contract as
    // insert, with the undo step first. Reasons name the replacement; the
    // clipboard is untouched on every refusal.

    @Test func replaceUntrustedRefusesUntouched() async {
        let board = scratchBoard()
        board.clearContents()
        board.setString("mine", forType: .string)
        let before = board.changeCount
        let hid = HookCount()
        let undo = HookCount()
        var events = scriptedEvents(trusted: false, postedHID: { hid.bump() })
        events.postUndo = { undo.bump(); return true }
        let service = RealTextInsertion(
            events: events, timings: fastTimings(), pasteboard: board
        )
        let result = await service.replaceLast("new words", into: anyTarget())
        guard case .recoverableFailure(let reason) = result else {
            Issue.record("expected recoverableFailure, got \(result)")
            return
        }
        #expect(reason.contains("Nothing was changed"))
        #expect(board.changeCount == before)
        #expect(undo.count == 0)
        #expect(hid.count == 0)
    }

    @Test func replaceSecureFieldRefusesUntouched() async {
        let board = scratchBoard()
        board.clearContents()
        board.setString("mine", forType: .string)
        let before = board.changeCount
        let hid = HookCount()
        let undo = HookCount()
        var events = scriptedEvents(postedHID: { hid.bump() })
        events.postUndo = { undo.bump(); return true }
        let service = RealTextInsertion(
            events: events, timings: fastTimings(), pasteboard: board,
            focusCheck: StubFocusCheck(verdict: .secureField)
        )
        let result = await service.replaceLast("secret words", into: anyTarget())
        guard case .recoverableFailure(let reason) = result else {
            Issue.record("expected recoverableFailure, got \(result)")
            return
        }
        #expect(reason.contains("password"))
        #expect(board.changeCount == before)
        #expect(undo.count == 0)
        #expect(hid.count == 0)
    }

    @Test func replaceHappyPathUndoesThenPastes() async {
        let board = scratchBoard()
        board.clearContents()
        board.setString("mine", forType: .string)
        let hid = HookCount()
        let undo = HookCount()
        var events = scriptedEvents(postedHID: { hid.bump() })
        events.postUndo = { undo.bump(); return true }
        let service = RealTextInsertion(
            events: events, timings: fastTimings(restore: 0), pasteboard: board,
            focusCheck: StubFocusCheck(verdict: .editable)
        )
        #expect(await service.replaceLast("new words", into: anyTarget()) == .inserted)
        #expect(undo.count == 1)
        #expect(hid.count == 1)
        #expect(board.string(forType: .string) == "new words")
        #expect(board.string(forType: PasteboardReceipt.markerType) != nil)
    }

    @Test func replaceUndoFailureChangesNothing() async {
        // Undo keystroke could not be created: the original stands, the
        // clipboard is untouched, and no paste is attempted.
        let board = scratchBoard()
        board.clearContents()
        board.setString("mine", forType: .string)
        let before = board.changeCount
        let hid = HookCount()
        var events = scriptedEvents(postedHID: { hid.bump() })
        events.postUndo = { false }
        let service = RealTextInsertion(
            events: events, timings: fastTimings(), pasteboard: board,
            focusCheck: StubFocusCheck(verdict: .editable)
        )
        let result = await service.replaceLast("new words", into: anyTarget())
        guard case .recoverableFailure(let reason) = result else {
            Issue.record("expected recoverableFailure, got \(result)")
            return
        }
        #expect(reason.contains("Nothing was changed"))
        #expect(board.changeCount == before)
        #expect(board.string(forType: .string) == "mine")
        #expect(hid.count == 0)
    }

    @Test func replaceFocusRaceRestoresSynchronously() async {
        // Focus was never on the target (locked screen, fast switcher):
        // undo fires first (gates passed), then the pre-post race guard
        // refuses and the clipboard is restored on the spot — the
        // replacement never lands in the wrong app. Deterministic: the
        // frontmost PID is a constant mismatch (existing race-test pattern).
        let board = scratchBoard()
        board.clearContents()
        board.setString("mine", forType: .string)
        let hid = HookCount()
        let undo = HookCount()
        var events = scriptedEvents(
            frontmostPID: { 11111 },
            postedHID: { hid.bump() }
        )
        events.postUndo = { undo.bump(); return true }
        let service = RealTextInsertion(
            events: events, timings: fastTimings(), pasteboard: board,
            focusCheck: StubFocusCheck(verdict: .editable)
        )
        let result = await service.replaceLast("new words", into: anyTarget())
        guard case .recoverableFailure = result else {
            Issue.record("expected recoverableFailure, got \(result)")
            return
        }
        #expect(undo.count == 0)
        #expect(hid.count == 0)
        #expect(board.string(forType: .string) == "mine")
    }

    // MARK: - replaceSelection (E2 transforms): plain paste over the live
    // selection — no undo step (unlike replaceLast). Same fail-closed
    // gates; failure words are selection-honest ("stands as it was").

    @Test func replaceSelectionUntrustedRefusesUntouched() async {
        let board = scratchBoard()
        board.clearContents()
        board.setString("mine", forType: .string)
        let before = board.changeCount
        let hid = HookCount()
        let events = scriptedEvents(trusted: false, postedHID: { hid.bump() })
        let service = RealTextInsertion(
            events: events, timings: fastTimings(), pasteboard: board
        )
        let result = await service.replaceSelection("new words", into: anyTarget())
        guard case .recoverableFailure(let reason) = result else {
            Issue.record("expected recoverableFailure, got \(result)")
            return
        }
        #expect(reason.contains("stands as it was"))
        #expect(board.changeCount == before)
        #expect(hid.count == 0)
    }

    @Test func replaceSelectionSecureFieldRefusesUntouched() async {
        let board = scratchBoard()
        board.clearContents()
        board.setString("mine", forType: .string)
        let before = board.changeCount
        let hid = HookCount()
        let events = scriptedEvents(postedHID: { hid.bump() })
        let service = RealTextInsertion(
            events: events, timings: fastTimings(), pasteboard: board,
            focusCheck: StubFocusCheck(verdict: .secureField)
        )
        let result = await service.replaceSelection("secret words", into: anyTarget())
        guard case .recoverableFailure(let reason) = result else {
            Issue.record("expected recoverableFailure, got \(result)")
            return
        }
        #expect(reason.contains("password"))
        #expect(board.changeCount == before)
        #expect(hid.count == 0)
    }

    @Test func replaceSelectionFocusRaceRefusesUntouched() async {
        // Frontmost left the target pre-post: the guarded tail refuses and
        // restores on the spot — the replacement never lands elsewhere.
        let board = scratchBoard()
        board.clearContents()
        board.setString("mine", forType: .string)
        let hid = HookCount()
        let events = scriptedEvents(
            frontmostPID: { 11111 },
            postedHID: { hid.bump() }
        )
        let service = RealTextInsertion(
            events: events, timings: fastTimings(), pasteboard: board,
            focusCheck: StubFocusCheck(verdict: .editable)
        )
        let result = await service.replaceSelection("new words", into: anyTarget())
        guard case .recoverableFailure(let reason) = result else {
            Issue.record("expected recoverableFailure, got \(result)")
            return
        }
        #expect(reason.contains("stands as it was"))
        #expect(hid.count == 0)
        #expect(board.string(forType: .string) == "mine")
    }

    @Test func replaceSelectionHappyPathPastesOnce() async {
        let board = scratchBoard()
        board.clearContents()
        board.setString("mine", forType: .string)
        let hid = HookCount()
        let events = scriptedEvents(postedHID: { hid.bump() })
        let service = RealTextInsertion(
            events: events, timings: fastTimings(restore: 0), pasteboard: board,
            focusCheck: StubFocusCheck(verdict: .editable)
        )
        #expect(await service.replaceSelection("new words", into: anyTarget()) == .inserted)
        #expect(hid.count == 1)
        #expect(board.string(forType: .string) == "new words")
    }

    // MARK: - Delivery truth (v7)

    /// Fast gates with a small, real delivery budget so the not-landed path
    /// reaches its final comparison without a 300 ms wait.
    private func deliveryTimings(budget: UInt64 = 5_000_000) -> InsertionTimings {
        InsertionTimings(
            prePasteDelay: 0,
            verifyBudget: 10_000_000,
            verifyPoll: 1_000_000,
            restoreDelay: 5_000_000,
            modifierTimeout: 0,
            modifierPoll: 0,
            reactivateSettle: 0,
            readyBudget: 0,
            readyPoll: 0,
            deliveryBudget: budget,
            deliveryPerKB: 0,
            deliveryBudgetCap: budget,
            deliveryPoll: 1_000_000,
            keyStep: 0
        )
    }

    /// The caret moving is the only success proof. One post, and the
    /// clipboard goes back at once because the app has already read it.
    @Test func landedCaretPostsOnceAndRestoresImmediately() async {
        let board = scratchBoard()
        board.clearContents()
        board.setString("mine", forType: .string)
        let hid = HookCount()
        let before = CaretSample(location: 0, length: 0, characters: 0)
        let after = CaretSample(location: 8, length: 0, characters: 8)
        let box = CaretBox(before)
        let service = RealTextInsertion(
            events: scriptedEvents(postedHID: { hid.bump(); box.set(after) }),
            timings: deliveryTimings(), pasteboard: board,
            focusCheck: StubFocusCheck(verdict: .editable),
            deliveryCheck: StubDeliveryCheck(scripted: DeliveryProbe(
                initial: before, read: { box.current }, stillFocused: { true }
            ))
        )
        #expect(await service.insert("dictated", into: anyTarget()) == .inserted)
        #expect(hid.count == 1)
        var restored = false
        for _ in 0..<100 {
            try? await Task.sleep(nanoseconds: 2_000_000)
            if board.string(forType: .string) == "mine" { restored = true; break }
        }
        #expect(restored)
    }

    /// Same element, nothing moved: the app got the keystroke and refused
    /// it. Fail honestly, once, with the transcript recoverable.
    @Test func unchangedCaretFailsRecoverablyAfterOnePost() async {
        let board = scratchBoard()
        let hid = HookCount()
        let sample = CaretSample(location: 3, length: 0, characters: 3)
        let service = RealTextInsertion(
            events: scriptedEvents(postedHID: { hid.bump() }),
            timings: deliveryTimings(), pasteboard: board,
            focusCheck: StubFocusCheck(verdict: .editable),
            deliveryCheck: StubDeliveryCheck(scripted: DeliveryProbe(
                initial: sample, read: { sample }, stillFocused: { true }
            ))
        )
        let result = await service.insert("dictated", into: anyTarget())
        guard case .recoverableFailure(let reason) = result else {
            Issue.record("expected recoverableFailure, got \(result)")
            return
        }
        #expect(reason.contains("did not appear"))
        #expect(reason.contains("posted once"))
        #expect(hid.count == 1)
    }

    /// Web editors publish no caret range (Muse's composer is an AXButton).
    /// No signal is not failure: the pre-v7 result stands.
    @Test func noSignalStillReportsInserted() async {
        let board = scratchBoard()
        let hid = HookCount()
        let service = RealTextInsertion(
            events: scriptedEvents(postedHID: { hid.bump() }),
            timings: deliveryTimings(), pasteboard: board,
            focusCheck: StubFocusCheck(verdict: .unknown),
            deliveryCheck: StubDeliveryCheck(scripted: .unavailable)
        )
        #expect(await service.insert("dictated", into: anyTarget()) == .inserted)
        #expect(hid.count == 1)
    }

    /// A terminal publishes a selection-only caret and a cached character
    /// count. The probe is skipped outright, so the stale sample cannot
    /// become the false "not delivered" that opened the catcher.
    @Test func caretOpaqueTerminalSkipsProbeAndReportsInserted() async {
        let board = scratchBoard()
        board.clearContents()
        board.setString("mine", forType: .string)
        let hid = HookCount()
        let probes = HookCount()
        let sample = CaretSample(location: 0, length: 0, characters: 0)
        let service = RealTextInsertion(
            events: scriptedEvents(postedHID: { hid.bump() }),
            timings: deliveryTimings(), pasteboard: board,
            focusCheck: StubFocusCheck(verdict: .editable),
            deliveryCheck: RecordingDeliveryCheck(calls: probes, scripted: DeliveryProbe(
                initial: sample, read: { sample }, stillFocused: { true }
            ))
        )
        #expect(await service.insert("dictated", into: ghosttyTarget()) == .inserted)
        #expect(probes.count == 0, "the caret question must never be asked in a terminal")
        #expect(hid.count == 1)
        var restored = false
        for _ in 0..<100 {
            try? await Task.sleep(nanoseconds: 2_000_000)
            if board.string(forType: .string) == "mine" { restored = true; break }
        }
        #expect(restored)
    }

    /// The exemption is exact: an ordinary app still asks the caret question
    /// and still fails honestly when nothing moved.
    @Test func verifiableAppStillProbesAndFailsWhenCaretDoesNotMove() async {
        let board = scratchBoard()
        let probes = HookCount()
        let sample = CaretSample(location: 3, length: 0, characters: 3)
        let service = RealTextInsertion(
            events: scriptedEvents(),
            timings: deliveryTimings(), pasteboard: board,
            focusCheck: StubFocusCheck(verdict: .editable),
            deliveryCheck: RecordingDeliveryCheck(calls: probes, scripted: DeliveryProbe(
                initial: sample, read: { sample }, stillFocused: { true }
            ))
        )
        let result = await service.insert("dictated", into: anyTarget())
        guard case .recoverableFailure = result else {
            Issue.record("expected recoverableFailure, got \(result)")
            return
        }
        #expect(probes.count == 1)
    }

    /// A synthetic post the OS will not deliver is refused before the
    /// clipboard is touched — never reported as an insert.
    @Test func postingBlockedRefusesBeforeClipboard() async {
        let board = scratchBoard()
        board.clearContents()
        let hid = HookCount()
        let service = RealTextInsertion(
            events: scriptedEvents(
                postingAuthorized: false, postedHID: { hid.bump() }
            ),
            timings: deliveryTimings(), pasteboard: board,
            focusCheck: StubFocusCheck(verdict: .editable)
        )
        let result = await service.insert("dictated", into: anyTarget())
        guard case .recoverableFailure(let reason) = result else {
            Issue.record("expected recoverableFailure, got \(result)")
            return
        }
        #expect(reason.contains("synthetic keystrokes"))
        #expect(hid.count == 0)
        #expect(board.string(forType: .string) == nil)
    }

    /// Retry uses the same verification: "posted" must mean proven.
    @Test func retryReportsNotDeliveredWhenCaretDoesNotMove() async {
        guard NSWorkspace.shared.frontmostApplication != nil else { return }
        let board = scratchBoard()
        let sample = CaretSample(location: 0, length: 0, characters: 0)
        let service = RealTextInsertion(
            events: scriptedEvents(), timings: deliveryTimings(), pasteboard: board,
            focusCheck: StubFocusCheck(verdict: .editable),
            deliveryCheck: StubDeliveryCheck(scripted: DeliveryProbe(
                initial: sample, read: { sample }, stillFocused: { true }
            ))
        )
        #expect(await service.retryPostToFrontmost("dictated") == .notDelivered)
    }

    // MARK: - Hygiene, ownership, honest replace copy, retry & modifier conversion

    @Test func clipboardWriteTagsTransientAndAutoGenerated() async {
        let board = scratchBoard()
        let service = RealTextInsertion(
            events: scriptedEvents(),
            timings: fastTimings(restore: 300_000_000),
            pasteboard: board,
            focusCheck: StubFocusCheck(verdict: .editable),
            deliveryCheck: StubDeliveryCheck(scripted: .unavailable)
        )
        #expect(await service.insert("dictated", into: anyTarget()) == .inserted)
        #expect(board.data(forType: PasteboardReceipt.transientType) == Data())
        #expect(board.data(forType: PasteboardReceipt.autoGeneratedType) == Data())
    }

    @Test func earlyFailureRestoreDoesNotClobberConcurrentUserCopy() async {
        let board = scratchBoard()
        board.clearContents()
        board.setString("old", forType: .string)
        let box = CaretBox(nil)
        _ = box
        final class BoardRef: @unchecked Sendable {
            let board: NSPasteboard
            init(_ board: NSPasteboard) { self.board = board }
        }
        let boardRef = BoardRef(board)
        var events = scriptedEvents(frontmostPID: { 99999 })
        // User copies something else right when postPaste runs (and post fails).
        events.postPaste = {
            boardRef.board.clearContents()
            boardRef.board.setString("user copy", forType: .string)
            return false
        }
        let service = RealTextInsertion(
            events: events,
            timings: fastTimings(),
            pasteboard: board,
            focusCheck: StubFocusCheck(verdict: .editable),
            deliveryCheck: StubDeliveryCheck(scripted: .unavailable)
        )
        let result = await service.insert("dictated", into: anyTarget())
        guard case .recoverableFailure = result else {
            Issue.record("expected recoverableFailure, got \(result)")
            return
        }
        // Concurrent user copy must survive — early failure must NOT restore "old".
        #expect(board.string(forType: .string) == "user copy")
    }

    @Test func replaceFailureAfterUndoHonestlyWarnsAboutRedo() async {
        let board = scratchBoard()
        let target = anyTarget()
        let targetPID = target.processIdentifier
        let undoRan = HookCount()
        var events = scriptedEvents(frontmostPID: { undoRan.count == 0 ? targetPID : 11111 })
        events.postUndo = { undoRan.bump(); return true }
        let service = RealTextInsertion(
            events: events,
            timings: fastTimings(),
            pasteboard: board,
            focusCheck: StubFocusCheck(verdict: .editable)
        )
        let result = await service.replaceLast("new words", into: target)
        guard case .recoverableFailure(let reason) = result else {
            Issue.record("expected recoverableFailure, got \(result)")
            return
        }
        #expect(reason.contains("⌘⇧Z"))
        #expect(!reason.contains("the original text stands"))
    }

    @Test func retryRefusesWhenOtoIsFrontmost() async {
        let board = scratchBoard()
        let hid = HookCount()
        let service = RealTextInsertion(
            events: scriptedEvents(otoFrontmost: { true }, postedHID: { hid.bump() }),
            timings: fastTimings(),
            pasteboard: board
        )
        #expect(await service.retryPostToFrontmost("kept words") == .refusedOtoFrontmost)
        #expect(hid.count == 0)
    }

    @Test func retryFocusChangedWhenAppSwitchesMidProbe() async {
        let board = scratchBoard()
        board.clearContents()
        board.setString("mine", forType: .string)
        let hid = HookCount()
        let pidReads = HookCount()
        // Frontmost at retry start (99999), switched away by the re-verify
        // after the clipboard/delivery probes (22222) — Oto never frontmost.
        let service = RealTextInsertion(
            events: scriptedEvents(
                frontmostPID: {
                    pidReads.bump()
                    return pidReads.count == 1 ? 99999 : 22222
                },
                postedHID: { hid.bump() }
            ),
            timings: fastTimings(),
            pasteboard: board,
            deliveryCheck: StubDeliveryCheck(scripted: .unavailable)
        )
        #expect(await service.retryPostToFrontmost("kept words") == .focusChanged)
        #expect(hid.count == 0)
        // Fail-closed exit restores the user's clipboard while still owned.
        #expect(board.string(forType: .string) == "mine")
    }

    @Test func retryDrainsHeldModifiersBeforePosting() async {
        let board = scratchBoard()
        let checks = HookCount()
        var events = scriptedEvents()
        events.currentModifiers = {
            checks.bump()
            return checks.count <= 2 ? [.command] : []
        }
        var timings = fastTimings(restore: 0)
        timings.modifierTimeout = 200_000_000
        timings.modifierPoll = 1_000_000
        let service = RealTextInsertion(
            events: events,
            timings: timings,
            pasteboard: board,
            deliveryCheck: StubDeliveryCheck(scripted: .unavailable)
        )
        #expect(await service.retryPostToFrontmost("kept words") == .posted)
        #expect(checks.count >= 3)
    }

    @Test func cgEventFlagsConvertToNSEventModifierFlags() {
        let all = InsertionEvents.modifierFlags(
            from: [.maskCommand, .maskShift, .maskAlternate, .maskControl, .maskSecondaryFn]
        )
        #expect(all.contains(.command))
        #expect(all.contains(.shift))
        #expect(all.contains(.option))
        #expect(all.contains(.control))
        #expect(all.contains(.function))
        #expect(InsertionEvents.modifierFlags(from: []).isEmpty)
    }
}
