//
//  ReleaseTailPolicy.swift
//  Oto
//
//  Speech-aware post-release audio tail policy adapted from anomalyco/hex
//  `src/dictation/release_tail.rs` (MIT License).
//
//  Users instinctively release push-to-talk 80–200 ms before their final
//  syllable clears the microphone buffer. Cutting audio immediately on key-up
//  clips the final consonant or word.
//
//  Rules:
//  - Already ≥60 ms quiet before release (on recordings ≥250 ms): drain only
//    `minTail` (40 ms) so already-finished phrases feel instantaneous.
//  - Normal release: capture `baseTail` (140 ms).
//  - Active speech still crossing the release boundary: grow up to `maxTail`
//    (360 ms), stopping early as soon as 60 ms of consecutive quiet lands.
//

import Foundation

nonisolated struct ReleaseTailPolicy: Sendable, Equatable {
    /// Minimum fresh audio tail kept when the user was already quiet before release.
    var minTailMs: Int = 40
    /// Base tail kept on a normal push-to-talk release so trailing syllables land.
    var baseTailMs: Int = 140
    /// Hard ceiling when speech continues past key release.
    var maxTailMs: Int = 360
    /// Consecutive quiet duration required to conclude speech has ended.
    var quietWindowMs: Int = 60
    /// Minimum recording length before pre-release silence can earn the short tail.
    var minQuietCreditMs: Int = 250
    /// Absolute peak threshold (above idle mic floor) treated as active speech.
    var speechPeakThreshold: Float = 0.025

    enum Decision: Equatable, Sendable {
        /// Keep waiting for more audio (with `growing == true` once speech has
        /// carried across the release point).
        case wait(growing: Bool)
        /// Ready to stop capturing now.
        case stopNow
    }

    /// Pure decision given tracked audio timeline metrics:
    /// - `elapsedSinceReleaseMs`: milliseconds elapsed since user released the key.
    /// - `totalRecordedMs`: total audio captured before + after release.
    /// - `trailingQuietMs`: consecutive quiet duration at the tail of captured audio.
    /// - `hadSpeechBeforeRelease`: whether any speech crossed threshold before release.
    /// - `speechAfterRelease`: whether active speech was detected after release.
    func decide(
        elapsedSinceReleaseMs: Int,
        totalRecordedMs: Int,
        trailingQuietMs: Int,
        hadSpeechBeforeRelease: Bool,
        speechAfterRelease: Bool,
        preReleaseQuietMs: Int? = nil,
        preReleaseTotalMs: Int? = nil
    ) -> Decision {
        // Hard upper ceiling always terminates.
        if elapsedSinceReleaseMs >= maxTailMs {
            return .stopNow
        }

        // Fast path: the user finished speaking and paused ≥60 ms BEFORE releasing
        // on a clip long enough to trust (≥250 ms). Still keep `minTailMs` (40 ms).
        // The quiet credit is measured at RELEASE time (tracker snapshot):
        // live trailingQuietMs keeps growing with post-release quiet, and
        // buffer-duration sums can outrun wall-clock elapsed, either of
        // which would manufacture credit the pre-release audio never had.
        // Callers without a snapshot fall back to trailing − elapsed.
        let quietAtRelease = preReleaseQuietMs ?? max(0, trailingQuietMs - elapsedSinceReleaseMs)
        if hadSpeechBeforeRelease,
           !speechAfterRelease,
           (preReleaseTotalMs ?? totalRecordedMs) >= minQuietCreditMs,
           quietAtRelease >= quietWindowMs,
           elapsedSinceReleaseMs >= minTailMs
        {
            return .stopNow
        }

        // Speech carried across the key release: wait for 60 ms of quiet (up to maxTailMs).
        if speechAfterRelease {
            if elapsedSinceReleaseMs >= baseTailMs, trailingQuietMs >= quietWindowMs {
                return .stopNow
            }
            return .wait(growing: true)
        }

        // Standard release: keep `baseTailMs`, then stop.
        if elapsedSinceReleaseMs >= baseTailMs {
            return .stopNow
        }
        return .wait(growing: false)
    }
}

/// Realtime-safe tracker updated from the audio tap's lock (zero allocations).
nonisolated struct ReleaseTailTracker: Sendable {
    var policy = ReleaseTailPolicy()
    private(set) var totalRecordedMs: Int = 0
    private(set) var trailingQuietMs: Int = 0
    private(set) var hadSpeechBeforeRelease: Bool = false
    private(set) var speechAfterRelease: Bool = false
    /// Quiet/total frozen at `markReleased()` (mirrors the live values
    /// until then). The fast-path credit reads these, never live values.
    private(set) var preReleaseQuietMs: Int = 0
    private(set) var preReleaseTotalMs: Int = 0
    private var released = false

    mutating func reset() {
        totalRecordedMs = 0
        trailingQuietMs = 0
        hadSpeechBeforeRelease = false
        speechAfterRelease = false
        preReleaseQuietMs = 0
        preReleaseTotalMs = 0
        released = false
    }

    mutating func markReleased() {
        preReleaseQuietMs = trailingQuietMs
        preReleaseTotalMs = totalRecordedMs
        released = true
    }

    mutating func observeBuffer(peak: Float, durationMs: Int) {
        let clampedMs = max(1, durationMs)
        totalRecordedMs += clampedMs
        let isSpeech = peak >= policy.speechPeakThreshold
        if isSpeech {
            trailingQuietMs = 0
            if released {
                speechAfterRelease = true
            } else {
                hadSpeechBeforeRelease = true
            }
        } else {
            trailingQuietMs += clampedMs
        }
    }

    func decision(elapsedSinceReleaseMs: Int) -> ReleaseTailPolicy.Decision {
        policy.decide(
            elapsedSinceReleaseMs: elapsedSinceReleaseMs,
            totalRecordedMs: totalRecordedMs,
            trailingQuietMs: trailingQuietMs,
            hadSpeechBeforeRelease: hadSpeechBeforeRelease,
            speechAfterRelease: speechAfterRelease,
            preReleaseQuietMs: released ? preReleaseQuietMs : nil,
            preReleaseTotalMs: released ? preReleaseTotalMs : nil
        )
    }
}
