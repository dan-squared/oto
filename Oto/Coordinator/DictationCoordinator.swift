//
//  DictationCoordinator.swift
//  Oto
//
//  Created by Daniel Girma on 19/09/2026.
//

import Foundation
import os
import Synchronization

/// Sole owner of dictation session state (02: "Only the coordinator may
/// move between these states"). Views, shortcut monitors, and services emit
/// intent; they never start audio, insert text, or decide completion.
///
/// Rules implemented verbatim from 02 §Finish and cancel rules:
/// - finish and cancel are mutually exclusive and idempotent;
/// - every asynchronous result is checked against the active session ID
///   before it can update state or insert text (no lock is held across
///   `await` — actor reentrancy is made safe by re-checking identity
///   after every suspension);
/// - release during preparation means "finish when ready", never cancel.
actor DictationCoordinator {
    private(set) var state: DictationState = .idle {
        didSet { notifyObservers() }
    }

    /// Transcript preserved when insertion fails or the target is gone,
    /// plus the app it was dictated for (Retry confirms against the
    /// expected app, never focus-at-click-time). ONE value, set and
    /// cleared atomically — the transcript and its app can never desync
    /// into a confirm dialog naming the wrong app. Cleared when a new
    /// session begins. The production menu copies it until the Flow Bar
    /// (Phase 6) surfaces it.
    private(set) var recovery: KeptRecovery? {
        didSet { notifyObservers() }
    }
    /// Pass-through reads (tests + menu): derived, so they cannot drift.
    var recoveryTranscript: Transcript? { recovery?.transcript }
    var recoveryExpectedBundleID: String? { recovery?.expectedBundleID }

    private let audio: any AudioCaptureServing
    private let speech: any SpeechServing
    private let targetService: any TargetCapturing
    private let inserter: any TextInserting
    private var pipeline: TranscriptPipeline
    /// Optional history sink (Phase 6A). Nil in tests and when history is
    /// off — recording is a no-op either way. Set once at app composition.
    private let history: HistoryStore?

    /// Atomic session-ID snapshot readable synchronously from nonisolated
    /// `isCancelled` closures passed to `TextInserting.insert(...)`.
    private nonisolated final class ActiveSessionBox: Sendable {
        private let value = Mutex<UUID?>(nil)
        nonisolated init() {}
        nonisolated func set(_ id: UUID?) {
            value.withLock { $0 = id }
        }
        nonisolated func matches(_ sessionID: UUID) -> Bool {
            value.withLock { $0 == sessionID }
        }
    }

    private nonisolated let activeSessionBox = ActiveSessionBox()
    private var currentSessionID: UUID? {
        didSet { activeSessionBox.set(currentSessionID) }
    }
    private var sessionContext: SessionContext?
    private var finishRequested = false
    /// In-flight finalize and Auto Cleanup tasks, cancelled synchronously in
    /// `cancel(_:)` so cancellation unwinds `.cleaning` / `.inserting` promptly.
    private var finalizeTask: Task<Void, Never>?
    private var polishTask: Task<(String, Bool), Never>?
    /// Teardown serialization (stuck-states fix): cancel flips terminal
    /// state synchronously (responsive UI), but the shared-service
    /// teardown runs here, chained behind any prior teardown. A next
    /// session's preparation awaits the chain first, so a stale cancel
    /// can never kill the new session's engine/analyzer/relay. Chained
    /// tasks run to completion even after supersession; teardown work
    /// never re-enters the coordinator, so the wait is one-directional
    /// (no deadlock by construction).
    private var teardownTask: Task<Void, Never>?
    /// Auto Cleanup bound (E1): seconds the pre-insertion polish race may
    /// hold finalization before raw inserts. Matrix-tuned starting value;
    /// missing it is invisible (raw stands), never mysterious.
    nonisolated static let autoCleanupTimeout: Duration = .seconds(3)
    /// When the current session entered recording (silent-skip duration
    /// guard). Nil until the starting→recording transition; cleared on
    /// every begin so a stale instant can never green-light a new session.
    private var recordingBeganAt: ContinuousClock.Instant?
    /// Press instant + live signpost handle so the press→ready span ends
    /// exactly at the .recording transition. Observation only — no branch
    /// reads these.
    private var pressReceivedAt: ContinuousClock.Instant?
    private var pressToReadyID: OSSignpostID?
    /// P1: measured press→ready ms, kept for the end-of-session summary.
    /// Set in closePressToReady(); cleared on every begin; never branched on.
    private var pressToReadyMs: Int?
    /// Silent-skip gate (no loader for voice-less sessions): peak under
    /// −40 dBFS with enough recorded audio to trust it. Conservative
    /// starting point — speech peaks ~0.1–0.5, mic idle noise ~0.001;
    /// the device matrix confirms or lowers. Tests pin whatever ships.
    nonisolated static let silencePeakThreshold: Float = 0.01
    /// Short sessions always take the full path — a quick quiet word
    /// (or not-yet-arrived buffers) must never die silent.
    nonisolated static let minimumRecordedAudio: Duration = .milliseconds(500)
    /// Trailing-edge settle: the tap's last buffers flush just after
    /// stop, so a word in the final instant still counts. Costs time
    /// only in the case that saves it (an already-loud peak returns
    /// before the settle, short sessions never reach it).
    nonisolated static let trailingEdgeSettle: Duration = .milliseconds(120)
    /// Mic gate (no-flash workstream): capture may only start once the
    /// microphone answers yes. Production resolves the real TCC state —
    /// already granted passes, denied fails with `.microphoneDenied`, and
    /// undetermined shows Apple's own dialog *before* `audio.start()`, so the
    /// ask is deterministic instead of surfacing later inside speech
    /// preparation. Tests inject a pure override so they never touch TCC
    /// (nil = real read).
    private let microphoneAccessOverride: (@Sendable () async -> Bool)?
    /// Phase 7 media duck (spike-green): muted output while recording.
    /// Nil in tests and when unwired — every call site is optional, so
    /// duck-off sessions behave exactly as before. Injected (protocol)
    /// so coordinator tests never touch the HAL.
    private let mediaDuck: (any MediaDucking)?
    /// E1 Auto Cleanup inputs. Nil in tests and when unwired — every call
    /// site is optional, so sessions without them behave exactly as before.
    /// `behaviorProvider` reads prefs per session (Settings flips apply to
    /// the next dictation, no restart); `polish` streams cleanup.
    private let polish: (any PolishServing)?
    private let behaviorProvider: (@Sendable () -> CleanupBehavior)?
    private let cleanupProvider: (@Sendable (String?) -> EffectiveCleanup)?
    /// Fast deterministic speech cleanup settings (fillers, auto-punctuation,
    /// reversals, repetitions). Nil in legacy tests -> pipeline's default
    /// (`.disabled`); production reads live `SpeechCleanupSettings.current()`.
    private let speechCleanupProvider: (@Sendable () -> SpeechCleanupSettings)?
    /// Active dictation locale for locale-aware filler & punctuation rules.
    private let localeProvider: (@Sendable () -> Locale?)?
    /// Active speech engine (feeds `<asr:apple>` vs `<asr:qwen3>` into CleanupV3).
    private let engineProvider: (@Sendable () -> SpeechEngine)?
    /// State-of-the-art on-device ModernBERT Span-CRF + ITN token tagger
    /// (`Hex CleanupTaggerV3.1`, ~15–30 ms on CPU, zero hallucinations).
    /// Nil in legacy tests; falls back seamlessly to `SpeechCleanupEngine`.
    private let cleanupV3: (any CleanupV3Cleaning)?
    /// Background AX vocabulary extractor for the focused window (zero Screen
    /// Recording permission, ephemeral per-session). Nil in legacy tests.
    private let screenVocabularyProvider: (@Sendable (TargetApplication, [String]) -> [String])?
    /// Post-paste manual correction observer that learns misheard names/terms
    /// into Dictionary. Nil in legacy tests.
    private let correctionWatcher: CorrectionWatcher?
    /// Opt-in AirPods Stereo HFP lifecycle coordinator (defers release during
    /// active recording). Nil in legacy tests.
    private let airPodsStereo: AirPodsStereoService?
    /// Ephemeral per-session background read of visible AX vocabulary.
    private var sessionScreenVocabTask: Task<[String], Never>?
    /// Feedback sounds sink. Nil in tests and when unwired. Only outcomes come
    /// through here — the press cue belongs to the shortcut layer, which owns
    /// the key event. Every call site is optional, so a session without a sink
    /// behaves exactly as before.
    private let feedback: (@Sendable (DictationCue) -> Void)?
    /// How long the start tone runs (0 = no tone: unwired, or the asset is
    /// missing). The duck waits it out — ducking zeroes the output volume
    /// instantly, and a tone cut at press→ready (~110 ms steady state) is a
    /// click, not a tone. Zero in tests, so no session gains a delay it
    /// cannot hear.
    private let startTone: Duration

    /// Phase 1 observability: state transitions are the only visible trace
    /// of fake sessions (no Flow Bar yet). Watch in Console.app.
    private let log = Logger(subsystem: "app.Oto", category: "coordinator")

    /// Live work feed for the pill (E1+E2): non-nil while Auto Cleanup
    /// (`Cleaning up`) runs. The controller observes this via `stateChanges()`
    /// next to its `recoveryText()` read — dictation `state` never carries it.
    private(set) var currentWork: WorkLabel? {
        didSet { notifyObservers() }
    }

    /// Most recent non-empty finalized transcript from this app session.
    /// In-memory only (never written to disk); works even when History is OFF.
    private(set) var lastTranscript: String? {
        didSet { notifyObservers() }
    }

    /// Session ID of the most recent completion that actually inserted text.
    /// Lets FlowBarController skip the `.dotsSpinner` dwell tail on silent or
    /// empty completions where nothing was captured or inserted.
    private var lastInsertedSessionID: UUID?

    /// Live cleaned streaming transcript while recording (display-only; never
    /// persisted to HistoryStore or recovery). Cleared on every begin, finish,
    /// cancel, or failure.
    private(set) var liveTranscript: LiveTranscriptSnapshot?
    private var liveTranscriptSequence: UInt64 = 0
    /// Memo for the cleaned committed prefix across live partials (the
    /// committed span usually changes only when the recognizer commits a new
    /// word, while volatile deltas arrive many times per second).
    private var liveCommittedCache: LiveCommittedCache?
    /// Memo for the cleaned active (unfrozen) sentence prefix so volatile-only
    /// ticks avoid re-running `processStreaming` on `activeRaw` even after a
    /// sentence boundary has already been frozen.
    private var liveActiveCache: LiveCommittedCache?
    /// Per-session newest-wins partial stream drained by a single consumer task
    /// (eliminates per-partial unstructured `Task` spawning & backwards flicker).
    private var partialContinuation: AsyncStream<SpeechPartialUpdate>.Continuation?
    private var partialConsumerTask: Task<Void, Never>?

    /// Serializes any in-flight `audio.start()` task spawned by `runPreparation`
    /// so `cancel()` can await it inside `teardownTask` before running `audio.cancel()`.
    private var inFlightAudioStartTask: Task<Void, Error>?
    /// Multi-subscriber change notifications for event-driven UI (Flow Bar, Menu Bar).
    private var stateObservers: [UUID: AsyncStream<Void>.Continuation] = [:]
    /// Dedicated live-transcript stream so word-by-word updates never wake
    /// state-only observers like `MenuBarStatus`.
    private var liveTranscriptObservers: [UUID: AsyncStream<LiveTranscriptSnapshot?>.Continuation] = [:]

    init(
        audio: any AudioCaptureServing,
        speech: any SpeechServing,
        targetService: any TargetCapturing,
        inserter: any TextInserting,
        pipeline: TranscriptPipeline = TranscriptPipeline(),
        history: HistoryStore?,
        microphoneAccessOverride: (@Sendable () async -> Bool)? = nil,
        mediaDuck: (any MediaDucking)? = nil,
        polish: (any PolishServing)? = nil,
        behaviorProvider: (@Sendable () -> CleanupBehavior)? = nil,
        cleanupProvider: (@Sendable (String?) -> EffectiveCleanup)? = nil,
        speechCleanupProvider: (@Sendable () -> SpeechCleanupSettings)? = nil,
        localeProvider: (@Sendable () -> Locale?)? = nil,
        engineProvider: (@Sendable () -> SpeechEngine)? = nil,
        cleanupV3: (any CleanupV3Cleaning)? = nil,
        screenVocabularyProvider: (@Sendable (TargetApplication, [String]) -> [String])? = nil,
        correctionWatcher: CorrectionWatcher? = nil,
        airPodsStereo: AirPodsStereoService? = nil,
        feedback: (@Sendable (DictationCue) -> Void)? = nil,
        startTone: Duration = .zero
    ) {
        self.audio = audio
        self.speech = speech
        self.targetService = targetService
        self.inserter = inserter
        self.pipeline = pipeline
        self.history = history
        self.microphoneAccessOverride = microphoneAccessOverride
        self.mediaDuck = mediaDuck
        self.polish = polish
        self.behaviorProvider = behaviorProvider
        self.cleanupProvider = cleanupProvider
        self.speechCleanupProvider = speechCleanupProvider
        self.localeProvider = localeProvider
        self.engineProvider = engineProvider
        self.cleanupV3 = cleanupV3
        self.screenVocabularyProvider = screenVocabularyProvider
        self.correctionWatcher = correctionWatcher
        self.airPodsStereo = airPodsStereo
        self.feedback = feedback
        self.startTone = startTone
    }

    /// Live rule refresh from the dictionary store (Writing pane saves).
    /// Value copy: the background finalize path keeps using plain arrays,
    /// and enabled replacement terms are forwarded to speech recognition as
    /// contextual strings.
    func setDictionaryRules(_ rules: [DictionaryRule]) async {
        liveCommittedCache = nil
        liveActiveCache = nil
        pipeline = TranscriptPipeline(
            dictionaryRules: rules,
            snippets: pipeline.snippets,
            cleanupSettings: pipeline.defaultCleanupSettings
        )
        let terms = Self.contextualStrings(from: rules)
        await speech.setContextualStrings(terms)
    }

    /// Live snippet refresh from the snippets store (Snippets pane saves).
    func setSnippets(_ snippets: [Snippet]) async {
        liveCommittedCache = nil
        liveActiveCache = nil
        pipeline = pipeline.withSnippets(snippets)
    }

    /// Most recent non-empty finalized transcript in memory (nil before the
    /// first non-empty dictation). Never persisted to disk.
    func lastTranscriptText() -> String? { lastTranscript }

    /// Current live streaming transcript snapshot (nil outside `.recording` or
    /// before the first live word arrives).
    func currentLiveTranscript() -> LiveTranscriptSnapshot? { liveTranscript }

    /// One coalesced read of everything the Flow Bar polls, so its refresh
    /// makes one actor hop instead of four.
    func flowBarSnapshot() -> (
        state: DictationState,
        recovery: String?,
        liveTranscript: LiveTranscriptSnapshot?,
        work: WorkLabel?
    ) {
        (state, recoveryTranscript?.text, liveTranscript, currentWork)
    }

    /// Dedicated change stream for live streaming transcript updates.
    func liveTranscriptChanges() -> AsyncStream<LiveTranscriptSnapshot?> {
        let id = UUID()
        let initial = liveTranscript
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            liveTranscriptObservers[id] = continuation
            continuation.yield(initial)
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeLiveTranscriptObserver(id) }
            }
        }
    }

    private func removeLiveTranscriptObserver(_ id: UUID) {
        liveTranscriptObservers.removeValue(forKey: id)
    }

    private func setLiveTranscript(_ snapshot: LiveTranscriptSnapshot?) {
        guard liveTranscript != snapshot else { return }
        liveTranscript = snapshot
        for continuation in liveTranscriptObservers.values {
            continuation.yield(snapshot)
        }
    }

    /// Event-driven change stream yielding whenever `state`, `currentWork`,
    /// `recovery`, or `lastTranscript` changes. Supports multiple concurrent
    /// subscribers.
    func stateChanges() -> AsyncStream<Void> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            stateObservers[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeStateObserver(id) }
            }
        }
    }

    private func removeStateObserver(_ id: UUID) {
        stateObservers.removeValue(forKey: id)
    }

    private func notifyObservers() {
        for continuation in stateObservers.values {
            continuation.yield(())
        }
    }

    private static func contextualStrings(
        from rules: [DictionaryRule],
        for targetBundleID: String? = nil
    ) -> [String] {
        var seen = Set<String>()
        var terms: [String] = []
        for rule in rules where rule.isEnabled {
            if let targetBundleID, !rule.bundleIDs.isEmpty,
               !DictionaryRule.scopeMatches(rule.bundleIDs, target: targetBundleID)
            {
                continue
            }
            let trimmed = rule.replacement.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            terms.append(trimmed)
        }
        return terms
    }

    /// Current pill work feed (see `currentWork`). Nil when idle.
    func workLabel() -> WorkLabel? { currentWork }

    /// True only when `sessionID` completed with an actual text insertion
    /// (false for silent-skip and empty transcripts).
    func didInsert(sessionID: UUID) -> Bool { lastInsertedSessionID == sessionID }

    /// Cancels a live hold-to-talk session at ANY age — the same-family
    /// transform chord owns this case ("combo wins"): the combination event
    /// proves the user pressed a chord that consumes the held modifier, so
    /// the hold lost by definition and its age is irrelevant. Restricted to
    /// `holdToTalk` while starting/recording; hands-free and post-finish
    /// states are untouched. Lossless by construction — pre-insertion cancel
    /// discards nothing (no transcript exists yet beyond partial audio).
    func cancelHoldForCombination() async -> Bool {
        guard let context = sessionContext,
              context.interaction == .holdToTalk,
              currentSessionID == context.id
        else { return false }
        switch state {
        case .starting, .recording:
            break
        default:
            return false
        }
        await cancel(context.id)
        if case .cancelled = state { return true }
        return false
    }

    // MARK: - Intents

    /// Hold-to-talk key-down (first non-repeat). Returns the session ID,
    /// or nil when a session is already active (repeats ignored).
    @discardableResult
    func beginHold() -> UUID? {
        begin(interaction: .holdToTalk)
    }

    /// Hands-free toggle. First press begins, second press finishes the
    /// same session through the shared pipeline. Key-up and repeats are
    /// the monitor's business — they never reach this method.
    @discardableResult
    func toggleHandsFree() async -> UUID? {
        if let context = sessionContext,
           context.interaction == .handsFree,
           currentSessionID == context.id,
           state.canFinish
        {
            await finish(context.id)
            return context.id
        }
        return begin(interaction: .handsFree)
    }

    /// Hold-to-talk key-up, hands-free second press, or Flow Bar stop.
    /// During `starting` this arms finish-when-ready (02 rule 4);
    /// otherwise it runs finalization. Idempotent.
    func finish(_ sessionID: UUID) async {
        guard let context = sessionContext,
              context.id == sessionID,
              currentSessionID == sessionID,
              state.canFinish
        else { return }

        switch state {
        case .starting:
            // Release during preparation: finish when ready, do not cancel.
            finishRequested = true
            log.info("finish requested during starting \(sessionID.uuidString.prefix(8), privacy: .public) — will finalize when ready")
        case .recording:
            stopPartialStream()
            setLiveTranscript(nil)
            liveCommittedCache = nil
            liveActiveCache = nil
            state = .finalizing(context)
            log.info("finalizing \(sessionID.uuidString.prefix(8), privacy: .public)")
            await runTrackedFinalize(sessionID: sessionID, context: context)
        case .idle, .finalizing, .inserting, .completed, .cancelled, .failed:
            break
        }
    }

    private func runTrackedFinalize(sessionID: UUID, context: SessionContext) async {
        let task = Task { [weak self] in
            guard let self else { return }
            await self.finalizeSession(sessionID: sessionID, context: context)
        }
        finalizeTask = task
        await task.value
        if finalizeTask == task {
            finalizeTask = nil
        }
    }

    private func stopPartialStream() {
        partialContinuation?.finish()
        partialContinuation = nil
        partialConsumerTask?.cancel()
        partialConsumerTask = nil
    }

    /// Escape / Flow Bar cancel / monitor reset. Always wins over an
    /// in-flight finalize ("cancellation wins", 02 timeline). Idempotent.
    func cancel(_ sessionID: UUID) async {
        guard let context = sessionContext,
              context.id == sessionID,
              currentSessionID == sessionID,
              state.canCancel
        else { return }

        // Invalidate first: any suspended work re-checks this and
        // discards its result instead of touching state or inserting.
        // Shared-service teardown sequences behind any prior teardown
        // (never interleaved with a next session's start — see
        // teardownTask) AND still settles before cancel returns, so
        // post-cancel service state reads deterministically. State
        // already reads terminal above, so the UI stays responsive
        // while the awaits below settle.
        currentSessionID = nil
        currentWork = nil
        stopPartialStream()
        setLiveTranscript(nil)
        liveCommittedCache = nil
        liveActiveCache = nil
        polishTask?.cancel()
        polishTask = nil
        finalizeTask?.cancel()
        finalizeTask = nil
        sessionScreenVocabTask?.cancel()
        sessionScreenVocabTask = nil
        airPodsStereo?.noteDictationFinished()
        state = .cancelled(context)
        log.info("cancelled \(sessionID.uuidString.prefix(8), privacy: .public)")
        let prior = teardownTask
        let pendingAudioStart = inFlightAudioStartTask
        inFlightAudioStartTask = nil
        let current = Task { [weak self] in
            await prior?.value
            _ = try? await pendingAudioStart?.value
            guard let self else { return }
            await self.speech.setPartialHandler(nil)
            await self.audio.cancel()
            await self.speech.cancel()
            await self.restoreMedia(sessionID: sessionID)
        }
        teardownTask = current
        await current.value
    }

    /// One-line human-readable summary of the current/terminal state, for
    /// the menu status line only. Real status UI is the Flow Bar
    /// (Phase 6); this query exists so sessions stay observable
    /// without log-diving. Never includes transcript text.
    func recoveryText() -> String? {
        recoveryTranscript?.text
    }

    func lastSessionSummary() -> String {
        switch state {
        case .idle:
            return "idle — no session yet"
        case .starting(let context):
            return "starting (\(context.interaction))…"
        case .recording(let context):
            return "recording (\(context.interaction))…"
        case .finalizing:
            return "finalizing…"
        case .inserting:
            return "inserting…"
        case .completed(let context):
            return "completed (\(context.interaction))"
        case .cancelled:
            return "cancelled — nothing inserted"
        case .failed(_, let failure):
            let reason: String
            switch failure {
            case .audioCapture: reason = "audio capture failed"
            case .speechPreparation: reason = "speech preparation failed"
            case .microphoneDenied: reason = "microphone denied"
            case .noAudioCaptured: reason = "no audio captured — check the microphone"
            case .targetGone: reason = "target app closed"
            case .noTextField: reason = "no text field focused"
            case .insertionFailed(let detail): reason = "insertion failed (\(detail))"
            }
            let kept = recoveryTranscript == nil ? "" : ", transcript kept"
            return "failed: \(reason)\(kept)"
        }
    }

    /// Short, user-facing menu bar error status (<= ~26 chars), or `nil` when
    /// the last session did not fail. Never dumps verbose internal details or
    /// multi-sentence recovery explanations into the macOS menu bar dropdown.
    func menuErrorSummary() -> String? {
        guard case .failed(_, let failure) = state else { return nil }
        return Self.conciseMenuError(for: failure, hasRecovery: recoveryTranscript != nil)
    }

    nonisolated static func conciseMenuError(
        for failure: DictationFailure,
        hasRecovery: Bool
    ) -> String {
        switch failure {
        case .microphoneDenied:
            return "Microphone access needed"
        case .noAudioCaptured:
            return "No audio detected"
        case .audioCapture:
            return "Microphone error"
        case .speechPreparation(let detail):
            let lower = detail.localizedLowercase
            if lower.contains("not downloaded") {
                return "Model not downloaded"
            }
            if lower.contains("downloading") {
                return "Downloading model…"
            }
            if lower.contains("preparing") {
                return "Preparing speech…"
            }
            if lower.contains("prepare") || lower.contains("not prepared") {
                return "Prepare speech in Settings"
            }
            return "Speech unavailable"
        case .targetGone:
            return hasRecovery ? "App closed · text kept" : "Target app closed"
        case .noTextField:
            return hasRecovery ? "No text field · kept" : "No text field"
        case .insertionFailed(let detail):
            let lower = detail.lowercased()
            if lower.contains("accessibility") {
                return "Accessibility needed"
            }
            if lower.contains("password") || lower.contains("secure") {
                return "Skipped password field"
            }
            if lower.contains("posting") || lower.contains("input monitoring") {
                return "Input access needed"
            }
            if lower.contains("focus") || lower.contains("in front") {
                return hasRecovery ? "App unfocused · kept" : "App lost focus"
            }
            return hasRecovery ? "Paste failed · kept" : "Paste failed"
        }
    }

    // MARK: - Private

    private func begin(interaction: InteractionMode) -> UUID? {
        guard state.isTerminal else { return nil }

        // Target is captured synchronously here, before any Oto UI could
        // appear or activation could change — never re-resolved later.
        let target = targetService.capture()
        let context = SessionContext(
            id: UUID(),
            startedAt: ContinuousClock().now,
            target: target,
            targetScreen: target.displayID,
            interaction: interaction
        )
        sessionContext = context
        currentSessionID = context.id
        finishRequested = false
        recordingBeganAt = nil
        pressReceivedAt = context.startedAt
        pressToReadyID = PerfTrace.begin(.pressToReady)
        pressToReadyMs = nil
        recovery = nil
        currentWork = nil
        stopPartialStream()
        setLiveTranscript(nil)
        liveCommittedCache = nil
        liveActiveCache = nil
        polishTask?.cancel()
        polishTask = nil
        finalizeTask?.cancel()
        finalizeTask = nil
        sessionScreenVocabTask?.cancel()
        sessionScreenVocabTask = nil
        if let watcher = correctionWatcher {
            Task { await watcher.cancelActiveWatch() }
        }
        state = .starting(context)
        log.info("begin \(context.id.uuidString.prefix(8), privacy: .public) mode=\(String(describing: interaction), privacy: .public) target=\(context.target.bundleIdentifier ?? "?", privacy: .public)")

        // Launch preparation immediately so prewarm / AX / screen vocab never
        // delay audio & speech bring-up. The prewarm calls themselves live
        // at the top of runPreparation (same Task, ~0 ms later) so this
        // synchronous begin() segment stays minimal for key-down latency.
        Task { await self.runPreparation(sessionID: context.id) }
        return context.id
    }

    private func runPreparation(sessionID: UUID) async {
        guard currentSessionID == sessionID,
              let context = sessionContext,
              context.id == sessionID
        else { return }

        // Stuck-states fix: never prepare atop an in-flight teardown — a
        // stale cancel's engine-drop would kill this session's fresh
        // engine. The captured handle is this session's predecessor (a
        // newer teardown implies a newer cancel, which fails the re-check
        // below). Cancel may win during the wait, so re-guard identity
        // before touching services.
        await teardownTask?.value
        guard currentSessionID == sessionID,
              let context = sessionContext,
              context.id == sessionID
        else { return }

        // Mic gate (no-flash workstream): capture may only start once the
        // microphone answers yes. Denial is knowable before any audio spins
        // up — fail without starting the engine so neither work nor pill
        // pixels are spent on a session that cannot record. Undetermined is
        // where Apple's dialog belongs: asking here, before `audio.start()`,
        // makes the prompt an answer to the press, not a surprise inside
        // speech preparation. Cancel still wins (identity re-check, same as
        // every path here).
        let micReady: Bool
        if let override = microphoneAccessOverride {
            micReady = await override()
        } else {
            micReady = await PermissionsManager().ensureMicrophone()
        }
        if !micReady {
            guard currentSessionID == sessionID else { return }
            closePressToReady()
            currentSessionID = nil
            sessionScreenVocabTask?.cancel()
            sessionScreenVocabTask = nil
            airPodsStereo?.noteDictationFinished()
            state = .failed(context, .microphoneDenied)
            // No duck ever ran on this path, so the tone is audible now.
            announce(.failed)
            return
        }

        guard currentSessionID == sessionID else { return }

        // Engage AirPods Stereo HFP (when opted in) right before opening the
        // mic so BT output never drops from A2DP stereo to mono SCO, without
        // stalling `.starting` UI in `begin()`.
        airPodsStereo?.noteDictationStarted()
        guard currentSessionID == sessionID else {
            airPodsStereo?.noteDictationFinished()
            return
        }

        // Overlap capture start with speech preparation: independent work
        // (the relay buffers pre-attach audio; engines attach after their
        // own start), so press-to-ready pays max(audio, prepare) not the
        // sum. Track `audioTask` in `inFlightAudioStartTask` so `cancel()`
        // serializes `audio.cancel()` behind it inside `teardownTask`.
        let audioTask = Task { try await audio.start() }
        inFlightAudioStartTask = audioTask
        let (partialStream, partialCont) = AsyncStream.makeStream(
            of: SpeechPartialUpdate.self,
            bufferingPolicy: .bufferingNewest(1)
        )
        stopPartialStream()
        partialContinuation = partialCont
        partialConsumerTask = Task { [weak self] in
            for await update in partialStream {
                guard !Task.isCancelled, let self else { break }
                await self.handlePartialUpdate(update, sessionID: sessionID)
            }
        }
        await speech.setPartialHandler { update in
            partialCont.yield(update)
        }
        guard currentSessionID == sessionID else {
            _ = try? await audioTask.value
            if inFlightAudioStartTask == audioTask { inFlightAudioStartTask = nil }
            if currentSessionID == nil {
                scheduleOrphanTeardown(audio: true, speech: false)
            }
            return
        }

        do {
            try await speech.prepare()
        } catch {
            _ = try? await audioTask.value
            if inFlightAudioStartTask == audioTask { inFlightAudioStartTask = nil }
            guard currentSessionID == sessionID else {
                if currentSessionID == nil {
                    scheduleOrphanTeardown(audio: true, speech: false)
                }
                return
            }
            closePressToReady()
            await audio.stop()
            airPodsStereo?.noteDictationFinished()
            // Suspension crossed: cancel may have won mid-stop. Re-check
            // before failing, or cancel gets overwritten (cancel-wins).
            guard currentSessionID == sessionID else { return }
            currentSessionID = nil
            stopPartialStream()
            await speech.setPartialHandler(nil)
            sessionScreenVocabTask?.cancel()
            sessionScreenVocabTask = nil
            // Distinct mic recovery (02 table): readiness errors map
            // precisely, everything else keeps the preparation bucket.
            if let readiness = error as? SpeechReadiness,
               readiness == .microphoneDenied
            {
                state = .failed(context, .microphoneDenied)
            } else {
                state = .failed(context, .speechPreparation(error.localizedDescription))
            }
            announce(.failed)
            return
        }

        // Join the overlapped audio start: failure here fails the session
        // exactly like the old sequential audio-first path did.
        do {
            try await audioTask.value
            if inFlightAudioStartTask == audioTask { inFlightAudioStartTask = nil }
        } catch {
            if inFlightAudioStartTask == audioTask { inFlightAudioStartTask = nil }
            guard currentSessionID == sessionID else {
                if currentSessionID == nil {
                    scheduleOrphanTeardown(audio: true, speech: true)
                }
                return
            }
            closePressToReady()
            stopPartialStream()
            await speech.setPartialHandler(nil)
            await speech.cancel()
            guard currentSessionID == sessionID else { return }
            currentSessionID = nil
            sessionScreenVocabTask?.cancel()
            sessionScreenVocabTask = nil
            airPodsStereo?.noteDictationFinished()
            state = .failed(context, .audioCapture(error.localizedDescription))
            announce(.failed)
            return
        }

        guard currentSessionID == sessionID,
              let context = sessionContext,
              context.id == sessionID
        else {
            if currentSessionID == nil {
                scheduleOrphanTeardown(audio: true, speech: true)
            }
            return
        }

        // P1: preparation just completed — close the press→ready span here,
        // whichever branch follows (recording, or release-during-prepare).
        // Capture pressReceivedAt before closePressToReady() clears it so the
        // start-tone lead below counts elapsed preparation time.
        let pressedAt = pressReceivedAt
        closePressToReady()

        // Warm polish / AX / screen vocabulary AFTER audio+speech are live
        // so press-to-ready never pays for off-critical-path warmups.
        prewarmForSession(for: context.target)
        prewarmAccessibility(for: context.target)
        if !finishRequested, let provider = screenVocabularyProvider {
            let known = Self.contextualStrings(
                from: pipeline.dictionaryRules,
                for: context.target.bundleIdentifier
            )
            sessionScreenVocabTask = Task.detached(priority: .utility) {
                provider(context.target, known)
            }
        }

        if finishRequested {
            stopPartialStream()
            state = .finalizing(context)
            await runTrackedFinalize(sessionID: sessionID, context: context)
            return
        }

        guard case .starting = state else { return }
        state = .recording(context)
        recordingBeganAt = ContinuousClock().now
        // The start tone must actually be heard. Ducking is instant and
        // absolute (virtual main volume to 0), and press→ready settles around
        // 110–140 ms while `begin_record.caf` runs 454 ms — ducking here would
        // cut the tone to a click. Sleep only the portion of the tone that
        // remains since the press arrived, rather than adding a full extra
        // `startTone` on top of preparation. Zero when no tone is wired
        // (tests) or the asset is missing, and skipped when the toggle is off.
        let toneLead = FeedbackSoundSettings.isEnabled() ? startTone : .zero
        if toneLead > .zero {
            let remaining: Duration
            if let pressedAt {
                let elapsed = pressedAt.duration(to: .now)
                remaining = elapsed < toneLead ? (toneLead - elapsed) : .zero
            } else {
                remaining = toneLead
            }
            if remaining > .zero {
                try? await Task.sleep(for: remaining)
            }
        }
        // Finished or cancelled inside the tone: check BOTH identity and
        // `.recording` state (`finish` moves to `.finalizing` while keeping
        // `currentSessionID`), so a late wake-up can never mute during finish.
        guard currentSessionID == sessionID, case .recording = state else { return }
        await mediaDuck?.duck(sessionID: sessionID)
        // Suspension crossed: a finish or cancel may have won mid-duck.
        // Re-check both identity and `.recording` — a late duck with no live
        // recording restores immediately, so no path can leave the user muted.
        guard currentSessionID == sessionID, case .recording = state else {
            await restoreMedia(sessionID: sessionID)
            return
        }
    }

    private func scheduleOrphanTeardown(audio stopAudio: Bool, speech stopSpeech: Bool) {
        stopPartialStream()
        let prior = teardownTask
        teardownTask = Task { [weak self] in
            await prior?.value
            guard let self else { return }
            await self.speech.setPartialHandler(nil)
            if stopAudio { await self.audio.cancel() }
            if stopSpeech { await self.speech.cancel() }
        }
    }

    /// Silent-skip decision: true only for whole-session silence with
    /// enough recorded audio to trust the peak. Short sessions, dead/zombie
    /// mics with zero delivered buffers, and any session with voice always
    /// return false (full loader path, so `noAudioCaptured` surfaces honestly).
    /// Identity is re-checked by the caller after this suspends.
    private func shouldSkipTranscription(context: SessionContext) async -> Bool {
        guard let began = recordingBeganAt,
              began.duration(to: ContinuousClock().now) > Self.minimumRecordedAudio
        else { return false }
        var peak = await audio.sessionPeakAmplitude()
        if peak >= Self.silencePeakThreshold {
            return false
        }
        guard await audio.hasReceivedAudio() else { return false }
        // Poll instead of one blind settle: late-arriving speech (the reason
        // for the settle) exits as soon as its peak lands; true silence
        // still waits out the full trailing-edge window before skipping.
        let settleDeadline = ContinuousClock.now + Self.trailingEdgeSettle
        while ContinuousClock.now < settleDeadline {
            if Task.isCancelled { return false }
            try? await Task.sleep(for: .milliseconds(5))
            peak = await audio.sessionPeakAmplitude()
            if peak >= Self.silencePeakThreshold {
                return false
            }
        }
        return peak < Self.silencePeakThreshold
    }

    /// Media-duck restore funnel: every terminal path calls this, so no
    /// session can end muted. Nil-duck and already-restored are no-ops.
    private func restoreMedia(sessionID: UUID) async {
        await mediaDuck?.restore(sessionID: sessionID)
    }

    /// Outcome cue. Never suspends and never touches state — callers place it
    /// after the terminal state is settled (and after `restoreMedia` wherever
    /// a duck may have muted the output). Nil sink in tests: a no-op.
    private func announce(_ cue: DictationCue) {
        feedback?(cue)
    }

    /// P1: close the press→ready span if it is still open and log the
    /// measurement. Idempotent; called on every path that can end
    /// preparation (success, mic deny, audio failure, prepare throw).
    private func closePressToReady() {
        if let id = pressToReadyID, let began = pressReceivedAt {
            PerfTrace.end(.pressToReady, id)
            let ms = PerfTrace.ms(began.duration(to: .now))
            pressToReadyMs = ms
            log.info("PERF pressToReady=\(ms, privacy: .public)ms")
        }
        pressToReadyID = nil
        pressReceivedAt = nil
    }

    /// Resolves effective Auto Cleanup settings for `bundleID`, preferring
    /// `cleanupProvider` (supports per-app overrides) and falling back to the
    /// legacy `behaviorProvider` for existing tests.
    private func resolveCleanup(for bundleID: String?) -> EffectiveCleanup {
        if let cleanupProvider {
            return cleanupProvider(bundleID)
        }
        if let behaviorProvider {
            let behavior = behaviorProvider()
            guard behavior.enabled else {
                return EffectiveCleanup(enabled: false, job: nil)
            }
            switch behavior.level {
            case .none:
                return EffectiveCleanup(enabled: true, job: nil)
            case .light, .medium:
                return EffectiveCleanup(enabled: true, job: .cleanup(behavior.level))
            }
        }
        return EffectiveCleanup(enabled: false, job: nil)
    }

    /// E1 prewarm: the model warms while the user speaks (free seconds).
    /// Gated on enabled + a real job + availability — all synchronous
    /// property reads, never a download, never a prompt.
    private func prewarmForSession(for target: TargetApplication) {
        if let cleanupV3,
           let settings = speechCleanupProvider?(),
           settings.neuralCleanupEnabled,
           settings.isAnyEnabled,
           cleanupV3.isInstalled
        {
            cleanupV3.prewarmIfInstalled()
        }
        guard let polish else { return }
        let effective = resolveCleanup(for: target.bundleIdentifier)
        guard effective.enabled, let job = effective.job else { return }
        guard polish.availability() == .available else { return }
        polish.prewarm(job: job)
    }

    /// AX prewarm: ask the captured target to publish its accessibility tree
    /// while the user is still speaking. Chromium/Electron build no AX tree
    /// until an assistive client asks, and the focus gate runs at insertion
    /// time — this is the only point in the session where the wait is free.
    /// Off the press path, trust-gated, failure is a no-op (the gate no
    /// longer depends on the app answering).
    private func prewarmAccessibility(for target: TargetApplication) {
        guard let pid = target.processIdentifier else { return }
        AccessibilityPrewarm.armInBackground(pid: pid, bundleID: target.bundleIdentifier)
    }

    private func finalizeSession(sessionID: UUID, context: SessionContext) async {
        // Stop the live streaming decode first: non-blocking cancellation so
        // no new mel+encode pass starts during the release-tail drain.
        stopPartialStream()
        await speech.setPartialHandler(nil)
        await speech.stopStreaming()
        guard currentSessionID == sessionID else { return }
        // Capture a brief speech-aware release tail before tearing down the
        // audio tap so the final syllable/consonant never clips on key-up.
        // Hold-to-talk only: hands-free stops on a deliberate click AFTER
        // the user finished speaking, so the tap already holds the tail
        // and draining only adds latency (and can catch breath noise).
        if context.interaction != .handsFree {
            await audio.drainReleaseTail()
        }
        guard currentSessionID == sessionID else { return }

        await audio.stop()
        airPodsStereo?.noteDictationFinished()

        guard currentSessionID == sessionID else { return }

        // Native dictation feel: the stop tone lands with the release, not
        // with the transcript. Audio has stopped, so the duck can be given
        // back here — the tone is heard at once instead of after insertion,
        // and media resumes while the words are being finalised rather than
        // waiting out the transcription. Every later restore on this path is
        // an idempotent no-op.
        await restoreMedia(sessionID: sessionID)
        announce(.stopped)

        // Silent-skip: whole-session silence completes without
        // transcription, so the loader never exists. Late speech always
        // counts — this reads the full-session peak once, after the last
        // buffer is captured, never on a timer mid-session.
        if await shouldSkipTranscription(context: context) {
            guard currentSessionID == sessionID else { return }
            // Terminal FIRST: a cancel landing inside teardown/restore must
            // not be overwritten afterward (cancel-wins). Chain speech.cancel()
            // through teardownTask so SpeechAnalyzer, resultTask, and relay.sink
            // are released cleanly and never collide with a next session's prepare.
            currentSessionID = nil
            sessionScreenVocabTask?.cancel()
            sessionScreenVocabTask = nil
            state = .completed(context)
            let prior = teardownTask
            let current = Task { [weak self] in
                await prior?.value
                guard let self else { return }
                await self.speech.setPartialHandler(nil)
                await self.speech.cancel()
            }
            teardownTask = current
            await current.value
            await restoreMedia(sessionID: sessionID)
            log.info("completed (silent, loader skipped) \(sessionID.uuidString.prefix(8), privacy: .public)")
            log.info("PERF pressToReady=\(self.pressToReadyMs ?? -1, privacy: .public)ms outcome=silent-skip")
            return
        }
        // The settle above suspends: cancel may have won while waiting.
        guard currentSessionID == sessionID else { return }

        let raw: String
        let finalizeBeganAt = ContinuousClock.now
        let tFinal = PerfTrace.begin(.finalizeAwait)
        do {
            raw = try await speech.finish()
        } catch {
            PerfTrace.end(.finalizeAwait, tFinal)
            let finalizeMs = PerfTrace.ms(finalizeBeganAt.duration(to: .now))
            guard currentSessionID == sessionID else { return }
            currentSessionID = nil
            sessionScreenVocabTask?.cancel()
            sessionScreenVocabTask = nil
            // Dead mic surfaces honestly: no transcript exists to keep,
            // so recovery stays empty and the reason names the mic.
            if let sessionError = error as? SpeechSessionError,
               case .noAudioCaptured = sessionError
            {
                state = .failed(context, .noAudioCaptured)
            } else {
                state = .failed(context, .speechPreparation(error.localizedDescription))
            }
            await restoreMedia(sessionID: sessionID)
            log.info("PERF pressToReady=\(self.pressToReadyMs ?? -1, privacy: .public)ms finalize=\(finalizeMs, privacy: .public)ms outcome=speech-failure")
            announce(.failed)
            return
        }

        guard currentSessionID == sessionID,
              case .finalizing = state
        else { return }

        PerfTrace.end(.finalizeAwait, tFinal)
        let finalizeMs = PerfTrace.ms(finalizeBeganAt.duration(to: .now))

        let processed = await processFinalTranscript(raw, for: context.target)
        guard currentSessionID == sessionID,
              case .finalizing = state
        else { return }
        let clean = processed.text
        guard !clean.isEmpty else {
            // Empty final: complete without insertion (02 timeline).
            // Terminal first (cancel-wins over in-flight restore).
            currentSessionID = nil
            state = .completed(context)
            await restoreMedia(sessionID: sessionID)
            log.info("completed (empty, no insertion) \(sessionID.uuidString.prefix(8), privacy: .public)")
            log.info("PERF pressToReady=\(self.pressToReadyMs ?? -1, privacy: .public)ms finalize=\(finalizeMs, privacy: .public)ms outcome=empty")
            return
        }

        // E1 Auto Cleanup: bounded pre-insertion race (Whisperflow shape).
        // Voice-triggered snippets bypass Auto Cleanup so saved URLs, emails,
        // and signatures are never altered by Apple Intelligence.
        // Otherwise the winner inserts exactly once; timeout / error / empty /
        // identical ⇒ raw inserts with zero ceremony.
        let cleanupBeganAt = ContinuousClock.now
        let tRace = PerfTrace.begin(.cleanupRace)
        let (final, wasCleaned): (String, Bool)
        if processed.matchedSnippet {
            (final, wasCleaned) = (clean, false)
        } else {
            (final, wasCleaned) = await cleanedText(clean, target: context.target, sessionID: sessionID)
        }
        PerfTrace.end(.cleanupRace, tRace)
        let cleanupMs = PerfTrace.ms(cleanupBeganAt.duration(to: .now))
        guard currentSessionID == sessionID,
              case .finalizing = state
        else { return }

        lastTranscript = final

        // Opt-in recall: final text + what was said (never audio/partials/
        // clipboard). The store itself no-ops when history is off and persists
        // asynchronously (`persist(awaitCompletion: false)`), so awaiting
        // `record` updates in-memory entries deterministically before terminal
        // state without blocking insertion on disk I/O.
        if let history {
            await history.record(
                finalText: final,
                rawText: wasCleaned ? clean : nil,
                wasCleaned: wasCleaned,
                bundleID: context.target.bundleIdentifier
            )
            guard currentSessionID == sessionID,
                  case .finalizing = state
            else { return }
        }

        // Liveness over freshness: a dead target keeps the transcript in
        // recovery. Never substitute whatever is frontmost now.
        let alive = await targetService.isAlive(context.target)
        guard currentSessionID == sessionID else { return }
        guard alive else {
            // Terminal first (cancel-wins over in-flight restore).
            currentSessionID = nil
            recovery = KeptRecovery(
                transcript: Transcript(text: final),
                expectedBundleID: context.target.bundleIdentifier
            )
            state = .failed(context, .targetGone)
            await restoreMedia(sessionID: sessionID)
            log.info("failed target-gone, transcript preserved \(sessionID.uuidString.prefix(8), privacy: .public)")
            log.info("PERF pressToReady=\(self.pressToReadyMs ?? -1, privacy: .public)ms finalize=\(finalizeMs, privacy: .public)ms cleanup=\(cleanupMs, privacy: .public)ms outcome=target-gone")
            announce(.failed)
            return
        }

        state = .inserting(context)
        let insertBeganAt = ContinuousClock.now
        let tInsert = PerfTrace.begin(.insert)
        let result = await inserter.insert(
            final,
            into: context.target,
            locale: localeProvider?(),
            isSnippet: processed.matchedSnippet,
            isCancelled: { [activeSessionBox] in !activeSessionBox.matches(sessionID) }
        )
        PerfTrace.end(.insert, tInsert)
        let insertMs = PerfTrace.ms(insertBeganAt.duration(to: .now))
        log.info("PERF insert=\(insertMs, privacy: .public)ms")

        guard currentSessionID == sessionID else { return }
        // Terminal state + recovery FIRST, media restore AFTER: if cancel()
        // lands during the restore await it must win, not be overwritten by
        // a switch that runs only after the suspension point.
        currentSessionID = nil
        log.info("PERF pressToReady=\(self.pressToReadyMs ?? -1, privacy: .public)ms finalize=\(finalizeMs, privacy: .public)ms cleanup=\(cleanupMs, privacy: .public)ms insert=\(insertMs, privacy: .public)ms")
        switch result {
        case .inserted:
            lastInsertedSessionID = sessionID
            state = .completed(context)
            if let watcher = correctionWatcher {
                let actualInserted = await inserter.lastInsertedText() ?? final
                let targetApp = context.target
                Task { await watcher.startWatching(inserted: actualInserted, target: targetApp) }
            }
            log.info("completed, inserted \(final.count, privacy: .public) chars into \(context.target.bundleIdentifier ?? "?", privacy: .public)")
        case .recoverableFailure(let reason):
            // No false success: the transcript stays recoverable.
            recovery = KeptRecovery(
                transcript: Transcript(text: final),
                expectedBundleID: context.target.bundleIdentifier
            )
            state = .failed(context, .insertionFailed(reason))
            announce(.failed)
            log.info("failed insertion, transcript preserved \(sessionID.uuidString.prefix(8), privacy: .public) reason=\(reason, privacy: .public)")
        case .noEditableField:
            // Void-paste divert: focus with nowhere to paste. Same
            // recoverability as insertion failure, distinct case so the
            // catcher (and only the catcher) fires for it.
            recovery = KeptRecovery(
                transcript: Transcript(text: final),
                expectedBundleID: context.target.bundleIdentifier
            )
            state = .failed(context, .noTextField)
            announce(.failed)
            log.info("failed no-text-field, transcript preserved \(sessionID.uuidString.prefix(8), privacy: .public)")
        }
        await restoreMedia(sessionID: sessionID)
    }

    /// E1 Auto Cleanup race: polish the finalized text BEFORE insertion and
    /// race it against `autoCleanupTimeout`. Returns the text to insert plus
    /// whether it was rewritten. Fail-open everywhere: None / disabled /
    /// unavailable / timeout / error / empty / identical ⇒ `(clean, false)`.
    /// Runs inside finalization (structured, never detached — a parked
    /// stream must never wedge finish): the timeout task bounds every path,
    /// and the caller re-checks session identity before inserting.
    /// `currentWork` feeds the pill for the race duration (cleared in defer
    /// and in `cancel`, so no path strands the beat).
    private func cleanedText(_ clean: String, target: TargetApplication, sessionID: UUID) async -> (String, Bool) {
        guard let polish else { return (clean, false) }
        guard clean.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) else {
            return (clean, false)
        }
        let effective = resolveCleanup(for: target.bundleIdentifier)
        guard effective.enabled, let job = effective.job else { return (clean, false) }
        guard polish.availability() == .available else { return (clean, false) }
        currentWork = .cleaningUp
        defer { currentWork = nil }
        let task = Task<(String, Bool), Never> {
            guard let polished = await racePolishText(
                polish: polish, text: clean, job: job, timeout: Self.autoCleanupTimeout
            ),
                !polished.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                polished != clean
            else {
                return (clean, false)
            }
            return (polished, true)
        }
        polishTask = task
        let outcome = await task.value
        if polishTask == task {
            polishTask = nil
        }
        return outcome
    }

    /// Final transcript processing:
    /// 1. Exact voice-triggered snippets always win verbatim.
    /// 2. When `CleanupTaggerV3.1` is installed & enabled for English, runs the
    ///    ModernBERT Span-CRF + bilinear punctuation + ITN tagger (~15–30 ms on
    ///    CPU) with Oto's enabled dictionary terms protected, then applies
    ///    dictionary replacements.
    /// 3. Otherwise (or on deadline/non-English/not installed), falls back
    ///    seamlessly to deterministic `<0.5 ms` `SpeechCleanupEngine` + dictionary.
    private func processFinalTranscript(
        _ raw: String,
        for target: TargetApplication
    ) async -> ProcessedTranscript {
        let trimmedRaw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRaw.isEmpty else {
            sessionScreenVocabTask?.cancel()
            sessionScreenVocabTask = nil
            return ProcessedTranscript(text: "", matchedSnippet: false)
        }
        let locale = localeProvider?()
        let settings = speechCleanupProvider?() ?? pipeline.defaultCleanupSettings

        // Exact voice snippets win verbatim; check before awaiting AX screen vocab.
        if let expansion = pipeline.matchVoiceSnippet(
            trimmedRaw,
            for: target,
            locale: locale,
            cleanupSettings: settings
        ) {
            sessionScreenVocabTask?.cancel()
            sessionScreenVocabTask = nil
            return ProcessedTranscript(text: expansion, matchedSnippet: true)
        }

        let screenTerms: [String]
        if let vocabTask = sessionScreenVocabTask {
            sessionScreenVocabTask = nil
            // Bound AX screen-vocab wait (250 ms) so a wedged target app's AX
            // server can never stall dictation finalization indefinitely.
            screenTerms = await Self.awaitScreenVocab(vocabTask, timeout: .milliseconds(250))
        } else {
            screenTerms = []
        }

        let userTerms = Self.contextualStrings(
            from: pipeline.dictionaryRules,
            for: target.bundleIdentifier
        )
        let combinedVocabulary = userTerms + screenTerms
        let langCode = locale?.language.languageCode?.identifier.lowercased() ?? "en"

        var text: String?
        if let cleanupV3,
           settings.neuralCleanupEnabled,
           settings.isAnyEnabled,
           langCode == "en",
           cleanupV3.isInstalled
        {
            let engine = engineProvider?() ?? .appleSpeech
            let casual = CleanupStylePolicy.isCasual(bundleIdentifier: target.bundleIdentifier)
            if let neuralCleaned = await cleanupV3.clean(
                raw,
                engine: engine,
                casual: casual,
                protectedTerms: combinedVocabulary
            ) {
                var candidate = neuralCleaned
                if settings.spokenFormatting {
                    var fmtOnly = SpeechCleanupSettings.disabled
                    fmtOnly.spokenFormatting = true
                    candidate = SpeechCleanupEngine.clean(candidate, locale: locale, settings: fmtOnly)
                }
                text = candidate
            }
        }

        if text == nil {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                return ProcessedTranscript(text: "", matchedSnippet: false)
            }
            text = settings.isAnyEnabled
                ? SpeechCleanupEngine.clean(
                    trimmed,
                    locale: locale,
                    settings: settings,
                    isStreamingPartial: false
                )
                : trimmed
        }

        var working = text ?? ""
        if settings.removeFillers || settings.autoPunctuation || settings.neuralCleanupEnabled {
            working = TechTermsCorrector.apply(
                to: working,
                userVocabulary: userTerms,
                locale: locale
            )
            if !userTerms.isEmpty || !screenTerms.isEmpty {
                working = SoundAlikeVocabulary.apply(
                    userTerms: userTerms,
                    screenTerms: screenTerms,
                    in: working,
                    locale: locale
                )
            }
        }

        let final = pipeline.applyDictionaryOnly(to: working, for: target)
        return ProcessedTranscript(text: final, matchedSnippet: false)
    }

    // MARK: - Live streaming partials

    private func handlePartialUpdate(_ update: SpeechPartialUpdate, sessionID: UUID) {
        guard currentSessionID == sessionID,
              case .recording(let context) = state
        else { return }

        let rawCommitted = update.committedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawVolatile = update.volatileText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawCommitted.isEmpty || !rawVolatile.isEmpty else { return }

        let locale = localeProvider?()
        let cleanup = speechCleanupProvider?() ?? pipeline.defaultCleanupSettings
        var committedCache = liveCommittedCache
        var activeCache = liveActiveCache
        let (committed, volatile) = Self.formatLiveTranscript(
            rawCommitted: rawCommitted,
            rawVolatile: rawVolatile,
            pipeline: pipeline,
            target: context.target,
            locale: locale,
            cleanup: cleanup,
            committedCache: &committedCache,
            activeCache: &activeCache
        )
        liveCommittedCache = committedCache
        liveActiveCache = activeCache
        guard !committed.isEmpty || !volatile.isEmpty else { return }

        if let existing = liveTranscript,
           existing.sessionID == sessionID,
           existing.committedText == committed,
           existing.volatileText == volatile
        {
            return
        }
        liveTranscriptSequence &+= 1
        setLiveTranscript(LiveTranscriptSnapshot(
            sessionID: sessionID,
            committedText: committed,
            volatileText: volatile,
            sequence: liveTranscriptSequence
        ))
    }

    nonisolated struct LiveCommittedCache: Sendable, Equatable {
        let raw: String
        let targetBundleID: String?
        let localeID: String?
        let cleanup: SpeechCleanupSettings
        let cleaned: String
    }

    /// Formats committed + volatile spans together so fillers and reversals
    /// spanning the seam resolve cleanly in real time while preserving the
    /// sharp committed prefix vs blurred volatile tail boundary.
    nonisolated static func formatLiveTranscript(
        rawCommitted: String,
        rawVolatile: String,
        pipeline: TranscriptPipeline,
        target: TargetApplication,
        locale: Locale?,
        cleanup: SpeechCleanupSettings,
        committedCache: inout LiveCommittedCache?,
        activeCache: inout LiveCommittedCache?
    ) -> (committed: String, volatile: String) {
        let localeID = locale?.identifier
        // Freeze completed sentences: cleaning is sentence-local beyond
        // casing, so text up to the last terminator in the committed span
        // never changes as volatile grows. Only the active sentence tail
        // (+ volatile) reprocesses per partial.
        // Incremental sentence-freezing cache: freeze completed sentences
        // BEFORE the active sentence so long dictations stay O(1) while
        // preserving paragraph newlines, CJK spaceless scripts, abbreviations,
        // and cross-sentence reversals. `activeCache` caches `activeRaw`
        // alongside `committedCache` so volatile-only ticks avoid re-cleaning
        // `activeRaw` even after earlier sentences are frozen.
        let (frozenRaw, splitSeparator, activeRaw) = Self.splitFrozenSentencePrefix(rawCommitted)

        let cleanedFrozen: String
        if frozenRaw.isEmpty {
            cleanedFrozen = ""
        } else if let cached = committedCache,
                  cached.raw == frozenRaw,
                  cached.targetBundleID == target.bundleIdentifier,
                  cached.localeID == localeID,
                  cached.cleanup == cleanup
        {
            cleanedFrozen = cached.cleaned
        } else {
            let computed = pipeline.processStreaming(
                frozenRaw,
                for: target,
                locale: locale,
                cleanupSettings: cleanup,
                isStreamingPartial: false
            )
            committedCache = LiveCommittedCache(
                raw: frozenRaw,
                targetBundleID: target.bundleIdentifier,
                localeID: localeID,
                cleanup: cleanup,
                cleaned: computed
            )
            cleanedFrozen = computed
        }

        let tailJoined: String
        if activeRaw.isEmpty {
            tailJoined = rawVolatile
        } else if rawVolatile.isEmpty {
            tailJoined = activeRaw
        } else if activeRaw.hasSuffix("\n") || rawVolatile.hasPrefix("\n")
            || activeRaw.last.map(CohereStreamingStabilizer.isSpaceless) == true
            || rawVolatile.first.map(CohereStreamingStabilizer.isSpaceless) == true
        {
            tailJoined = activeRaw + rawVolatile
        } else {
            tailJoined = activeRaw + " " + rawVolatile
        }
        let cleanedTail = tailJoined.isEmpty ? "" : pipeline.processStreaming(
            tailJoined,
            for: target,
            locale: locale,
            cleanupSettings: cleanup,
            isStreamingPartial: true
        )
        let cleanedCombined = Self.joinCleanedLive(cleanedFrozen, cleanedTail, separator: splitSeparator)
        guard !cleanedCombined.isEmpty else { return ("", "") }

        if rawCommitted.isEmpty {
            return ("", cleanedCombined)
        }
        if rawVolatile.isEmpty {
            return (cleanedCombined, "")
        }

        let cleanedActive: String
        if activeRaw.isEmpty {
            cleanedActive = ""
        } else if let cached = activeCache,
                  cached.raw == activeRaw,
                  cached.targetBundleID == target.bundleIdentifier,
                  cached.localeID == localeID,
                  cached.cleanup == cleanup
        {
            cleanedActive = cached.cleaned
        } else {
            let computed = pipeline.processStreaming(
                activeRaw,
                for: target,
                locale: locale,
                cleanupSettings: cleanup,
                isStreamingPartial: true
            )
            activeCache = LiveCommittedCache(
                raw: activeRaw,
                targetBundleID: target.bundleIdentifier,
                localeID: localeID,
                cleanup: cleanup,
                cleaned: computed
            )
            cleanedActive = computed
        }
        let cleanedCommitted = Self.joinCleanedLive(cleanedFrozen, cleanedActive, separator: splitSeparator)
        guard !cleanedCommitted.isEmpty else {
            return ("", cleanedCombined)
        }

        // Fast path: combined text still begins with the cleaned committed prefix.
        if cleanedCombined.hasPrefix(cleanedCommitted) {
            let tail = String(cleanedCombined.dropFirst(cleanedCommitted.count))
                .trimmingCharacters(in: .whitespaces)
            return (cleanedCommitted, tail)
        }

        // CJK / spaceless scripts: split on longest matching grapheme cluster
        // prefix so we never inject spaces between characters.
        if cleanedCommitted.contains(where: CohereStreamingStabilizer.isSpaceless)
            || cleanedCombined.contains(where: CohereStreamingStabilizer.isSpaceless)
        {
            var i = cleanedCommitted.startIndex
            var j = cleanedCombined.startIndex
            while i < cleanedCommitted.endIndex, j < cleanedCombined.endIndex,
                  cleanedCommitted[i] == cleanedCombined[j]
            {
                i = cleanedCommitted.index(after: i)
                j = cleanedCombined.index(after: j)
            }
            let sharp = String(cleanedCombined[..<j])
            let blurred = String(cleanedCombined[j...]).trimmingCharacters(in: .whitespaces)
            return (sharp, blurred)
        }

        // Reversal or punctuation rewrite shifted the seam: split at the
        // longest matching word prefix so only the newly rewritten tail blurs.
        let committedWords = cleanedCommitted.split(whereSeparator: \.isWhitespace).map(String.init)
        let combinedWords = cleanedCombined.split(whereSeparator: \.isWhitespace).map(String.init)
        let shared = CohereStreamingStabilizer.longestAgreedPrefixCount(
            previous: committedWords,
            current: combinedWords
        )
        let sharp = combinedWords.prefix(shared).joined(separator: " ")
        let blurred = combinedWords.dropFirst(shared).joined(separator: " ")
        return (sharp, blurred)
    }

    nonisolated static func formatLiveTranscript(
        rawCommitted: String,
        rawVolatile: String,
        pipeline: TranscriptPipeline,
        target: TargetApplication,
        locale: Locale?,
        cleanup: SpeechCleanupSettings,
        committedCache: inout LiveCommittedCache?
    ) -> (committed: String, volatile: String) {
        var unusedActive: LiveCommittedCache?
        return formatLiveTranscript(
            rawCommitted: rawCommitted,
            rawVolatile: rawVolatile,
            pipeline: pipeline,
            target: target,
            locale: locale,
            cleanup: cleanup,
            committedCache: &committedCache,
            activeCache: &unusedActive
        )
    }

    private nonisolated static let liveSplitAbbreviations: Set<String> = [
        "e.g", "i.e", "dr", "mr", "mrs", "ms", "vs", "jr", "sr", "etc", "st", "prof", "fig", "no",
    ]

    /// Splits committed text at safe sentence boundaries while keeping the
    /// final sentence active (so cross-sentence reversals & unpunctuated
    /// partials stay intact), preserving paragraph newlines and CJK spaceless
    /// scripts, and never splitting abbreviations (`e.g.`, `Dr.`, `vs.`).
    nonisolated static func splitFrozenSentencePrefix(_ raw: String) -> (frozen: String, separator: String, active: String) {
        var boundaries: [(splitIndex: String.Index, separator: String, activeStart: String.Index)] = []
        var i = raw.startIndex
        while i < raw.endIndex {
            let ch = raw[i]
            let isCJKTerm = (ch == "。" || ch == "！" || ch == "？")
            let isLatinTerm = (ch == "." || ch == "!" || ch == "?")
            if isCJKTerm || isLatinTerm {
                let next = raw.index(after: i)
                var valid = true
                if ch == "." {
                    // Never split after common abbreviations or single-letter initials.
                    var wordStart = i
                    while wordStart > raw.startIndex {
                        let prev = raw.index(before: wordStart)
                        if raw[prev].isLetter || raw[prev] == "." {
                            wordStart = prev
                        } else {
                            break
                        }
                    }
                    let token = raw[wordStart..<i].lowercased()
                    if token.count == 1 || liveSplitAbbreviations.contains(token) {
                        valid = false
                    }
                }
                if valid {
                    if isCJKTerm {
                        var activeStart = next
                        var sawNewline = false
                        while activeStart < raw.endIndex, raw[activeStart] == " " || raw[activeStart] == "\n" {
                            if raw[activeStart] == "\n" { sawNewline = true }
                            activeStart = raw.index(after: activeStart)
                        }
                        if activeStart < raw.endIndex {
                            boundaries.append((next, sawNewline ? "\n" : "", activeStart))
                        }
                    } else if next < raw.endIndex && (raw[next] == " " || raw[next] == "\n") {
                        var activeStart = next
                        var sawNewline = false
                        while activeStart < raw.endIndex, raw[activeStart] == " " || raw[activeStart] == "\n" {
                            if raw[activeStart] == "\n" { sawNewline = true }
                            activeStart = raw.index(after: activeStart)
                        }
                        if activeStart < raw.endIndex {
                            boundaries.append((next, sawNewline ? "\n" : " ", activeStart))
                        }
                    }
                }
            }
            i = raw.index(after: i)
        }
        // Keep at least one boundary's trailing sentence active; freeze up to
        // the latest boundary that has real active text following it.
        guard let last = boundaries.last else { return ("", " ", raw) }
        let frozen = String(raw[..<last.splitIndex])
        let active = String(raw[last.activeStart...])
        return (frozen, last.separator, active)
    }

    private nonisolated static func joinCleanedLive(
        _ a: String,
        _ b: String,
        separator: String = " "
    ) -> String {
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        if separator == "\n" { return a + "\n" + b }
        if separator.isEmpty
            || a.last.map(CohereStreamingStabilizer.isSpaceless) == true
            || b.first.map(CohereStreamingStabilizer.isSpaceless) == true
        {
            return a + b
        }
        return a + separator + b
    }

    /// Awaits a detached screen-vocabulary task up to `timeout`; cancels and
    /// falls back to `[]` if an unresponsive AX server exceeds the budget.
    private nonisolated static func awaitScreenVocab(
        _ task: Task<[String], Never>,
        timeout: Duration
    ) async -> [String] {
        await withTaskGroup(of: [String]?.self) { group in
            group.addTask { await task.value }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            if let terms = first {
                return terms
            }
            task.cancel()
            return []
        }
    }
}
