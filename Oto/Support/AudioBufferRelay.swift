//
//  AudioBufferRelay.swift
//  Oto
//
//  Created by Daniel Girma on 19/09/2026.
//

import AVFoundation
import Foundation
import Synchronization

/// Capture starts instantly but analyzer preparation takes a moment, so
/// buffers captured before a sink attaches are held and flushed on attach —
/// otherwise the first words are lost (capture-first ordering, 02).
///
/// Receives on the realtime audio thread: `Synchronization.Mutex`-protected,
/// no await, no UI, bounded queue. During `attach(_:)`, `isFlushing` keeps any
/// concurrently arriving live buffers queued in `pending` until the drain loop
/// empties them in strict FIFO order — live buffers can never overtake
/// pre-attach audio, and the realtime thread never blocks on flush.
nonisolated final class AudioBufferRelay: Sendable {
    /// ~4096 frames each; 125 is roughly 10 seconds at the tuned 48 kHz.
    /// A ceiling in case the transcriber never becomes ready, so we never
    /// grow without bound. Halved with bufferSize 2048→4096 to preserve
    /// exact time-equivalence.
    static let maximumPending = 125
    /// Duration-equivalent cap (~10.67 s) corresponding to `maximumPending`
    /// 4096-frame buffers at 48 kHz.
    static let maximumPendingDuration: Double = Double(maximumPending) * (4096.0 / 48_000.0)

    /// Past this many dropped buffers the transcript is untrustworthy;
    /// `AppleSpeechService.finish()` throws instead of returning it.
    /// 25 ≈ 2.1 s of lost audio at 48 kHz (halved with bufferSize;
    /// exact value provisional pending device measurement).
    static let maximumDroppedBeforeFailure = 25
    /// Duration-equivalent loss threshold (~2.13 s) corresponding to
    /// `maximumDroppedBeforeFailure` 4096-frame buffers at 48 kHz.
    static let maximumDroppedDurationBeforeFailure: Double = Double(maximumDroppedBeforeFailure) * (4096.0 / 48_000.0)

    private struct SinkBox: @unchecked Sendable {
        let call: (AVAudioPCMBuffer) -> Void
    }

    private struct BufferBox: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
    }

    private struct State {
        var pending: [BufferBox?] = []
        var pendingHead = 0
        var pendingDuration: Double = 0
        var sink: SinkBox?
        var isFlushing = false
        var generation: UInt64 = 0
        var droppedCount = 0
        var droppedDuration: Double = 0
        /// Buffers handed to the sink since `attach` (one session's proof of
        /// mic life; reset on `attach` and `reset`, read at finish).
        var deliveredCount = 0

        var pendingCount: Int { pending.count - pendingHead }
    }

    private static func bufferDuration(_ buffer: AVAudioPCMBuffer) -> Double {
        let rate = buffer.format.sampleRate
        if rate > 0 {
            return Double(buffer.frameLength) / rate
        }
        return 4096.0 / 48_000.0
    }

    private let state = Mutex(State())

    init() {}

    func receive(_ buffer: AVAudioPCMBuffer) {
        let boxed = BufferBox(buffer: buffer)
        let incomingDuration = Self.bufferDuration(buffer)
        let directSink: SinkBox? = state.withLock { s in
            if let sink = s.sink, !s.isFlushing {
                s.deliveredCount += 1
                return sink
            }
            // Drop oldest (stale audio) when either the count or duration cap
            // is exceeded. Never grow, never block.
            while s.pendingCount > 0 && (
                s.pendingCount >= Self.maximumPending
                    || s.pendingDuration + incomingDuration > Self.maximumPendingDuration
            ) {
                if let dropped = s.pending[s.pendingHead] {
                    let dur = Self.bufferDuration(dropped.buffer)
                    s.pendingDuration = max(0, s.pendingDuration - dur)
                    s.droppedDuration += dur
                }
                s.pending[s.pendingHead] = nil
                s.pendingHead += 1
                s.droppedCount += 1
            }
            if s.pendingHead == s.pending.count {
                s.pending.removeAll(keepingCapacity: true)
                s.pendingHead = 0
                s.pendingDuration = 0
            } else if s.pendingHead >= Self.maximumPending || (s.pendingHead > 32 && s.pendingHead * 2 >= s.pending.count) {
                s.pending.removeFirst(s.pendingHead)
                s.pendingHead = 0
            }
            s.pending.append(boxed)
            s.pendingDuration += incomingDuration
            return nil
        }
        directSink?.call(boxed.buffer)
    }

    func attach(_ sink: @escaping (AVAudioPCMBuffer) -> Void) {
        let sinkBox = SinkBox(call: sink)
        let myGeneration: UInt64 = state.withLock { s in
            s.generation &+= 1
            s.deliveredCount = 0
            s.sink = sinkBox
            s.isFlushing = true
            return s.generation
        }

        // Drain pending buffers in strict FIFO order while `isFlushing` keeps
        // any concurrent realtime `receive(_:)` calls queued behind them.
        // Generation is rechecked PER ITEM: a reset/new attach landing
        // mid-batch must stop delivery immediately, or stale-session audio
        // feeds the old sink after the new session configured its own.
        while true {
            let batch: [BufferBox] = state.withLock { s in
                guard s.generation == myGeneration, s.sink != nil else {
                    return []
                }
                if s.pendingCount == 0 {
                    s.isFlushing = false
                    s.pending.removeAll(keepingCapacity: true)
                    s.pendingHead = 0
                    s.pendingDuration = 0
                    return []
                }
                var next: [BufferBox] = []
                next.reserveCapacity(s.pendingCount)
                for idx in s.pendingHead..<s.pending.count {
                    if let item = s.pending[idx] {
                        next.append(item)
                    }
                }
                s.pending.removeAll(keepingCapacity: true)
                s.pendingHead = 0
                s.pendingDuration = 0
                return next
            }
            if batch.isEmpty { break }
            for item in batch {
                let alive = state.withLock { s -> Bool in
                    guard s.generation == myGeneration, s.sink != nil else { return false }
                    s.deliveredCount += 1
                    return true
                }
                guard alive else { break }
                sinkBox.call(item.buffer)
            }
        }
    }

    func reset() {
        state.withLock { s in
            s.generation &+= 1
            s.sink = nil
            s.isFlushing = false
            s.pending.removeAll(keepingCapacity: true)
            s.pendingHead = 0
            s.pendingDuration = 0
            s.droppedCount = 0
            s.droppedDuration = 0
            s.deliveredCount = 0
        }
    }

    func deliveredBufferCount() -> Int {
        state.withLock { $0.deliveredCount }
    }

    func droppedBufferCount() -> Int {
        state.withLock { $0.droppedCount }
    }

    func droppedDurationSeconds() -> Double {
        state.withLock { $0.droppedDuration }
    }
}
