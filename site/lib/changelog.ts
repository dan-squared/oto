export interface ChangelogRelease {
  version: string;
  tag: string;
  url: string;
  changes: string[];
}

export const CHANGELOG: ChangelogRelease[] = [
  {
    version: "1.2.1",
    tag: "v1.2.1",
    url: "https://github.com/dan-squared/oto/releases/tag/v1.2.1",
    changes: [
      "Eliminated the macOS Input Monitoring permission prompt by keeping Oto's background HID event tap on Accessibility only (Microphone + Accessibility, never Input Monitoring).",
      "Accelerated hot paths without touching model weights or accuracy: 25.7x faster sound-alike vocabulary matching (56.4x at p95), 12.5x faster incremental Cohere mel spectrogram with zero per-poll buffer churn, 3.3x faster rule-based Speech Cleanup, 4.1x faster CleanupV3 BPE encoding, and parallel CleanupV3 tokenizer + CoreML cold loading.",
      "Reduced Cohere live streaming lag by removing blind post-decode sleeps, eliminating redundant full-window copies, and reusing silence-verified streaming decodes on key-up.",
      "Improved release-to-paste responsiveness in heavy apps (Chrome, Slack, VS Code, Electron) by unifying Accessibility focus and smart-spacing reads, bounding caret context reads to 200 ms, and raising MediaDuck restore priority.",
      "Made Escape cancellation strictly win during cleaning and insertion so cancelled dictations never paste into the target app.",
      "Fixed hands-free session desync swallowing subsequent Right Option holds, external-keyboard fn/Globe 150 ms cutoff, transform tap teardown, and Settings shortcut-recorder retain cycles.",
      "Fixed oversized (>20 MB) and promised-file clipboard protection across replace, transform, and selection grab flows, plus MediaDuck rapid cancel/restart race conditions and AudioFeedBox/BufferConverter tail races.",
      "Fixed text-quality edge cases: URL and path double periods, false-positive reversal/filler/question rewrites ('make that', 'no wait', 'err', '-5', 'turn right'), TechTerms ordinary-word overrides, compound punctuation/domain handling, CJK live preview & zh-Hant locale matching, and calendar/unit exclusions in Learn from corrections.",
      "Polished Live Preview and UI: switched reveal coloring to TextKit temporary attributes, fixed chase-wave opacity wrap and Liquid Glass permission card contrast, fixed Light Mode muted contrast, RTL segmented controls, mixed BiDi carets, and non-blocking Settings/Onboarding startup.",
    ],
  },
  {
    version: "1.2",
    tag: "v1.2",
    url: "https://github.com/dan-squared/oto/releases/tag/v1.2",
    changes: [
      "Added Live Preview inside the expanded Liquid Glass Flow Bar (up to 3 lines, monotonic per-word reveal, blinking caret, zero flicker) for both Apple Speech and Cohere Transcribe 2 Nano.",
      "Integrated CleanupTaggerV3.1 (~30 MB on-device INT8 ModernBERT Span-CRF with punctuation and number formatting) with instant rule-based fallback and app-aware casual or prose styling.",
      "Added the accuracy pack: speech-aware release tail, ephemeral active-window screen vocabulary, phonetic sound-alike dictionary matching, built-in tech terms and acronyms, cursor-aware mid-sentence insertion, and post-paste Learn from corrections.",
      "Added opt-in AirPods Stereo HFP support under Dictation → Microphone.",
      "Delivered major runtime speed improvements across speech, cleanup, insertion, storage, and UI: parallelized Apple Speech setup, chunked Accelerate/vDSP audio capture, Cohere model cold-start caching and async decoder prediction, batched Accessibility reads with caching, event-driven Flow Bar with zero idle polling, concurrent startup loading, and Release -O optimization.",
      "Fixed Apple Speech buffer aliasing, CleanupV3 double-resume crashes, function-key and Globe key hotkey bugs, hands-free Right Option click-stop, and Escape reset deadlocks.",
      "Fixed filler deletion regressions, CJK/RTL/abbreviation Live Preview edge cases, async clipboard clobbering during selection grab, Chromium Shift+Return and large-clipboard direct typing fallback, MediaDuck double-tap false ducking, and Settings shortcut-recorder retain cycles.",
      "Polished Flow Bar Light/Dark glass contrast and morphing, simplified Speech Cleanup to a single On/Off toggle, moved Live Preview to Flow Bar settings, fixed the History search bar, and refined microphone permission styling.",
    ],
  },
  {
    version: "1.1.5",
    tag: "v1.1.5",
    url: "https://github.com/dan-squared/oto/releases/tag/v1.1.5",
    changes: [
      "Upgraded the Flow Bar pill to native Apple Liquid Glass with optical refraction, interactive specular response, and stained-glass color tinting across all palette choices.",
      "Eliminated pill morphing stutter and flicker by animating width transitions smoothly inside a fixed-width transparent panel.",
      "Fixed empty and silent dictations spinning the loader and made Apple Intelligence Auto Cleanup timeouts non-blocking so the Cleaning pill never hangs.",
      "Improved no-textbox Catcher detection on empty webpages, Electron backgrounds, and non-text web controls without triggering false Catchers in active text fields.",
      "Polished Settings with translucent pills, empty states, and text fields, fixed Auto Cleanup segmented button hover flicker, synced Accessibility permission status live, and removed the redundant Flow Bar caption.",
    ],
  },
  {
    version: "1.1.4",
    tag: "v1.1.4",
    url: "https://github.com/dan-squared/oto/releases/tag/v1.1.4",
    changes: [
      "Eliminated lag and element pop-in when switching Settings panes, returning from other apps, or reopening Settings.",
      "Removed the border stroke on the active sidebar selection pill.",
      "Upgraded the Settings window to a richer frosted glass material.",
    ],
  },
  {
    version: "1.1.3",
    tag: "v1.1.3",
    url: "https://github.com/dan-squared/oto/releases/tag/v1.1.3",
    changes: [
      "Fixed a crash when pressing the dictation shortcut while Oto's Settings window is frontmost.",
      "Eliminated HID event-tap teardown races, improved dead-microphone detection, and hardened speech and Cohere cancellation.",
      "Added Model not downloaded and Downloading model states in the Flow Bar and Menu Bar when Cohere is not ready.",
      "Fixed Catcher and Flow Bar overlap on new dictations, stopped overlapping sounds, and limited media ducking to active playback.",
      "Refreshed Settings with translucent frosting, updated Dictation and Dictionary icons, deep-linked Accessibility controls, and automatic shortcut recovery.",
    ],
  },
  {
    version: "1.1.2",
    tag: "v1.1.2",
    url: "https://github.com/dan-squared/oto/releases/tag/v1.1.2",
    changes: [
      "Made onboarding one-time only so it never reappears on launch or after updates.",
      "Persisted onboarding completion immediately and skipped re-prompting returning users with existing Oto data.",
    ],
  },
  {
    version: "1.1.1",
    tag: "v1.1.1",
    url: "https://github.com/dan-squared/oto/releases/tag/v1.1.1",
    changes: [
      "Added one-time post-download Neural Engine optimization and silent pre-warming so the first Cohere dictation is instant.",
      "Added resumable model downloads with live progress, clean cancellation, and a confirmation alert before deleting weights.",
      "Synced the Menu Bar Language menu with Cohere Nano's 14 languages and fixed Apple Speech readiness flicker.",
      "Added a one-click Re-enable Accessibility button in the recovery catcher when macOS resets trust after an update.",
    ],
  },
  {
    version: "1.1",
    tag: "v1.1",
    url: "https://github.com/dan-squared/oto/releases/tag/v1.1",
    changes: [
      "Added Cohere Transcribe 2 Nano as an optional 14-language on-device speech engine running on the Apple Neural Engine.",
      "Added automatic 15-minute idle weight unloading with zero GPU usage and full Dictionary, Snippets, and Auto Cleanup support.",
      "Hosted signed Sparkle in-app update archives directly on oto.dani.et.",
    ],
  },
  {
    version: "1.0",
    tag: "v1.0",
    url: "https://github.com/dan-squared/oto/releases/tag/v1.0",
    changes: [
      "Initial release of Oto for Mac: hold-to-talk and hands-free dictation powered by native Apple Speech.",
      "Added on-device Apple Intelligence cleanup, custom dictionary rules, saved snippets, and opt-in local history.",
      "Added the floating Flow Bar pill, no-textbox recovery Catcher, media ducking, and direct DMG downloads.",
    ],
  },
];
