//
//  BufferConverter.swift
//  Oto
//
//  Created by Daniel Girma on 19/09/2026.
//

import AVFoundation
import Foundation

/// Converts mic tap buffers to the analyzer's required format. The tap
/// delivers the input's hardware format (which varies: 48 kHz device vs
/// 44.1 kHz client on some Macs); the analyzer needs its own.
/// Port of the Yap reference technique (`BufferConverter.swift`, MIT) as
/// Oto-owned code: cached converter, `primeMethod = .none`, per-buffer
/// capacity from the sample-rate ratio. Only ever touched under
/// `AudioFeedBox`'s lock (realtime thread), so no internal locking here.
nonisolated final class BufferConverter {
    enum ConversionError: Error, Sendable {
        case failedToCreateConverter
        case failedToCreateBuffer
        case conversionFailed
    }

    // Owned solely under `AudioFeedBox`'s `Mutex` (or single-threaded test
    // instances): AVAudioConverter caches are not thread-safe on their own.
    private var converter: AVAudioConverter?

    /// Reusable output buffer strictly for callers that copy samples
    /// synchronously before the next conversion (`convertIntoScratch`).
    /// Never returned from `convertBuffer(_:to:)`, because async consumers
    /// like `AppleSpeechService` retain `AVAudioPCMBuffer` inside
    /// `AnalyzerInput` across multiple tap callbacks.
    private var scratchBuffer: AVAudioPCMBuffer?

    init() {}

    /// Converts `buffer` to `format`, returning an owned `AVAudioPCMBuffer`
    /// safe to retain asynchronously (e.g. `SpeechAnalyzer`'s `AnalyzerInput`).
    func convertBuffer(_ buffer: AVAudioPCMBuffer, to format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        try performConversion(buffer, to: format, reuseScratch: false)
    }

    /// Converts `buffer` to `format` into a reusable scratch buffer.
    /// Callers MUST copy all samples synchronously under the same lock before
    /// the next conversion (e.g. `CohereAudioCollector.feed`).
    func convertIntoScratch(_ buffer: AVAudioPCMBuffer, to format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        try performConversion(buffer, to: format, reuseScratch: true)
    }

    private func performConversion(
        _ buffer: AVAudioPCMBuffer,
        to format: AVAudioFormat,
        reuseScratch: Bool
    ) throws -> AVAudioPCMBuffer {
        let inputFormat = buffer.format
        guard inputFormat != format else {
            if converter != nil {
                converter?.reset()
                converter = nil
            }
            return buffer
        }
        guard buffer.frameLength > 0 else { throw ConversionError.failedToCreateBuffer }

        // The converter's input format is fixed at creation (readonly per
        // AVAudioConverter.h) — a device switch mid-session changes the
        // tap's format, so the input side must join the cache key or every
        // buffer after the switch throws and is silently dropped (audit F1).
        if converter == nil || converter?.outputFormat != format || converter?.inputFormat != inputFormat {
            converter = AVAudioConverter(from: inputFormat, to: format)
            converter?.primeMethod = .none
        }
        guard let converter else { throw ConversionError.failedToCreateConverter }

        // A 0 Hz BT device (or a NaN rate) would make the ratio inf/NaN and
        // trap inside AVAudioFrameCount — fail the buffer instead.
        guard converter.inputFormat.sampleRate > 0, converter.outputFormat.sampleRate > 0 else {
            throw ConversionError.failedToCreateBuffer
        }
        let ratio = converter.outputFormat.sampleRate / converter.inputFormat.sampleRate
        let rawEstimate = (Double(buffer.frameLength) * ratio).rounded(.up)
        guard rawEstimate.isFinite, rawEstimate > 0, rawEstimate <= Double(UInt32.max - 16) else {
            throw ConversionError.failedToCreateBuffer
        }
        let estimated = AVAudioFrameCount(rawEstimate)
        guard estimated > 0 else { throw ConversionError.failedToCreateBuffer }
        // +16 frames of slack prevents clipping when the resampler filter
        // outputs slightly more frames than the exact sample-rate ratio.
        let capacity = estimated + 16
        let output: AVAudioPCMBuffer
        if reuseScratch,
           let scratchBuffer, scratchBuffer.format == converter.outputFormat,
           scratchBuffer.frameCapacity >= capacity
        {
            output = scratchBuffer
            output.frameLength = 0
        } else if let fresh = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity) {
            if reuseScratch {
                scratchBuffer = fresh
            }
            output = fresh
        } else {
            throw ConversionError.failedToCreateBuffer
        }

        var conversionError: NSError?
        var consumed = false
        let status = converter.convert(to: output, error: &conversionError) { _, statusPtr in
            if consumed {
                statusPtr.pointee = .noDataNow
                return nil
            }
            consumed = true
            statusPtr.pointee = .haveData
            return buffer
        }

        guard status != .error else { throw ConversionError.conversionFailed }
        return output
    }

    /// Drains any trailing frames buffered inside the resampler filter at
    /// end-of-input, then resets the converter state. Returns `nil` when no
    /// converter was active or no trailing frames were produced.
    func flush(to format: AVAudioFormat) throws -> AVAudioPCMBuffer? {
        guard let converter, converter.outputFormat == format else { return nil }
        defer { converter.reset() }

        let capacity: AVAudioFrameCount = 2048
        guard let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity) else {
            throw ConversionError.failedToCreateBuffer
        }

        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, statusPtr in
            statusPtr.pointee = .endOfStream
            return nil
        }

        guard status != .error else { throw ConversionError.conversionFailed }
        return output.frameLength > 0 ? output : nil
    }

    /// Clears cached resampler state so a new session never inherits tail
    /// samples from the previous utterance.
    func reset() {
        converter?.reset()
        converter = nil
        scratchBuffer = nil
    }
}
