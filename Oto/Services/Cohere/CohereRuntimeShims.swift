//
//  CohereRuntimeShims.swift
//  Oto
//
//  Minimal Oto-local shims for the vendored Apache-2.0 FluidAudio Cohere
//  CoreML runtime (`CohereAsrConfig.swift` and `CoherePipeline.swift` from
//  FluidInference/FluidAudio @ c95fd7a2b744a70d6c58631093d5b6f8eabc81cd).
//

import Accelerate
import Foundation
import os

nonisolated struct AppLogger: Sendable {
    private let logger: Logger

    init(category: String) {
        self.logger = Logger(subsystem: "app.Oto", category: category)
    }

    func debug(_ message: String) {
        logger.debug("\(message, privacy: .public)")
    }

    func info(_ message: String) {
        logger.info("\(message, privacy: .public)")
    }

    func notice(_ message: String) {
        logger.notice("\(message, privacy: .public)")
    }

    func warning(_ message: String) {
        logger.warning("\(message, privacy: .public)")
    }

    func error(_ message: String) {
        logger.error("\(message, privacy: .public)")
    }
}

nonisolated enum ModelNames {
    nonisolated enum CohereTranscribe {
        static let encoderCompiledFile = "cohere_encoder.mlmodelc"
        static let decoderCacheExternalCompiledFile = "cohere_decoder_cache_external.mlmodelc"
        static let decoderCacheExternalV2CompiledFile = "cohere_decoder_cache_external_v2.mlmodelc"
        static let decoderCacheExternalV3CompiledFile = "cohere_decoder_cache_external_v3.mlmodelc"
    }
}

public nonisolated enum Repo: String, Sendable {
    case cohereTranscribeCoreml = "FluidInference/cohere-transcribe-03-2026-coreml"
    case cohereTranscribe2NanoCoreml = "FluidInference/cohere-transcribe-2.0-nano-coreml"
    case cohereTranscribe2Coreml = "FluidInference/cohere-transcribe-2.0-coreml"
}

nonisolated enum Float16Conversion {
    static func fromFloat32(src: UnsafePointer<Float>, dst: UnsafeMutablePointer<UInt16>, count: Int) {
        guard count > 0 else { return }
        var srcBuf = vImage_Buffer(
            data: UnsafeMutableRawPointer(mutating: src),
            height: 1,
            width: vImagePixelCount(count),
            rowBytes: count * MemoryLayout<Float>.stride
        )
        var dstBuf = vImage_Buffer(
            data: UnsafeMutableRawPointer(dst),
            height: 1,
            width: vImagePixelCount(count),
            rowBytes: count * MemoryLayout<UInt16>.stride
        )
        vImageConvert_PlanarFtoPlanar16F(&srcBuf, &dstBuf, 0)
    }

    static func toFloat32(src: UnsafePointer<UInt16>, dst: UnsafeMutablePointer<Float>, count: Int) {
        guard count > 0 else { return }
        var srcBuf = vImage_Buffer(
            data: UnsafeMutableRawPointer(mutating: src),
            height: 1,
            width: vImagePixelCount(count),
            rowBytes: count * MemoryLayout<UInt16>.stride
        )
        var dstBuf = vImage_Buffer(
            data: UnsafeMutableRawPointer(dst),
            height: 1,
            width: vImagePixelCount(count),
            rowBytes: count * MemoryLayout<Float>.stride
        )
        vImageConvert_Planar16FtoPlanarF(&srcBuf, &dstBuf, 0)
    }
}
