export interface ChangelogRelease {
  version: string;
  tag: string;
  url: string;
  changes: string[];
}

export const CHANGELOG: ChangelogRelease[] = [
  {
    version: "1.1.4",
    tag: "v1.1.4",
    url: "https://github.com/dan-squared/oto/releases/tag/v1.1.4",
    changes: [
      "eliminate lag and element pop-in when switching Settings panes, returning from other apps, or reopening Settings",
      "remove the border stroke on the active sidebar selection pill",
      "upgrade the Settings window to a richer frosted glass material",
    ],
  },
  {
    version: "1.1.3",
    tag: "v1.1.3",
    url: "https://github.com/dan-squared/oto/releases/tag/v1.1.3",
    changes: [
      "fix a crash when pressing the dictation shortcut while Oto's Settings window is frontmost",
      "eliminate HID event-tap teardown races, improve dead-microphone detection, and harden speech and Cohere cancellation",
      "show Model not downloaded and Downloading model states in the Flow Bar and Menu Bar when Cohere is not ready",
      "fix Catcher and Flow Bar overlap on new dictations, stop overlapping sounds, and only duck media when audio is playing",
      "refresh Settings with translucent frosting, updated Dictation and Dictionary icons, deep-linked Accessibility controls, and automatic shortcut recovery",
    ],
  },
  {
    version: "1.1.2",
    tag: "v1.1.2",
    url: "https://github.com/dan-squared/oto/releases/tag/v1.1.2",
    changes: [
      "make onboarding one-time only so it never reappears on launch or after updates",
      "persist onboarding completion immediately and skip re-prompting returning users with existing Oto data",
    ],
  },
  {
    version: "1.1.1",
    tag: "v1.1.1",
    url: "https://github.com/dan-squared/oto/releases/tag/v1.1.1",
    changes: [
      "add one-time post-download Neural Engine optimization and silent pre-warming so the first Cohere dictation is instant",
      "add resumable model downloads with live progress, clean cancellation, and a confirmation alert before deleting weights",
      "sync the Menu Bar Language menu with Cohere Nano's 14 languages and fix Apple Speech readiness flicker",
      "add a one-click Re-enable Accessibility button in the recovery catcher when macOS resets trust after an update",
    ],
  },
  {
    version: "1.1",
    tag: "v1.1",
    url: "https://github.com/dan-squared/oto/releases/tag/v1.1",
    changes: [
      "add Cohere Transcribe 2 Nano as an optional 14-language on-device speech engine running on the Apple Neural Engine",
      "automatically unload idle weights after 15 minutes with zero GPU usage and full Dictionary, Snippets, and Auto Cleanup support",
      "host signed Sparkle in-app update archives directly on oto.dani.et",
    ],
  },
  {
    version: "1.0",
    tag: "v1.0",
    url: "https://github.com/dan-squared/oto/releases/tag/v1.0",
    changes: [
      "initial release of Oto for Mac: hold-to-talk and hands-free dictation powered by native Apple Speech",
      "add on-device Apple Intelligence cleanup, custom dictionary rules, saved snippets, and opt-in local history",
      "add the floating Flow Bar pill, no-textbox recovery Catcher, media ducking, and direct DMG downloads",
    ],
  },
];
