//
//  ShortcutRecorder.swift
//  Oto
//
//  Created by Daniel Girma on 19/09/2026.
//

import AppKit
import Carbon.HIToolbox
import Foundation

/// Recorder validation outcome. The old value is preserved on every path
/// except a fully valid, conflict-cleared capture (07 §5.2 + 10_NEXT_STEP).
enum RecorderOutcome: Equatable, Sendable {
    /// Escape or blur without capture: keep old, no message.
    case cancelled
    /// Delete/backspace with empty modifiers: clear to unassigned.
    case cleared
    /// Invalid (modifier-only, plain letter, bare shift): keep old + beep.
    /// The reason names the case so the UI can explain instead of beeping.
    case invalid(reason: RecorderInvalidReason)
    /// Valid combo captured; conflicts listed for the UI to present.
    case captured(modifiers: UInt32, keyCode: UInt32, conflicts: [RecorderConflict])
    /// Bare fn arrived as keyDown (code 63, external keyboards): no
    /// flagsChanged ever fires, so the flags path can't arm. Stage
    /// exactly like a flags capture via `onCaptureModifier`.
    case captureModifier(code: UInt16)

    // Explicit: compared in tests from nonisolated contexts (Swift 6).
    nonisolated static func == (lhs: RecorderOutcome, rhs: RecorderOutcome) -> Bool {
        switch (lhs, rhs) {
        case (.cancelled, .cancelled), (.cleared, .cleared):
            return true
        case (.invalid(let a), .invalid(let b)):
            return a == b
        case (.captured(let lm, let lk, let lc), .captured(let rm, let rk, let rc)):
            return lm == rm && lk == rk && lc == rc
        case (.captureModifier(let a), .captureModifier(let b)):
            return a == b
        default:
            return false
        }
    }
}

/// Why a capture was refused. One concise UI line per case (§capsule).
enum RecorderInvalidReason: Equatable, Sendable {
    /// Bare key with no usable modifier: would fire while typing.
    case plainKey
    /// Shift (only) held: unusable as a combination on its own.
    case modifiersOnly
    /// Two bare modifiers, no letter: a hold tracks exactly one key.
    case chordOnly

    // Explicit: compared in tests from nonisolated contexts (Swift 6).
    nonisolated static func == (lhs: RecorderInvalidReason, rhs: RecorderInvalidReason) -> Bool {
        switch (lhs, rhs) {
        case (.plainKey, .plainKey), (.modifiersOnly, .modifiersOnly), (.chordOnly, .chordOnly):
            return true
        default:
            return false
        }
    }

    nonisolated var message: String {
        switch self {
        case .plainKey:
            return "Letters need a modifier, or they'd fire while you type."
        case .modifiersOnly:
            return "Shift alone never works — add another key, or pick a bare key in presets."
        case .chordOnly:
            return "One key at a time — chords need a letter."
        }
    }
}

/// Bare-modifier capture for the recorder: a lone modifier press+release
/// stages a `modifierHold` (bare modifiers emit `flagsChanged`, never
/// keyDown — a keyDown-only monitor is deaf to them, which read as
/// "not accepting"). Pure state machine; the view wires it thinly.
/// A second distinct modifier while armed refuses immediately (a hold
/// tracks exactly one key — silently dropping one would lie); any keyDown
/// disarms (Escape/Delete/combo priority is checked first, as today).
/// Untrackable codes (CapsLock has no CGEvent flag) fall through to the
/// normal classify path, which refuses them honestly.
/// Second arrival shape: some keyboards deliver bare fn as `keyDown`
/// (code 63) with no `flagsChanged` at all — `classify` routes that to
/// `.captureModifier`, the same staging as a flags capture.
struct FlagsCaptureState: Equatable, Sendable {
    private var armed: UInt16?

    enum Outcome: Equatable, Sendable {
        case none
        case capture(code: UInt16)
        case chord

        nonisolated static func == (lhs: Outcome, rhs: Outcome) -> Bool {
            switch (lhs, rhs) {
            case (.none, .none), (.chord, .chord):
                return true
            case (.capture(let a), .capture(let b)):
                return a == b
            default:
                return false
            }
        }
    }

    /// Normalizes Apple Silicon / external keyboard Globe (`179`) to canonical
    /// `kVK_Function` (`63`) so stored triggers, keycaps, and `holdSlots` agree.
    private nonisolated static func normalizeCode(_ code: UInt16) -> UInt16 {
        code == UInt16(HIDEventMonitor.globeKeyCode) ? UInt16(kVK_Function) : code
    }

    nonisolated mutating func stepFlagsDown(code: UInt16) -> Outcome {
        let canonical = Self.normalizeCode(code)
        guard ModifierHoldState.flag(for: canonical) != nil else { return .none }
        if let current = armed {
            guard current != canonical else { return .none }
            armed = nil
            return .chord
        }
        armed = canonical
        return .none
    }

    nonisolated mutating func stepFlagsUp(code: UInt16) -> Outcome {
        let canonical = Self.normalizeCode(code)
        guard armed == canonical else { return .none }
        armed = nil
        return .capture(code: canonical)
    }

    /// Any keyDown ends a pending arm (the combo path owns the gesture).
    nonisolated mutating func stepKeyDown() {
        armed = nil
    }

    nonisolated mutating func reset() {
        armed = nil
    }
}

extension FlagsCaptureState {
    /// NSEvent modifier-flag family for a key code: press = flags contain
    /// it, release = they don't. Pure (the view reads `event.keyCode` +
    /// `event.modifierFlags` and feeds the state machine above).
    nonisolated static func nsFlag(for keyCode: UInt16) -> NSEvent.ModifierFlags? {
        switch Int(keyCode) {
        case kVK_Shift, kVK_RightShift: return .shift
        case kVK_Command, kVK_RightCommand: return .command
        case kVK_Option, kVK_RightOption: return .option
        case kVK_Control, kVK_RightControl: return .control
        case kVK_Function, Int(HIDEventMonitor.globeKeyCode): return .function
        default: return nil
        }
    }
}

/// A conflict the UI must present before saving (policy: system WARNS,
/// sandboxed-disallowed BLOCKS — from the 3.1.0 reference `ConflictPolicy`,
/// Oto-owned). Note: no menu-item check — Oto cannot enumerate other apps'
/// menus, and its own menu is trivial, so that branch was dead in
/// production (audit D4) and is gone rather than kept as theater.
enum RecorderConflict: Equatable, Sendable {
    case systemShortcut
    case disallowed(reason: String)

    // Explicit: compared in tests and UI copy from any domain (Swift 6).
    nonisolated static func == (lhs: RecorderConflict, rhs: RecorderConflict) -> Bool {
        switch (lhs, rhs) {
        case (.systemShortcut, .systemShortcut):
            return true
        case (.disallowed(let a), .disallowed(let b)):
            return a == b
        default:
            return false
        }
    }
}

/// Pure recorder rules: NSEvent → outcome. No monitors, no side effects —
/// exhaustively unit-tested. The view owns the local key-down monitor and
/// feeds events here; global registration is suspended while listening
/// (dispatch owns that).
enum ShortcutRecorderRules: Sendable {
    /// Pure NSEvent → outcome mapping: `nonisolated` (Swift 6).
    nonisolated static func classify(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        systemShortcuts: [(keyCode: Int, modifiers: Int)]
    ) -> RecorderOutcome {
        let relevant = modifiers.intersection([.command, .shift, .option, .control])

        // Escape with no modifiers: cancel, keep old.
        if keyCode == UInt16(kVK_Escape), relevant.isEmpty {
            return .cancelled
        }

        // Delete with no modifiers: clear to unassigned.
        if keyCode == UInt16(kVK_Delete) || keyCode == UInt16(kVK_ForwardDelete),
           relevant.isEmpty
        {
            return .cleared
        }

        // Bare fn / Globe as keyDown (code 63 or 179, external keyboards): no
        // flagsChanged ever fires on these devices, so the flags path
        // can't arm. Stage exactly like a flags capture. Bare only —
        // with other modifiers held, fall through to the combo path
        // unchanged below.
        if (keyCode == UInt16(kVK_Function) || keyCode == UInt16(HIDEventMonitor.globeKeyCode)), relevant.isEmpty {
            return .captureModifier(code: UInt16(kVK_Function))
        }

        // A combo needs a real modifier (shift alone never works) or a
        // function key. Bare modifiers are held via the modifier-hold
        // path, never recorded as combos: invalid keeps the old value.
        let isFunction = Self.functionKeyCodes.contains(keyCode)
        let hasRealModifier = !relevant.subtracting([.shift, .function]).isEmpty
        guard hasRealModifier || isFunction else {
            return .invalid(reason: relevant.isEmpty ? .plainKey : .modifiersOnly)
        }

        let carbon = relevant.carbonMask
        var conflicts: [RecorderConflict] = []

        if systemShortcuts.contains(where: { $0.keyCode == Int(keyCode) && $0.modifiers == carbon }) {
            conflicts.append(.systemShortcut)
        }
        if isReservedSystemCombo(modifiers: carbon, keyCode: keyCode) {
            conflicts.append(.disallowed(reason: "Reserved by the system on this macOS version."))
        }
        return .captured(modifiers: UInt32(carbon), keyCode: UInt32(keyCode), conflicts: conflicts)
    }

    /// F1–F12 key codes for the bare-shift exception. Explicit list —
    /// no range tricks (a malformed range traps the whole test runner).
    nonisolated static var functionKeyCodes: Set<UInt16> {
        [
            UInt16(kVK_F1), UInt16(kVK_F2), UInt16(kVK_F3),
            UInt16(kVK_F4), UInt16(kVK_F5), UInt16(kVK_F6),
            UInt16(kVK_F7), UInt16(kVK_F8), UInt16(kVK_F9),
            UInt16(kVK_F10), UInt16(kVK_F11), UInt16(kVK_F12),
        ]
    }

    /// Combos the system reserves regardless of sandbox state (Spotlight
    /// ⌘Space, Siri/dictation system keys, lock-screen class combos).
    /// Conservative best-effort list; device-matrix findings extend it,
    /// never shrink validation silently. (Was `isDisallowedInSandbox` —
    /// renamed when the app went unsandboxed; the reservation is a
    /// system property, not a sandbox one.)
    nonisolated static func isReservedSystemCombo(modifiers: Int, keyCode: UInt16) -> Bool {
        // Spotlight (⌘Space), system window/app controls (⌘Q/⌘W/⌘Tab), and
        // Oto's own clipboard/undo keys (⌘V/⌘C/⌘Z) must never be hijacked.
        if modifiers == CarbonModifiers.command {
            switch keyCode {
            case UInt16(kVK_Space),
                 UInt16(kVK_ANSI_V),
                 UInt16(kVK_ANSI_C),
                 UInt16(kVK_ANSI_Z),
                 UInt16(kVK_ANSI_Q),
                 UInt16(kVK_ANSI_W),
                 UInt16(kVK_Tab):
                return true
            default:
                break
            }
        }
        return false
    }
}

/// What macOS does with the fn key, read live (not guessed). The
/// value→meaning table is undocumented by Apple — pinned from the live
/// matrix (user round 2026-10-01: Do Nothing=0, Input Source=1,
/// Emoji=2, Dictation=3). Any unconfirmed integer stays `.unknown`.
/// Pure + injectable (pass an isolated suite in tests; the HIToolbox
/// domain live).
enum SystemFnUsage: Equatable, Sendable {
    /// Unreadable, absent, wrong-typed, or not-yet-mapped: conservative
    /// copy always.
    case unknown
    /// "Press fn key to…": Show Emoji & Symbols (2), Start Dictation
    /// (3), Change Input Source (1), Do Nothing (0).
    case emoji
    case dictation
    case inputSource
    case none

    nonisolated static let domain = "com.apple.HIToolbox"
    nonisolated static let key = "AppleFnUsageType"

    /// Read-only, never mutated: Oto adapts copy to the system, never
    /// the system to Oto.
    nonisolated static func read(defaults: UserDefaults? = UserDefaults(suiteName: domain)) -> SystemFnUsage {
        guard let value = defaults?.object(forKey: key) as? Int else { return .unknown }
        switch value {
        case 2: return .emoji
        case 3: return .dictation
        case 1: return .inputSource
        case 0: return .none
        default: return .unknown
        }
    }

    /// Double-tap-row fn caption for a usage. Conversion is structurally
    /// impossible for fn, so every line names what works instead: who
    /// owns quick taps (per the matrix), and that double-tap needs a
    /// non-fn hold key.
    nonisolated static func caption(for usage: SystemFnUsage) -> String {
        switch usage {
        case .emoji:
            return "Quick fn taps open macOS Emoji — double-tap needs a key macOS doesn't own."
        case .dictation:
            return "Quick fn taps start macOS Dictation — double-tap needs a key macOS doesn't own."
        case .inputSource:
            return "Quick fn taps switch input source — double-tap needs a key macOS doesn't own."
        case .none:
            return "fn is free on this Mac — instant hold and double-tap both work."
        case .unknown:
            return "Double-tap needs a key macOS doesn't own — any hold key but fn works."
        }
    }
}
