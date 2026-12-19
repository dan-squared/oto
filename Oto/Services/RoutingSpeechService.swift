//
//  RoutingSpeechService.swift
//  Oto
//
//  Thin `SpeechServing` router that delegates each dictation session to the
//  currently selected engine (`AppleSpeechService` or `CohereSpeechService`).
//  The active engine is latched at `prepare()` so changing Settings mid-session
//  can never split `prepare()` and `finish()` across two engines.
//

import Foundation

actor RoutingSpeechService: SpeechServing {
    private let apple: any SpeechServing
    private let cohere: any SpeechServing
    private let engineProvider: @Sendable () -> SpeechEngine
    private var activeEngine: SpeechEngine?
    private var sessionGeneration: UInt64 = 0

    init(
        apple: any SpeechServing,
        cohere: any SpeechServing,
        engineProvider: @escaping @Sendable () -> SpeechEngine = { SpeechEngine.current() }
    ) {
        self.apple = apple
        self.cohere = cohere
        self.engineProvider = engineProvider
    }

    func prepare() async throws {
        sessionGeneration &+= 1
        let gen = sessionGeneration
        let chosen = engineProvider()
        activeEngine = chosen
        do {
            try await service(for: chosen).prepare()
        } catch {
            if sessionGeneration == gen {
                activeEngine = nil
            }
            throw error
        }
    }

    func finish() async throws -> String {
        let gen = sessionGeneration
        let engine = activeEngine ?? engineProvider()
        defer {
            if sessionGeneration == gen {
                activeEngine = nil
            }
        }
        return try await service(for: engine).finish()
    }

    func cancel() async {
        sessionGeneration &+= 1
        let engine = activeEngine ?? engineProvider()
        activeEngine = nil
        await service(for: engine).cancel()
    }

    func stopStreaming() async {
        let engine = activeEngine ?? engineProvider()
        await service(for: engine).stopStreaming()
    }

    func setPartialHandler(_ handler: (@Sendable (SpeechPartialUpdate) -> Void)?) async {
        await apple.setPartialHandler(handler)
        await cohere.setPartialHandler(handler)
    }

    func setContextualStrings(_ terms: [String]) async {
        await apple.setContextualStrings(terms)
        await cohere.setContextualStrings(terms)
    }

    private func service(for engine: SpeechEngine) -> any SpeechServing {
        switch engine {
        case .appleSpeech: apple
        case .cohereNano: cohere
        }
    }
}
