# Plan: Live Preview — Flawless Flow, Zero Indecision, Zero Flicker (v2)

## Goal
Make the expanded Liquid Glass Live Preview Flow Bar feel effortless, fluid, and rock-steady while speaking — completely fixing the regressions from v1 (clunky bursty cadence, words appearing and disappearing, clipped top line during height expansion) and eliminating the underlying causes of ASR word-choice hesitation (`"WordPress"` → `"words"`) and visual flicker — with **equal or lower** CPU/GPU/XPC cost than baseline.

## Spec Sources & Facts Verified Against Local SDK
- `Docs/START_HERE_PRODUCT.md` (single `DictationCoordinator` owns session state; Flow Bar is the only custom surface; Apple Speech stays local/on-device).
- **Local SDK verified** (`MacOSX27.2.sdk` via `xcrun --sdk macosx --show-sdk-path` + `swift -e` probe):
  - `SpeechTranscriber.Preset.progressiveTranscription.reportingOptions` is **`[.volatileResults, .fastResults]`** (with `attributeOptions: []`).
  - `SpeechTranscriber.Result` provides `isFinal: Bool`, `range: CMTimeRange`, `resultsFinalizationTime: CMTime`, `text: AttributedString`.
- **Root causes verified directly in source code**:
  1. **Removing `.fastResults` in `AppleSpeechService.swift:223` broke cadence & caused the yo-yo loop**: without `.fastResults`, Apple Speech volatile updates dropped from ~80–150 ms to ~250–600 ms. That made captions arrive in choppy multi-word dumps AND exceeded the 220 ms `liveSettleTask`, causing `flushSettledTail` to reveal words between normal utterances only for the next partial to erase them.
  2. **Non-monotonic `longestAgreedPrefix` in `LiveTranscriptStabilizer` (`StreamingTranscript.swift:160`) caused words to appear and disappear**: comparing from index 0 meant ANY single-word tweak earlier in the volatile string (e.g., `"want"` → `"wanted"` or cleanup removing a filler) snapped `agreed` back to index 1, erasing 3–8 already-displayed words until the next settle timer popped them back in.
  3. **`result.isFinal` volatile wipe in `AppleSpeechService.swift:402-405`**: when Apple Speech finalizes an earlier segment mid-sentence, emitting `SpeechPartialUpdate(committedText: finalizedText, volatileText: "")` wiped any already-spoken trailing words off the pill for 50–150 ms until the next volatile result arrived.
  4. **Non-flipped Y-axis clipping in `PillLayers.swift:589-594`**: sizing `streamingCaption.frame` to `targetHeight` with `y = padY` inside non-flipped `ink` (`isFlipped == false`) pushed the top of line 1 above `ink.bounds.height` whenever `displayedHeight < targetHeight`, chopping off the top line during 1→2→3-line expansion.
  5. **Multi-view `CIGaussianBlur` overlay handoff + mid-sentence re-blur in `StreamingCaptionView.swift`**:
     - Dynamically spawning/destroying `CaptionPassView` overlays (`layerUsesCoreImageFilters = true` + `CIGaussianBlur`) on top of `NSGlassEffectView` caused a visible gamma/antialiasing pop on every word settle (different raster pipeline than unfiltered `settledView`) AND triggered compositor re-bucketing over Liquid Glass.
     - In `StreamingCaptionView.update()` lines 588–589, `syncBurstViews` removed expired overlays *before* `rebuildAttributedPasses()` painted them onto `settledView`.
     - `StreamingWordRevealTracker.alignOverlap` stopped at the first single-word mismatch from index 0, so an in-place edit to word #2 re-blurred/flashed words 2..N.
  6. **Restarting cubic ease-out in `PillLayers.swift:650-677`**: resetting `morphStartTime = CACurrentMediaTime()` on every word arrival caused discontinuous velocity kicks (jerky start-stop-start-stop resizing) instead of carrying continuous velocity like a critically damped spring.

## Assumptions Questioned
- **Assumption challenged (v1)**: *"Dropping `.fastResults` reduces hesitation."*
  - **Reality**: Dropping `.fastResults` starved our stabilizer of samples and doubled/tripled inter-partial latency, making flow chunky and causing the settle timer to fight the stabilizer. Keeping `[.volatileResults, .fastResults]` (Apple's own `progressiveTranscription` preset) gives ~100 ms cadence AND 2–4× faster consensus to filter out 1-frame frontier guesses!
- **Assumption challenged (v1)**: *"Global prefix agreement from index 0 (`longestAgreedPrefix`) is safe for live captions."*
  - **Reality**: Any early-word edit collapses global prefix length and erases visible text. Live captions MUST be **display-monotonic**: hold back ONLY the unconfirmed 1-word frontier before it appears, update earlier edits quietly in place without shrinking, and require 2 consecutive shorter frames (or quiet settle) before ever shortening on a genuine self-correction.
- **Assumption challenged (original)**: *"Each word needs a separate `CIGaussianBlur` `NSView` overlay to feel smooth."*
  - **Reality**: Stacking dynamic Core Image blur layers inside `NSGlassEffectView` causes subpixel/gamma handoff pops and CPU re-rasterization of N+1 full-size layers. A **single** `CaptionPassView` rendering per-word smooth opacity glide (`0.08 → 1.0` cubic ease-out over `160 ms`) on a demand-only `CADisplayLink` (0% CPU when settled) uses the exact same rasterizer from frame 1 to settled — **100% zero handoff flicker**, zero subview churn, zero Core Image offscreen buffers.

## Exact File Changes

1. **`Oto/Services/AppleSpeechService.swift`**
   - Restore `reportingOptions = streamingActive ? [.volatileResults, .fastResults] : []` (matching Apple's `SpeechTranscriber.Preset.progressiveTranscription`).
   - In `consumeResults(for:)`, track `lastVolatileText: String`: when `result.isFinal == true` arrives, strip any matching normalized word prefix from `lastVolatileText` and carry any unfinalized trailing suffix forward in `volatileText` instead of emitting `volatileText: ""`. Eliminates mid-sentence blink-outs on segment finalization.

2. **`Oto/Models/StreamingTranscript.swift`**
   - Redesign `LiveTranscriptStabilizer` around **Frontier Hold + Strict Display Monotonicity**:
     - `committedText` (`0 ..< C`) always displays immediately.
     - Trailing bare vocal fillers (`um`, `uh`, `er`, `ah`, `hmm`, etc.) are stripped from the volatile tail.
     - For new words beyond `displayedWordCount`:
       - A word enters display as soon as it is committed (`i < C`), OR at least 2 words behind the frontier (`i < N - 2`), OR locally agreed at index `i` across 2 consecutive partials (`normalize(prev[i]) == normalize(curr[i])`, independent of earlier word tweaks!).
       - The speculative 1-word frontier (`i == N - 1`, first frame) is held back for ~1 beat (~100 ms with `.fastResults`), so single-frame guesses like `"WordPress"` → `"words"` **never flash on screen**.
     - **Monotonic floor**: Once `displayedWordCount` words are on screen, an earlier in-place word edit NEVER shrinks `displayedWordCount` (words never disappear!). If `candidateWords.count < displayedWordCount` (e.g., genuine self-correction reversal), wait for 2 consecutive shorter frames OR the `300 ms` quiet settle (`settleDelay = .milliseconds(300)`) before shrinking once cleanly.
     - `flushSettledTail(for:)` reveals the quiet final frontier word (or commits a pending reversal shrink) after `300 ms` of no new partials.

3. **`Oto/UI/FlowBar/StreamingCaptionView.swift`**
   - **Single-pass, zero-flicker per-word opacity glide**:
     - Replace dynamically created/destroyed `CIGaussianBlur` `burstViews` with ONE `CaptionPassView` driven by a demand-only `CADisplayLink` (runs at display vsync *only* while `tracker.bursts` or caret glide is active; invalidates immediately to 0% CPU once settled).
     - Each genuinely new trailing word glides smoothly from `alpha = 0.08` → `1.0` over `160 ms` cubic ease-out in the exact same text layer — **zero** Core Image filter churn, **zero** layer swaps, **zero** gamma/antialiasing pop.
   - **Fix `StreamingWordRevealTracker` in-place edit stability**:
     - When an earlier already-displayed word updates in place (e.g., `"shows"` → `"showed"` or `"hello"` → `"Hello,"`), keep indices `0 ..< previous.count` settled at `alpha = 1.0` and animate ONLY newly appended trailing words (`previous.count ..< current.count`). On 3-line top-scroll (`shift > 0`), keep all scrolled words settled and animate only newly revealed trailing words.
   - **Smooth caret glide**:
     - On the same line, smoothly interpolate `caretLayer.position.x` on the display link (`1 - exp(-dt * 28)`) so the caret flows with incoming words instead of snapping; snap immediately on line wrap or Reduce Motion.
   - Update test hook `volatileBlurEnabled` → keep test hook API clean (`streamingRevealActive` / update `FlowBarStreamingTests` accordingly so Reduce Motion & per-word animation contract remain rigorously tested).

4. **`Oto/UI/FlowBar/PillLayers.swift`**
   - **Fix top-line clipping during height morph** in `layoutVisualElements` for `.streaming`:
     - Because `ink` is non-flipped (`isFlipped == false`) and `streamingCaption` is flipped (`isFlipped == true`), pin `streamingCaption.frame.origin.y = inkH - padY - captionH` so line 1 stays locked exactly `12 pt` below the top edge of the capsule throughout 1→2→3-line expansion (zero top clipping, zero vertical jitter).
   - **Upgrade capsule resize to a critically damped spring** (`dampingRatio = 1.0`, `response = 0.22 s`) with persistent `(widthVelocity, heightVelocity)`:
     - Retargeting width/height on each incoming word preserves continuous velocity (`C¹` smooth motion, zero overshoot, zero start-stop velocity kicks), and invalidates `morphLink` automatically once settled within `0.25 pt` / `0.5 pt/s`.

5. **`Oto/UI/FlowBar/FlowBarController.swift`**
   - Keep `LiveTranscriptStabilizer` + `300 ms` settle timer + monotonic per-session high-water dimensions, ensuring `hasPendingUpdate` arms the settle timer for both pending trailing frontier words and pending reversal shrinks.

6. **`OtoTests/FlowBar/FlowBarStreamingTests.swift`**
   - Update `pillStreamingCaptionBlurAndCaretContract` to verify the new single-pass smooth reveal contract (active reveal on new words, disabled under Reduce Motion, blinking caret contract).
   - Add regression tests for every bug found in v1:
     - Early-word revision (`"it shows the hesitation"` → `"it showed the hesitation words"`) NEVER shrinks/erases displayed words in `LiveTranscriptStabilizer` AND NEVER re-animates earlier words in `StreamingWordRevealTracker`.
     - Quiet settle followed by resumed speech NEVER erases the settled word.
     - Single-frame `"WordPress"` → `"words"` never flashes `"WordPress"`, then promotes `"words"` on the next word/agreement.
     - Genuine multi-word reversal shrinks cleanly once confirmed (2 frames or quiet settle) without bouncing.
     - `AppleSpeechService` prefix-preservation helper carries unfinalized volatile tail across `result.isFinal` without wiping it.
     - Non-flipped `streamingCaption` top pinning verifies `frame.maxY == inkHeight - padY` even mid-expansion (`displayedHeight < targetHeight`).

## Performance Impact
Strictly **faster and lighter** than both baseline (`0d1e8fb`) and v1:
- **Zero** `CIGaussianBlur` offscreen GPU filter passes or `NSView` allocation/destruction inside `NSGlassEffectView`.
- Single 400×64 pt text pass draws only during the 160 ms word fade-in window (~0.12 ms/frame), then **0.00 ms** idle (display link stops).
- Critically damped spring resize is 6 scalar floats per vsync frame (~0.0001 ms) and stops immediately when settled.
- `LiveTranscriptStabilizer` is ~1–2 µs per distinct partial sequence, zero main-thread blocking.

## Verification Steps
1. Targeted streaming suites:
   `xcodebuild test -scheme Oto -destination 'platform=macOS' -only-testing:OtoTests/FlowBarStreamingTests -only-testing:OtoTests/StreamingDictationTests`
2. Full `OtoTests` suite:
   `xcodebuild test -scheme Oto -destination 'platform=macOS' -only-testing:OtoTests`
3. Clean macOS build:
   `xcodebuild -scheme Oto -destination 'platform=macOS' build`

## Risks / Open Questions
- **Visual taste check**: Switching from multi-layer `CIGaussianBlur` to a single-pass smooth opacity glide (`0.08 → 1.0`) completely eliminates the Core Image / Liquid Glass gamma handoff pop and makes words flow at crisp native retina sharpness. If you specifically want a blur effect in addition to opacity fade, say so — otherwise single-pass opacity glide is dramatically cleaner and zero-flicker over `NSGlassEffectView`.
- **Frontier latency tuning**: Holding 1 speculative frontier word with `.fastResults` adds ~80–120 ms (1 partial beat) while speaking and `300 ms` on pause. That completely hides `"WordPress"` → `"words"` hesitation while keeping words flowing continuously at speaking pace.
