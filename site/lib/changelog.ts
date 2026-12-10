export interface ChangelogRelease {
  version: string;
  tag: string;
  url: string;
  changes: string[];
}

export const CHANGELOG: ChangelogRelease[] = [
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
