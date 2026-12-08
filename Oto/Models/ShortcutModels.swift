//
//  ShortcutModels.swift
//  Oto
//
//  Created by Daniel Girma on 19/09/2026.
//

import AppKit
import Carbon.HIToolbox
import Foundation
import os

/// Physical key event, already normalized by a backend. Backends emit
/// values; they never decide session behavior (12 limit).
enum ShortcutEvent: Equatable, Sendable {
    // Explicit: compared in transition tests from any domain (Swift 6).
    nonisolated static func == (lhs: ShortcutEvent, rhs: ShortcutEvent) -> Bool {
        switch (lhs, rhs) {
        case (.keyDown(let a), .keyDown(let b)):
            return a == b
        case (.keyUp, .keyUp), (.monitorLost, .monitorLost), (.combinationBegan, .combinationBegan):
            return true
        default:
            return false
        }
    }

    /// Key/combo went down. `isRepeat` marks auto-repeat (never begins).
    case keyDown(isRepeat: Bool)
    /// The tracked key/combo was released.
    case keyUp
    /// The backend lost the trail (tap timeout, deactivation, revocation).
    /// Local pressed state resets; the coordinator owns the session outcome.
    case monitorLost
    /// Another key/mouse went down while this slot's bare modifier was held.
    /// Emitted once per press: the hold became a shortcut, so a live
    /// hold-to-talk session is discarded instead of being left to strand on
    /// a release the monitor will swallow.
    case combinationBegan
}

/// Transition out of the pure state machine. `begin`/`finish` map to one
/// coordinator call each; everything else is local bookkeeping.
enum ShortcutTransition: Equatable, Sendable {
    // Explicit: compared in transition tests from any domain (Swift 6).
    nonisolated static func == (lhs: ShortcutTransition, rhs: ShortcutTransition) -> Bool {
        switch (lhs, rhs) {
        case (.begin, .begin), (.finish, .finish), (.toggle, .toggle), (.ignore, .ignore), (.reset, .reset),
             (.cancel, .cancel):
            return true
        default:
            return false
        }
    }

    case begin
    case finish
    /// Stateless hands-free toggle: coordinator owns whether a session is
    /// currently running, eliminating local pressed-state desync.
    case toggle
    case ignore
    case reset
    /// Another key/mouse went down while this slot's bare modifier was held:
    /// the press was a shortcut, not dictation. Discard, never insert.
    case cancel
}

/// What the person holds. Carbon combos need a real key; bare modifiers
/// and function-row keys ride their own detectors (see monitors).
struct ShortcutTrigger: Equatable, Sendable, Codable {
    enum Kind: Equatable, Sendable, Codable {
        // Explicit: compared in tests/config diffing from any domain (Swift 6).
        nonisolated static func == (lhs: Kind, rhs: Kind) -> Bool {
            switch (lhs, rhs) {
            case (.modifierHold(let a), .modifierHold(let b)):
                return a == b
            case (.functionKey(let a), .functionKey(let b)):
                return a == b
            case (.combo(let am, let ak), .combo(let rm, let rk)):
                return am == rm && ak == rk
            case (.unassigned, .unassigned):
                return true
            default:
                return false
            }
        }

        /// Right/left Option (or another single modifier) held down.
        case modifierHold(keyCode: UInt16)
        /// Bare F-key or the Dictation key on the HID tap path.
        case functionKey(codes: Set<Int64>)
        /// Ordinary combo (modifiers + real key) on the Carbon path.
        case combo(modifiers: UInt32, keyCode: UInt32)
        /// No shortcut assigned (opt-in slot). Registers nothing, fires
        /// nothing, conflicts with nothing. The hands-free factory
        /// default: double-tap of the hold key is the always-on path.
        case unassigned
    }

    var kind: Kind
    var interaction: InteractionMode

    nonisolated static func == (lhs: ShortcutTrigger, rhs: ShortcutTrigger) -> Bool {
        lhs.kind == rhs.kind && lhs.interaction == rhs.interaction
    }

    static func defaultHoldToTalk() -> ShortcutTrigger {
        // Factory default: Right Option. Paired with the Cmd-digit
        // transform trio (different families ⇒ zero cross-fire, so factory
        // defaults satisfy Rule B). Side-specific HID code keeps the treaty
        // with left-side app shortcuts; double-tap still works (non-fn key).
        // Stored configs never migrate silently (advisory only).
        ShortcutTrigger(
            kind: .modifierHold(keyCode: UInt16(kVK_RightOption)),
            interaction: .holdToTalk
        )
    }

    static func dictationKeyHandsFree() -> ShortcutTrigger {
        ShortcutTrigger(
            kind: .functionKey(codes: [Int64(kVK_F5), 176]),
            interaction: .handsFree
        )
    }

    /// Empty hands-free slot: double-tap of the hold key is the always-on
    /// path; the toggle is strictly opt-in.
    static func unassignedHandsFree() -> ShortcutTrigger {
        ShortcutTrigger(kind: .unassigned, interaction: .handsFree)
    }

    /// Empty push-to-talk slot. Remove/⌫ in the recorder clears the keys
    /// themselves (never only the slot's enable flag), so the row can offer
    /// "Record shortcut" instead of showing keys that no longer fire.
    static func unassignedHoldToTalk() -> ShortcutTrigger {
        ShortcutTrigger(kind: .unassigned, interaction: .holdToTalk)
    }

    /// Copy with the interaction replaced. Dispatch enforces the slot's
    /// fixed mode at the routing call site; stored triggers carry it too
    /// so a lone trigger value never implies the wrong gesture.
    func withInteraction(_ interaction: InteractionMode) -> ShortcutTrigger {
        ShortcutTrigger(kind: kind, interaction: interaction)
    }
}

/// Which live slot a global event belongs to. Modes are slot properties,
/// not user data: hold drives beginHold/finish, hands-free drives
/// toggleHandsFree. Named `ShortcutSlot` (not `Slot`) to avoid the generic
/// word colliding with future SwiftUI/container `Slot` types.
nonisolated enum ShortcutSlot: Equatable, Sendable, Codable, CaseIterable {
    case hold
    case handsFree
}

extension ShortcutTrigger.Kind {
    /// Cross-purpose conflict check. Same kind+codes = conflict (Rule A).
    /// PLUS same-modifier-family hold-vs-combo = conflict (Rule B): a hold
    /// `begin` fires on modifier-down BEFORE any combo can complete, while
    /// combination-use only swallows the release — so same-family bindings
    /// across purposes double-fire (stranded micro-session + combo action),
    /// never resolve. Family-level (left/right grouped: Carbon combos are
    /// side-blind, so sides can't be distinguished honestly).
    /// Deliberately NOT conflicts (documented, never blocked):
    /// - sibling transform combos sharing a modifier with different digits
    ///   (Opt+1 vs Opt+2: Carbon distinguishes by keyCode, no double-fire);
    /// - unassigned-vs-anything: an empty slot claims nothing.
    /// - modifierHold-vs-functionKey: disjoint detection paths, never collide.
    /// Combo-vs-combo is deliberately conservative: the same keyCode blocks
    /// even with disjoint modifiers (saving near-identical shortcuts for
    /// different purposes is confusing UX either way).
    /// Double-tap has no Kind and never participates: it derives from the
    /// hold key and serves the same purpose (dictation), so it is exempt.
    nonisolated func conflictsWith(_ other: ShortcutTrigger.Kind) -> Bool {
        switch (self, other) {
        case (.unassigned, _), (_, .unassigned):
            return false
        case (.modifierHold(let a), .modifierHold(let b)):
            return a == b
        case (.functionKey(let a), .functionKey(let b)):
            return !a.isDisjoint(with: b)
        case (.combo(let am, let ak), .combo(let rm, let rk)):
            return am == rm && ak == rk
        case (.modifierHold(let code), .combo(let modifiers, _)),
             (.combo(let modifiers, _), .modifierHold(let code)):
            return Self.holdCodeSharesComboFamily(holdCode: code, comboModifiers: modifiers)
        case (.modifierHold, .functionKey), (.functionKey, .modifierHold):
            return false
        case (.functionKey(let codes), .combo(let modifiers, let keyCode)),
             (.combo(let modifiers, let keyCode), .functionKey(let codes)):
            return modifiers == 0 && codes.contains(Int64(keyCode))
        }
    }

    /// Pure family test for Rule B: does the hold key's modifier family
    /// appear in the combo's Carbon mask? fn holds map to nothing (fn is
    /// not a combo modifier in practice) and never conflict with combos.
    nonisolated static func holdCodeSharesComboFamily(holdCode: UInt16, comboModifiers: UInt32) -> Bool {
        guard let flags = FlagsCaptureState.nsFlag(for: holdCode) else { return false }
        let mask = flags.intersection([.command, .shift, .option, .control]).carbonMask
        guard mask != 0 else { return false }
        return (Int(comboModifiers) & mask) != 0
    }

    /// Display family name for the Rule B message ("Option"). Nil when the
    /// hold key has no combo family (fn) or is untracked.
    nonisolated static func familyName(forHoldCode holdCode: UInt16) -> String? {
        let flags = FlagsCaptureState.nsFlag(for: holdCode)
        if flags == .option { return "Option" }
        if flags == .command { return "Command" }
        if flags == .control { return "Control" }
        if flags == .shift { return "Shift" }
        return nil
    }

    /// Glyph for the family ("⌥"). Same nil rule as `familyName` — the two
    /// are always read together by the refusal copy.
    nonisolated static func familyGlyph(forHoldCode holdCode: UInt16) -> String? {
        let flags = FlagsCaptureState.nsFlag(for: holdCode)
        if flags == .option { return "⌥" }
        if flags == .command { return "⌘" }
        if flags == .control { return "⌃" }
        if flags == .shift { return "⇧" }
        return nil
    }
}

extension ShortcutTrigger.Kind {
    /// Single source of truth for system-tap-sensitive triggers (bare fn
    /// only): taps belong to macOS, only sustained holds are Oto's. Every
    /// fn special-case (dispatch confirm path, tracker exclusion, UI copy)
    /// derives from this — never a scattered keyCode comparison.
    nonisolated var isSystemTapSensitive: Bool {
        if case .modifierHold(let code) = self, code == UInt16(kVK_Function) {
            return true
        }
        return false
    }

    /// Whether the kind can drive the instant-toggle hands-free slot. Bare
    /// fn cannot: a press both toggles and fires the system tap, with no
    /// hold duration to disambiguate. The modal refuses these with guidance
    /// instead of saving a broken binding.
    nonisolated var supportsHandsFreeToggle: Bool {
        !isSystemTapSensitive
    }
}

/// Oto-owned shortcut configuration. Persisted by Oto (scalars in
/// UserDefaults); no competing store (the 12:46 one-store rule — a separate
/// PreferencesStore was considered and rejected in Phase 5).
///
/// READ-ONLY MIGRATION SOURCE for `DualShortcutConfiguration`. Do not write
/// new code against this type; it is decoded once during migration and never
/// written again. Removed no earlier than 2 releases.
struct ShortcutConfiguration: Equatable, Sendable, Codable {
    var trigger: ShortcutTrigger
    var enabled: Bool

    nonisolated static func == (lhs: ShortcutConfiguration, rhs: ShortcutConfiguration) -> Bool {
        lhs.trigger == rhs.trigger && lhs.enabled == rhs.enabled
    }

    static let defaultsKey = "app.Oto.shortcutConfiguration"

    static func `default`() -> ShortcutConfiguration {
        ShortcutConfiguration(trigger: .defaultHoldToTalk(), enabled: true)
    }

    static func load(from defaults: UserDefaults = .standard) -> ShortcutConfiguration {
        guard let data = defaults.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(ShortcutConfiguration.self, from: data)
        else { return .default() }
        return decoded
    }

    func save(to defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}

/// Two live shortcut slots with fixed modes: hold drives beginHold/finish,
/// hands-free drives toggleHandsFree. Each slot has its own enable flag:
/// clearing the optional hands-free slot must never kill push-to-talk
/// (the old global boolean did exactly that). Today's two presets become
/// the two factory defaults, so a fresh install behaves exactly like the
/// old single-slot default + the Dictation-key preset.
struct DualShortcutConfiguration: Equatable, Sendable, Codable {
    var hold: ShortcutTrigger
    var handsFree: ShortcutTrigger
    var holdEnabled: Bool
    var handsFreeEnabled: Bool

    nonisolated static func == (lhs: DualShortcutConfiguration, rhs: DualShortcutConfiguration) -> Bool {
        lhs.hold == rhs.hold && lhs.handsFree == rhs.handsFree
            && lhs.holdEnabled == rhs.holdEnabled && lhs.handsFreeEnabled == rhs.handsFreeEnabled
    }

    /// Persisted keys. `enabled` is the retired global: read-only legacy
    /// input (absent in new blobs, never written), mapped below.
    private enum CodingKeys: String, CodingKey {
        case hold
        case handsFree
        case holdEnabled
        case handsFreeEnabled
        case enabled
    }

    init(
        hold: ShortcutTrigger,
        handsFree: ShortcutTrigger,
        holdEnabled: Bool = true,
        handsFreeEnabled: Bool = true
    ) {
        self.hold = hold
        self.handsFree = handsFree
        self.holdEnabled = holdEnabled
        self.handsFreeEnabled = handsFreeEnabled
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        hold = try container.decode(ShortcutTrigger.self, forKey: .hold)
        handsFree = try container.decode(ShortcutTrigger.self, forKey: .handsFree)
        // Tolerant upgrade: pre-slot blobs carry neither flag (both on),
        // global-era blobs carry `enabled` (off means both off).
        let legacyEnabled = try container.decodeIfPresent(Bool.self, forKey: .enabled)
        holdEnabled = try container.decodeIfPresent(Bool.self, forKey: .holdEnabled)
            ?? legacyEnabled ?? true
        handsFreeEnabled = try container.decodeIfPresent(Bool.self, forKey: .handsFreeEnabled)
            ?? legacyEnabled ?? true
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(hold, forKey: .hold)
        try container.encode(handsFree, forKey: .handsFree)
        try container.encode(holdEnabled, forKey: .holdEnabled)
        try container.encode(handsFreeEnabled, forKey: .handsFreeEnabled)
    }

    static let defaultsKey = "app.Oto.dualShortcutConfiguration"

    private static let log = Logger(subsystem: "app.Oto", category: "shortcut")

    static func `default`() -> DualShortcutConfiguration {
        DualShortcutConfiguration(
            hold: .defaultHoldToTalk(),
            handsFree: .unassignedHandsFree(),
            holdEnabled: true,
            handsFreeEnabled: true
        )
    }

    static func load(from defaults: UserDefaults = .standard) -> DualShortcutConfiguration {
        guard let data = defaults.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(DualShortcutConfiguration.self, from: data)
        else {
            // One-shot migration from the single-slot store: the old trigger
            // lands in its matching slot, the other slot takes the factory
            // default. The old key is left in place (read-only fallback,
            // never written again).
            if let migrated = migrate(from: defaults) { return migrated }
            return .default()
        }
        // Normalize pre-gate stores: a hands-free bare fn only works when
        // macOS's Press 🌐 key setting is "Do Nothing" (`.none`). Preserve
        // the user's saved fn hands-free binding when `.none`, and clear it
        // otherwise so a dead system-intercepted binding cannot linger.
        if case .modifierHold(let code) = decoded.handsFree.kind,
           code == UInt16(kVK_Function),
           SystemFnUsage.read() != .none
        {
            var normalized = decoded
            normalized.handsFree = .unassignedHandsFree()
            normalized.save(to: defaults)
            Self.log.info("migrated hands-free fn to unassigned (system owns fn taps)")
            return normalized
        }
        return decoded
    }

    func save(to defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }

    private static func migrate(from defaults: UserDefaults) -> DualShortcutConfiguration? {
        guard let data = defaults.data(forKey: ShortcutConfiguration.defaultsKey),
              let old = try? JSONDecoder().decode(ShortcutConfiguration.self, from: data)
        else { return nil }
        var config = DualShortcutConfiguration.default()
        config.holdEnabled = old.enabled
        config.handsFreeEnabled = old.enabled
        switch old.trigger.interaction {
        case .holdToTalk:
            config.hold = old.trigger.withInteraction(.holdToTalk)
        case .handsFree:
            config.handsFree = old.trigger.withInteraction(.handsFree)
        }
        // Bare fn can never drive the instant-toggle slot (a press both
        // toggles and fires the system tap): migrate it to empty rather
        // than preserve a broken binding.
        if case .modifierHold(let code) = config.handsFree.kind,
           code == UInt16(kVK_Function)
        {
            config.handsFree = .unassignedHandsFree()
            Self.log.info("migrated hands-free fn to unassigned (hold-only rule)")
        }
        config.save(to: defaults)
        return config
    }
}

/// Double-tap-to-hands-free tracker for the hold slot. Pure: instants in,
/// confirmation out — no timers, no clock reads, fully deterministic tests.
/// Stale pendings die by arithmetic (a huge gap simply never confirms).
///
/// Rule: confirm on the second RELEASE only (tap tempo measured
/// down-to-down). Single taps, slow presses, wide gaps, and tap-then-hold
/// all behave exactly as before — only a confirmed quick-quick pattern
/// converts, and conversion itself is cancel-best-effort + toggle (both
/// idempotent), never a new coordinator call. Thresholds are starting
/// values tuned by the device matrix (silence-gate precedent).
struct DoubleTapTracker: Equatable, Sendable {
    /// Press at-or-under this counts as a tap.
    nonisolated static let maxPressDuration: Duration = .milliseconds(250)
    /// Minimum down-to-down gap to filter contact/event bounce (<35 ms) from a
    /// genuine human double-tap.
    nonisolated static let minGap: Duration = .milliseconds(35)
    /// Down-to-down gap at-or-under this confirms the pair.
    nonisolated static let maxGap: Duration = .milliseconds(350)

    private var downAt: ContinuousClock.Instant?
    private var pendingDownAt: ContinuousClock.Instant?

    nonisolated mutating func down(at now: ContinuousClock.Instant) {
        downAt = now
    }

    /// Returns true when this release confirms a double-tap.
    nonisolated mutating func up(at now: ContinuousClock.Instant) -> Bool {
        guard let down = downAt else { return false }
        downAt = nil
        let press = down.duration(to: now)
        guard press <= Self.maxPressDuration else {
            // Slow press: an ordinary hold, never part of a pair.
            pendingDownAt = nil
            return false
        }
        if let previous = pendingDownAt {
            let gap = previous.duration(to: down)
            if gap >= Self.minGap && gap <= Self.maxGap {
                pendingDownAt = nil
                return true
            }
        }
        pendingDownAt = down
        return false
    }

    nonisolated mutating func reset() {
        downAt = nil
        pendingDownAt = nil
    }
}

/// Bare-fn hold confirmation: pure timing core (instants in, verdicts
/// out — no timers, no clock reads, fully deterministic tests). The
/// dispatch owns the single confirm Task; this owns the rules.
/// Taps at/under threshold belong to macOS; only a still-held press past
/// threshold confirms. Single source with the tap constant by construction
/// (see threshold).
struct FnHoldConfirm: Equatable, Sendable {
    /// Confirmation threshold when macOS owns quick fn taps (Emoji, Input
    /// Source, Dictation). Short enough to feel responsive while cleanly
    /// separating system taps from sustained holds.
    nonisolated static let threshold: Duration = .milliseconds(200)

    /// Press outcome for release routing.
    enum UpResult: Equatable, Sendable {
        /// Sub-threshold release: the system's, drop silently.
        case droppedTap
        /// Release of a confirmed hold: route finish normally.
        case finishedHold
        /// No press tracked (stray release): ignore.
        case ignored

        nonisolated static func == (lhs: UpResult, rhs: UpResult) -> Bool {
            switch (lhs, rhs) {
            case (.droppedTap, .droppedTap), (.finishedHold, .finishedHold), (.ignored, .ignored):
                return true
            default:
                return false
            }
        }
    }

    private var downAt: ContinuousClock.Instant?
    private var confirmed = false

    /// Arm on physical down. False when already tracking (repeat/duplicate).
    nonisolated mutating func down(at now: ContinuousClock.Instant) -> Bool {
        guard downAt == nil, !confirmed else { return false }
        downAt = now
        return true
    }

    /// True while a press is tracked (physical down, resolving or live).
    nonisolated var isDown: Bool { downAt != nil }

    /// True once the tracked press has passed the threshold and routed begin.
    nonisolated var isConfirmed: Bool { confirmed }

    /// Confirm check for the timer firing: same press, still held, past
    /// threshold. The caller re-validates config/liveness (reconfig and
    /// teardown disarm via reset).
    nonisolated func shouldConfirm(at now: ContinuousClock.Instant) -> Bool {
        guard let down = downAt, !confirmed else { return false }
        return down.duration(to: now) >= Self.threshold
    }

    nonisolated mutating func markConfirmed() { confirmed = true }

    nonisolated mutating func up() -> UpResult {
        guard downAt != nil else { return .ignored }
        downAt = nil
        guard confirmed else { return .droppedTap }
        confirmed = false
        return .finishedHold
    }

    nonisolated mutating func reset() {
        downAt = nil
        confirmed = false
    }
}

/// Staged shortcut edits for the Shortcuts modal. Pure value: the live
/// config snapshot plus per-slot staged kinds (nil = untouched). The modal
/// applies through the dispatch gate; this type previews outcomes so the
/// UI never guesses. Tested without hardware.
struct ShortcutStaging: Equatable, Sendable {
    var live: DualShortcutConfiguration
    var stagedHoldKind: ShortcutTrigger.Kind?
    var stagedHandsFreeKind: ShortcutTrigger.Kind?
    var stagedHoldCleared = false
    var stagedHandsFreeCleared = false

    init(live: DualShortcutConfiguration) {
        self.live = live
    }

    /// The kind the gate sees: staged if present, else live.
    func effectiveKind(for slot: ShortcutSlot) -> ShortcutTrigger.Kind {
        switch slot {
        case .hold:
            return stagedHoldKind ?? live.hold.kind
        case .handsFree:
            return stagedHandsFreeKind ?? live.handsFree.kind
        }
    }

    func isClearedStaged(for slot: ShortcutSlot) -> Bool {
        slot == .hold ? stagedHoldCleared : stagedHandsFreeCleared
    }

    var hasChanges: Bool {
        stagedHoldKind != nil || stagedHandsFreeKind != nil
            || stagedHoldCleared || stagedHandsFreeCleared
    }

    mutating func clearStaged() {
        stagedHoldKind = nil
        stagedHandsFreeKind = nil
        stagedHoldCleared = false
        stagedHandsFreeCleared = false
    }

    /// Done-gate preview without touching dispatch: each staged slot rated
    /// against the OTHER slot's effective value (staged if present, else
    /// live). Staged clears preview separately via `isClearedStaged(for:)`:
    /// a clear disables only its own slot, never the other.
    func donePreview() -> (hold: TriggerUpdateResult, handsFree: TriggerUpdateResult) {
        (
            hold: preview(slot: .hold),
            handsFree: preview(slot: .handsFree)
        )
    }

    private func preview(slot: ShortcutSlot) -> TriggerUpdateResult {
        let staged: ShortcutTrigger.Kind? = slot == .hold ? stagedHoldKind : stagedHandsFreeKind
        guard let kind = staged else { return .unchanged }
        let liveKind = slot == .hold ? live.hold.kind : live.handsFree.kind
        guard kind != liveKind else { return .unchanged }
        let other: ShortcutSlot = slot == .hold ? .handsFree : .hold
        guard !kind.conflictsWith(effectiveKind(for: other)) else { return .blocked }
        return .applied
    }
}

/// Which purpose a shortcut serves (six slots). Display names feed the
/// refusal copy — one source, never scattered strings. Double-tap has no
/// entry: it derives from the hold key for the same purpose (dictation).
enum ShortcutSlotID: Sendable, Equatable {
    case hold
    case handsFree
    case transform(TransformPreset)

    nonisolated var purposeName: String {
        switch self {
        case .hold: return "Push to talk"
        case .handsFree: return "Hands-free"
        case .transform(let preset): return preset.displayName
        }
    }
}

/// Refusal copy for the conflict policy (Rules A+B). Pure — unit-tested
/// next to the rule, so wording changes are deliberate, never drift. The
/// Rule B message differentiates sides: it names the exact held key
/// (`Right ⌥`, never bare `⌥`) and teaches why — combos fire on either
/// side, so sides can't be split honestly.
enum ShortcutRefusalMessage {
    nonisolated static func alreadyInUse(by purposeName: String) -> String {
        "Already in use by \(purposeName) — pick a different one."
    }

    nonisolated static func tooSimilar(
        to purposeName: String, heldChip: String, glyph: String, family: String
    ) -> String {
        "Too similar to your \(purposeName) shortcut (\(heldChip)) — \(glyph) shortcuts fire on either \(family) key and would trigger together. Pick a different one."
    }

    /// Rule-aware message for a refused pair: exact duplicates get
    /// "already in use", same-family hold/combo gets the side-naming
    /// "too similar".
    nonisolated static func message(
        refused: ShortcutTrigger.Kind, byExisting: ShortcutTrigger.Kind, purposeName: String
    ) -> String {
        switch (refused, byExisting) {
        case (.modifierHold(let code), .combo), (.combo, .modifierHold(let code)):
            if let family = ShortcutTrigger.Kind.familyName(forHoldCode: code),
               let glyph = ShortcutTrigger.Kind.familyGlyph(forHoldCode: code)
            {
                return tooSimilar(
                    to: purposeName,
                    heldChip: KeyNames.holdChip(for: code),
                    glyph: glyph, family: family
                )
            }
            return alreadyInUse(by: purposeName)
        default:
            return alreadyInUse(by: purposeName)
        }
    }
}

/// The four transform shortcuts (E2 + Phase 9 custom): one re-recordable combo per preset.
/// Persisted as one JSON blob (`app.Oto.transformShortcuts`); absent or
/// corrupt ⇒ factory `Opt+1/2/3`. Stored triggers are Kinds (combos need no
/// interaction mode — transforms fire, they never hold or toggle).
struct TransformShortcuts: Equatable, Sendable, Codable {
    var polish: ShortcutTrigger.Kind
    var concise: ShortcutTrigger.Kind
    var professional: ShortcutTrigger.Kind
    var custom: ShortcutTrigger.Kind

    nonisolated static func == (lhs: TransformShortcuts, rhs: TransformShortcuts) -> Bool {
        lhs.polish == rhs.polish && lhs.concise == rhs.concise && lhs.professional == rhs.professional
            && lhs.custom == rhs.custom
    }

    nonisolated static func `default`() -> TransformShortcuts {
        // Factory quartet: ⌃⇧1–⌃⇧4. Disjoint from the Right-Option hold
        // family (Rule B clean) and never hijacks global ⌘1–⌘4 tab switching
        // in browsers, Finder, Terminal, or editors.
        let mods = UInt32(CarbonModifiers.control | CarbonModifiers.shift)
        return TransformShortcuts(
            polish: .combo(modifiers: mods, keyCode: UInt32(kVK_ANSI_1)),
            concise: .combo(modifiers: mods, keyCode: UInt32(kVK_ANSI_2)),
            professional: .combo(modifiers: mods, keyCode: UInt32(kVK_ANSI_3)),
            custom: .combo(modifiers: mods, keyCode: UInt32(kVK_ANSI_4))
        )
    }

    nonisolated func kind(for preset: TransformPreset) -> ShortcutTrigger.Kind {
        switch preset {
        case .polish: return polish
        case .concise: return concise
        case .professional: return professional
        case .custom: return custom
        }
    }

    nonisolated mutating func set(_ kind: ShortcutTrigger.Kind, for preset: TransformPreset) {
        switch preset {
        case .polish: polish = kind
        case .concise: concise = kind
        case .professional: professional = kind
        case .custom: custom = kind
        }
    }

    static let defaultsKey = "app.Oto.transformShortcuts"

    private static let log = Logger(subsystem: "app.Oto", category: "shortcut")

    static func load(from defaults: UserDefaults = .standard) -> TransformShortcuts {
        guard let data = defaults.data(forKey: defaultsKey) else { return .default() }
        // Tolerant upgrade (load-bearing): a 4th Codable field breaks
        // JSONDecoder on old 3-key blobs, and falling back to .default()
        // would wipe the user's re-recorded trio. Decode leniently: keep
        // whatever survives, default only the rest.
        if let decoded = try? JSONDecoder().decode(TransformShortcuts.self, from: data) {
            return decoded
        }
        struct Trio: Decodable {
            var polish: ShortcutTrigger.Kind
            var concise: ShortcutTrigger.Kind
            var professional: ShortcutTrigger.Kind
        }
        guard let trio = try? JSONDecoder().decode(Trio.self, from: data) else { return .default() }
        var kept = TransformShortcuts.default()
        kept.polish = trio.polish
        kept.concise = trio.concise
        kept.professional = trio.professional
        return kept
    }

    func save(to defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}

/// Non-blocking load-time audit: every conflicting pair among the six live
/// slots, for advisory display. Never auto-clears — data is preserved, the
/// user decides. New saves are blocked by the dispatch gate; this names old
/// sins (one matrix item covers an upgraded violating config).
enum ShortcutAudit {
    /// One message per conflicting slot (first conflict wins per slot).
    nonisolated static func violations(
        hold: ShortcutTrigger.Kind,
        handsFree: ShortcutTrigger.Kind,
        transforms: TransformShortcuts
    ) -> [(slot: ShortcutSlotID, message: String)] {
        let slots: [(ShortcutSlotID, ShortcutTrigger.Kind)] = [
            (.hold, hold),
            (.handsFree, handsFree),
            (.transform(.polish), transforms.polish),
            (.transform(.concise), transforms.concise),
            (.transform(.professional), transforms.professional),
            (.transform(.custom), transforms.custom),
        ]
        var out: [(slot: ShortcutSlotID, message: String)] = []
        for i in slots.indices {
            for j in slots.indices where j != i {
                if slots[i].1.conflictsWith(slots[j].1) {
                    out.append((slots[i].0, ShortcutRefusalMessage.message(
                        refused: slots[i].1, byExisting: slots[j].1,
                        purposeName: slots[j].0.purposeName
                    )))
                    break
                }
            }
        }
        return out
    }
}

/// Save-time gate for one transform shortcut: nil when savable, otherwise
/// the refusal message naming the conflicting purpose. Pure — the dispatch
/// gate and the Settings advisory render the same string from the same rule.
enum TransformShortcutGate {
    nonisolated static func advisory(
        kind: ShortcutTrigger.Kind,
        preset: TransformPreset,
        transforms: TransformShortcuts,
        hold: ShortcutTrigger.Kind,
        handsFree: ShortcutTrigger.Kind
    ) -> String? {
        for other in TransformPreset.allCases where other != preset {
            let existing = transforms.kind(for: other)
            if kind.conflictsWith(existing) {
                return ShortcutRefusalMessage.message(
                    refused: kind, byExisting: existing, purposeName: other.displayName
                )
            }
        }
        if kind.conflictsWith(hold) {
            return ShortcutRefusalMessage.message(
                refused: kind, byExisting: hold,
                purposeName: ShortcutSlotID.hold.purposeName
            )
        }
        if kind.conflictsWith(handsFree) {
            return ShortcutRefusalMessage.message(
                refused: kind, byExisting: handsFree,
                purposeName: ShortcutSlotID.handsFree.purposeName
            )
        }
        return nil
    }
}
