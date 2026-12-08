# Cohere Transcribe 2.0 Nano Integration Plan

## Goal
Add `CohereLabs/cohere-transcribe-2.0-nano` (450M params, Apache 2.0, 14 languages) as an on-device speech recognition engine in Oto alongside Apple Speech, achieving ~90–150 ms dictation latency on Apple Silicon without hurting app responsiveness, GPU frame rates, idle memory footprint, or existing AI post-processing (`TranscriptPipeline` + `WritingPolishService`).

## Verified Facts & Architectural Decisions (2026-12-08, macOS 27.2.1 / `MacOSX27.2.sdk` / Apple M4 16 GB)

### Runtime Choice: CoreML + Apple Neural Engine (ANE)
- **Picked:** Vendored Apache-2.0 `FluidInference/FluidAudio` Cohere CoreML runtime (`CohereAsrConfig.swift` + `CoherePipeline.swift` pinned at `c95fd7a2b744a70d6c58631093d5b6f8eabc81cd`, which includes per-step IOSurface draining and cancellation handling) running upstream `FluidInference/cohere-transcribe-2.0-nano-coreml` (`q8` encoder 345 MB + `fp16` 4-layer GQA decoder 160 MB + `vocab.json`, 11 files, ~530 MB total).
- **Why vendored over Xcode SPM:** `Oto.xcodeproj` does not expose SwiftPM 6.2 `traits: []` opt-outs, so linking `FluidAudio` as an Xcode package would pull an 8 MB Rust `NemoTextProcessing.xcframework`, TTS resources, and Diarizer. Vendoring the two pure-Swift `CoreML` + `Accelerate` files keeps zero extra dependencies and zero binary bloat (same pattern as Oto's Yap-derived `BufferConverter.swift`).
- **Compute units:** Pinned to `.cpuAndNeuralEngine` for both encoder and decoder → 0% Metal GPU usage, ~40–50 MB active RSS.
- **Alternatives rejected:**
  - *MLX Swift (`mlx-audio-swift`)*: No `cohere_asr_v2` support as of 2026-12-08; ~700 MB peak Metal GPU RAM on 16 GB Macs.
  - *`transcribe.cpp` (GGML Metal)*: Requires C++/CMake XCFramework and ~350–550 MB Metal GPU memory.
  - *Custom multi-bucket CoreML export (`5s/15s/35s`)*: Rejected due to Cohere's massive residual activations (`|x| ≈ 850–920` past FP16 square range), tripled ANE compilation overhead, and marginal real-world latency gain over the 41–65 ms ANE 35 s encoder.
  - *Alignment head (`cohere_alignment_head.mlmodelc`, 51 MB FP32)*: Skipped — Oto only needs final transcript text, not 10 ms word timestamps.

### Compatibility with Oto's Pipeline
- `CohereSpeechService` transcribes in `.verbatim` mode by default so `SpeechServing → TranscriptPipeline (dictionary rules) → WritingPolishService (FoundationModels Auto Cleanup & Transforms)` behaves identically across Apple Speech and Cohere.
- `RoutingSpeechService` latches the active engine at `prepare()` so Settings changes mid-dictation never split a session.

### Memory & Download Hygiene
- **Zero download on shortcut press:** `CohereSpeechService.prepare()` checks disk readiness synchronously and throws `SpeechReadiness.assetsNotPrepared` if not installed.
- **Instant press→ready:** `prepare()` attaches a lock-free 16 kHz `CohereAudioCollector` to `AudioBufferRelay` in <1 ms and pre-warms CoreML models on ANE asynchronously while the user speaks.
- **Zero idle leak:** `CoherePipeline` is unloaded automatically after 5 minutes of inactivity and on macOS memory pressure (`DispatchSourceMemoryPressure`), and before model deletion.
- **Resumable, artifact-clean downloader (`CohereModelManager`):**
  - Streams to hidden `.staging-cohere-transcribe-2.0-nano/*.part` using HTTP `Range` resumption (`URLSessionDataDelegate`).
  - Auto-retries transient drops before surfacing `.interrupted` with Resume + Cancel controls.
  - Cancel immediately stops the transfer and deletes the entire staging directory (zero unfinished artifacts).
  - Atomic APFS rename to `cohere-transcribe-2.0-nano/` only after all 11 files pass exact byte-size verification and `vocab.json` parses cleanly.

## Files Added / Changed
- `Oto/Services/Cohere/CohereAsrConfig.swift` (vendored Apache 2.0)
- `Oto/Services/Cohere/CoherePipeline.swift` (vendored Apache 2.0)
- `Oto/Services/Cohere/CohereRuntimeShims.swift`
- `Oto/Models/SpeechEngine.swift`
- `Oto/Services/CohereModelManager.swift`
- `Oto/Services/CohereSpeechService.swift`
- `Oto/Services/RoutingSpeechService.swift`
- `Oto/App/OtoApp.swift`
- `Oto/Settings/SettingsUIState.swift`
- `Oto/Settings/DictationPane.swift`
- `Oto/Settings/SettingsRoot.swift`
- `OtoTests/CohereIntegrationTests.swift`

## Verification
- `xcodebuild -scheme Oto -destination 'platform=macOS' build`
- `xcodebuild test -scheme Oto -destination 'platform=macOS'`
- Manual UI check in Settings → Dictation: Engine switch, download progress, network interruption Resume, Cancel cleanup, and Remove.
