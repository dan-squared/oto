# Plan: Live Preview Word Stability & Zero-Flicker Rendering

## Goal
Eliminate the two UX blemishes observed in the expanded Liquid Glass Live Preview Flow Bar:
1. **Word-choice hesitation / hypothesis thrashing** — stop displaying raw, unstable mid-word ASR guesses (e.g., `"WordPress"` → `"words"`, trailing hesitation fillers) before the recognizer settles on a word.
2. **Visual flicker** — eliminate every source of redraw flash, re-blurring, mid-morph line reflow, and Core Image filter handoff pop in `StreamingCaptionView` and `PillLayers`.

---

## Spec Sources & SDK Facts Verified

Verified directly against local `MacOSX27.2.sdk` (`/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX27.2.sdk`):
- `Speech.swiftmodule/arm64e-apple-macos.swiftinterface` (lines 376–388):
  - `SpeechTranscriber.ReportingOption` cases: `.volatileResults`, `.alternativeTranscriptions`, `.fastResults` (`@available(anyAppleOS 26, *)`).
  - `AppleSpeechService.swift:229-231` currently enables `[.volatileResults, .fastResults]`. `.fastResults` requests extra-eager low-latency interim hypotheses at the cost of stability/accuracy, directly causing mid-syllable wild guesses before context lands.
- Verified directly in Oto source:
  - `Oto/UI/FlowBar/StreamingCaptionView.swift:402-430`: `StreamingWordRevealTracker.alignOverlap` compares exact raw strings (`previous[prefixMatch] == current[prefixMatch]`). Any punctuation or casing adjustment (`"great"` → `"great,"`, `"so"` → `"So"`) breaks alignment and re-blurs every following word (or the entire pill if word 0 changes).
  - `Oto/UI/FlowBar/StreamingCaptionView.swift:556-573`: `StreamingCaptionView.update(committed:volatile:...)` concatenates `committed + volatile` and animates **unconfirmed volatile words** straight to crisp 100% white, exposing every ASR hesitation.
  - `Oto/UI/FlowBar/StreamingCaptionView.swift:601-614` + `Oto/UI/FlowBar/PillLayers.swift:603-613`: during every 200 ms `CADisplayLink` width morph, `layoutVisualElements` updates `streamingCaption.frame.width` on every vsync frame → triggers `StreamingCaptionView.layout()` → calls `rebuildAttributedPasses()` + `positionCaret()` at 120 Hz, causing mid-morph line wrapping jumps and 24× `CIGaussianBlur` re-rasterizations per word.
  - `Oto/UI/FlowBar/StreamingCaptionView.swift:661-713`: `rebuildAttributedPasses()` overwrites `attributedText` on *all* active `burstViews` even when unchanged, and `scheduleNextPrune` removes a `CIGaussianBlur(radius=0)` overlay in the same turn `settledView` is marked `needsDisplay = true` (producing a 1-frame compositing/gamma pop). `updateTopFadeMask()` also reassigns `layer?.mask = topFadeMask` on every update/layout.
  - `Oto/Services/Cohere/CohereStreamingStabilizer.swift:57-60`: computes LocalAgreement-2 (`committedWordCount`), but still forwards the unconfirmed `windowVolatile` tail unconditionally.
  - `Oto/UI/FlowBar/FlowBarController.swift:590-615`: streaming `pillWidth` and `pillHeight` shrink and re-grow whenever a volatile word shortens/lengthens, causing capsule width jitter.

---

## Assumptions Questioned

1. **Should we hide `volatileText` completely?**
   - *No.* On Apple Speech, `result.isFinal` can lag several seconds (full phrase/clause boundary). Showing *only* `isFinal` would make live preview feel frozen for 2–4 seconds at a time.
   - Instead: drop `.fastResults` (keep `[.volatileResults]`), and apply a **display-layer stability filter** in `DictationCoordinator`:
     - Words in `committedText` always display immediately.
     - Words in `volatileText` only become display-eligible once **2 consecutive partial updates agree** on the normalized word prefix (LocalAgreement-2), **or** after a short settle timer (`260 ms` of no newer revision, so the last word before a pause still glides in promptly).
     - Suppress lone trailing vocal fillers (`um`, `uh`, `er`, `ah`, `hmm`) in the volatile tail so hesitation sounds never flash in and vanish.
     - **Important**: The final authoritative transcript delivered on `finish()` is **100% untouched** — stabilization is strictly display-only for `liveTranscript`.
2. **Will existing `FlowBarStreamingTests` still pass with display stabilization?**
   - Check `FlowBarStreamingTests.controllerExpandsOnLivePartial` (`OtoTests/FlowBar/FlowBarStreamingTests.swift:159-168`): it emits a single `SpeechPartialUpdate` with non-empty `committedText` (`"Most people..."`) AND `volatileText` (`"strange part of it"`). Because `committedText` always displays immediately, the pill still expands on the very first partial! And if `committedText` is empty on partial #1 and a word appears in `volatileText`, it will appear immediately on partial #2 (agreement) or after the 260 ms settle timer.
3. **Is laying out `StreamingCaptionView` at target width safe visually during capsule morphs?**
   - Yes: `streamingCaption` sits inside `ink` which is clipped by `inkMask` (the animating capsule silhouette). Fixing `streamingCaption.frame.width` to the **target** content width (and height to target content height) while `glass` + `inkMask` smoothly expand over 200 ms means the text never re-wraps mid-morph and never shifts vertically between 1/2/3 lines.

---

## Exact File Changes

### 1. Eliminate Word-Choice Hesitation (Display-Only Stabilization)
- **`Oto/Services/AppleSpeechService.swift`**
  - Change streaming `reportingOptions` from `[.volatileResults, .fastResults]` to `[.volatileResults]` so Apple Speech stops emitting premature mid-syllable guesses.
- **`Oto/Models/StreamingTranscript.swift`** (or pure `LiveTranscriptStabilizer` struct in `StreamingTranscript.swift`)
  - Add a pure, unit-tested `LiveTranscriptStabilizer` (LocalAgreement-2 over normalized words across consecutive volatile updates):
    - Always passes `committedText` through unchanged.
    - Tracks `previousVolatileWords` and monotonically advances `confirmedVolatileCount` when consecutive partials agree on normalized words (using `CohereStreamingStabilizer.normalizeWord`).
    - Exposes `stableDisplayText(committed:volatile:includeUnconfirmedTail:)` — returns confirmed words immediately (`includeUnconfirmedTail: false`), or flushes the settled tail (`includeUnconfirmedTail: true`) once a `260 ms` quiet settle timer fires.
    - Strips bare trailing filler words (`um`, `uh`, `er`, `ah`, `hmm`) from unconfirmed volatile tails.
    - Never drops already-displayed confirmed words back to empty unless the recognizer truly rewrote an earlier committed prefix.
- **`Oto/Coordinator/DictationCoordinator.swift`**
  - Hold a per-session `liveStabilizer = LiveTranscriptStabilizer()` + cancellable `liveSettleTask: Task<Void, Never>?` (cleared on `begin`, `finish`, `cancel`, failure).
  - In `handlePartialUpdate`:
    - Run `liveStabilizer.ingest(committed:volatile:)` → publish confirmed display immediately.
    - Schedule a `260 ms` settle task that flushes the remaining quiet tail if no newer partial supersedes it (so pausing mid-sentence still reveals the final word smoothly, without showing mid-speech thrashing).
  - Keep `formatLiveTranscript` deterministic and untouched for existing unit tests.

### 2. Eliminate All 4 Sources of Live Preview Flicker
- **`Oto/UI/FlowBar/StreamingCaptionView.swift`**
  - **Normalized `alignOverlap`**: Compare normalized words (case-insensitive, stripped outer punctuation) in `StreamingWordRevealTracker.alignOverlap` so adding a comma or fixing capitalization updates text silently in-place without re-blurring subsequent words or the entire pill.
  - **Zero-pop burst handoff**:
    - In `CaptionPassView.attributedText.didSet`: guard `guard attributedText != oldValue else { return }` so unchanged active `burstViews` never re-rasterize on new partials.
    - In `pruneExpired` handoff: update `settledView.attributedText` and force `settledView.displayIfNeeded()` inside `CATransaction` (actions disabled) **before** removing expired `burstViews`, eliminating the 1-frame blank/gamma flash between filtered overlay and settled layer.
    - Keep `startBlurRadius` subtle (`2.5 pt`, `startOpacity: 0.45`, `revealDuration: 0.18s`) so transitions feel crisp rather than hazy.
  - **Eliminate redundant caret/mask work**:
    - In `updateTopFadeMask()`: only mutate `topFadeMask.frame` or `layer?.mask` when actually changed.
    - In `update()` / `layout()`: only call `positionCaret()` when `textChanged || widthChanged`.
- **`Oto/UI/FlowBar/PillLayers.swift`**
  - In `layoutVisualElements`: size `streamingCaption` using `targetWidth` and `targetHeight` (instead of animating intermediate `displayedWidth` / `displayedHeight`) so `StreamingCaptionView.layout()` NEVER fires at 120 Hz during width morphs and text never re-wraps mid-animation.
- **`Oto/UI/FlowBar/FlowBarController.swift`**
  - Track `streamingHighWaterWidth: CGFloat` and `streamingHighWaterHeight: CGFloat` per active `.recording` session (reset when `activeStreamingMetrics == nil` or session ID changes) so the Liquid Glass capsule grows smoothly and never jitters narrower on minor text revisions.

### 3. Tests
- **`OtoTests/FlowBar/FlowBarStreamingTests.swift`**
  - Add tests verifying:
    1. `LiveTranscriptStabilizer` suppresses single-frame volatile guesses (`"choosing WordPress"` → `"choosing words"`) until 2-pass agreement or settle flush, and drops bare trailing fillers.
    2. `StreamingWordRevealTracker.alignOverlap` does NOT re-blur words when punctuation or capitalization changes (`"hello world"` → `"Hello, world today"` keeps `"Hello, world"` settled and reveals only `"today"`).
    3. `FlowBarController` pill width stays monotonic (never shrinks/jitters) across minor volatile length dips within one session and resets on new session.

---

## Verification Steps
1. `xcodebuild test -scheme Oto -destination 'platform=macOS' -only-testing:OtoTests/FlowBarStreamingTests -only-testing:OtoTests/StreamingDictationTests`
2. Full suite: `xcodebuild test -scheme Oto -destination 'platform=macOS' -only-testing:OtoTests` (all tests green).
3. `xcodebuild -scheme Oto -destination 'platform=macOS' build` (`BUILD SUCCEEDED`).
4. Live manual check in packaged `.app`: dictate a multi-sentence passage with pauses and homophones on both Apple Speech and Cohere Nano; confirm zero `"WordPress"`-style guess flashes, zero punctuation re-blur, zero mid-morph text reflow, and zero burst-expiry flicker.

---

## Risks / Deferred Decisions
- **Latency tradeoff on the very last word**: Holding unconfirmed volatile words until 2-pass agreement (or 260 ms settle) adds ~100–260 ms before a brand-new trailing word appears. This is intentional — it is the exact mechanism that prevents showing the recognizer's hesitation. If 260 ms feels slightly slow on pauses, it is a single constant (`settleDelay`) that can be tuned (e.g., 180–260 ms).
- **Multi-word revisions**: If the recognizer revises an *earlier* already-displayed word (rare after 2-pass agreement), `alignOverlap` will update that word cleanly without re-blurring preceding words.

## Open Questions
- Do you want the unconfirmed trailing word completely hidden until confirmed/settled (cleanest, zero hesitation — recommended), or shown softly dimmed at low opacity while deciding?
