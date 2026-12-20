//
//  TextInsertionService.swift
//  Oto
//
//  Created by Daniel Girma on 19/09/2026.
//

import Foundation

/// Narrow insertion seam. Real implementation (layered Accessibility +
/// clipboard insertion with change-count-guarded restore) lands in Phase 4.
/// Success is determined here — never by merely sending a paste event.
protocol TextInserting: Sendable {
    func insert(_ text: String, into target: TargetApplication) async -> InsertionResult
    /// Locale-aware insert: SmartSpacing's mid-sentence lowercasing is
    /// English-only (German capitalizes nouns mid-sentence). Default
    /// forwards to the locale-less insert for fakes/legacy callers.
    func insert(_ text: String, into target: TargetApplication, locale: Locale?) async -> InsertionResult
    /// Snippet-aware insert: voice-triggered snippets skip SmartSpacing's
    /// mid-sentence lowercasing & trailing-period stripping so saved URLs,
    /// emails, and signatures land verbatim.
    func insert(_ text: String, into target: TargetApplication, locale: Locale?, isSnippet: Bool) async -> InsertionResult
    /// Cancellation-aware insert: lets the coordinator abort before clipboard
    /// write or keystroke posting if cancel wins while `.inserting`.
    func insert(
        _ text: String,
        into target: TargetApplication,
        locale: Locale?,
        isSnippet: Bool,
        isCancelled: @escaping @Sendable () -> Bool
    ) async -> InsertionResult
    /// Actual post-SmartSpacing text from the most recent `.inserted` call,
    /// so `CorrectionWatcher` receives the exact text landed in the field.
    func lastInsertedText() async -> String?
    /// Guarded undo-last-paste + insert replacement (swap/undo flows). Same
    /// fail-closed contract as insert; reasons name the replacement. The
    /// undo step is unverifiable by nature — callers must only invoke it
    /// inside a strict window (seconds after their own paste, zero
    /// intervening input) where the undo top is near-certainly theirs.
    func replaceLast(_ text: String, into target: TargetApplication) async -> InsertionResult
    /// Selection replacement (E2 transforms): plain Cmd+V over the still-
    /// selected range — no undo step (the live selection IS the target).
    /// Same fail-closed contract as insert; failure reasons name the
    /// selection so the caller can report honestly.
    func replaceSelection(_ text: String, into target: TargetApplication) async -> InsertionResult
}

extension TextInserting {
    func insert(_ text: String, into target: TargetApplication, locale: Locale?) async -> InsertionResult {
        await insert(text, into: target)
    }

    func insert(_ text: String, into target: TargetApplication, locale: Locale?, isSnippet: Bool) async -> InsertionResult {
        await insert(text, into: target, locale: locale)
    }

    func insert(
        _ text: String,
        into target: TargetApplication,
        locale: Locale?,
        isSnippet: Bool,
        isCancelled: @escaping @Sendable () -> Bool
    ) async -> InsertionResult {
        if isCancelled() {
            return .recoverableFailure(reason: "Cancelled")
        }
        return await insert(text, into: target, locale: locale, isSnippet: isSnippet)
    }

    func lastInsertedText() async -> String? {
        nil
    }
}

/// Recording fake for Phase 1 coordinator tests. Asserts which target the
/// text went to; scriptable outcome including secure-field-style refusal.
actor FakeTextInsertion: TextInserting {
    /// Outcome returned by `insert`.
    var result: InsertionResult = .inserted

    private(set) var calls: [(text: String, target: TargetApplication)] = []

    /// When false, `insert()` suspends until `openInsertGate()` (audit:
    /// proves cancel-wins over in-flight insertion, the post-insert
    /// terminal window).
    private var insertGateOpen: Bool
    private var insertWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        result: InsertionResult = .inserted,
        insertGateOpen: Bool = true,
        replaceResult: InsertionResult = .inserted
    ) {
        self.result = result
        self.insertGateOpen = insertGateOpen
        self.replaceResult = replaceResult
    }

    func insert(_ text: String, into target: TargetApplication) async -> InsertionResult {
        calls.append((text: text, target: target))
        if !insertGateOpen {
            await withCheckedContinuation { continuation in
                insertWaiters.append(continuation)
            }
        }
        return result
    }

    /// Outcome returned by `replaceLast`.
    var replaceResult: InsertionResult = .inserted

    private(set) var replaceCalls: [(text: String, target: TargetApplication)] = []

    func replaceLast(_ text: String, into target: TargetApplication) async -> InsertionResult {
        replaceCalls.append((text: text, target: target))
        return replaceResult
    }

    /// Outcome returned by `replaceSelection`.
    var replaceSelectionResult: InsertionResult = .inserted

    private(set) var replaceSelectionCalls: [(text: String, target: TargetApplication)] = []

    func replaceSelection(_ text: String, into target: TargetApplication) async -> InsertionResult {
        replaceSelectionCalls.append((text: text, target: target))
        return replaceSelectionResult
    }

    /// Test-only outcome re-scripting mid-test.
    func setResult(_ result: InsertionResult) {
        self.result = result
    }

    /// Test-only outcome re-scripting mid-test (swap-then-revert-failure).
    func setReplaceResult(_ result: InsertionResult) {
        replaceResult = result
    }

    func openInsertGate() {
        insertGateOpen = true
        let waiters = insertWaiters
        insertWaiters = []
        for waiter in waiters {
            waiter.resume()
        }
    }

    /// Test-only visibility into what would have been inserted. Never logged.
    func lastText() async -> String? {
        calls.last?.text
    }
}
