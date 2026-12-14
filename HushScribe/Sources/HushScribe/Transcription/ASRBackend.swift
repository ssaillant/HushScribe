import FluidAudio

/// Abstraction over ASR engines (FluidAudio / WhisperKit / Apple Speech).
protocol ASRBackend: Sendable {
    func transcribe(_ samples: [Float], source: AudioSource, onPartial: (@Sendable (String) -> Void)?) async throws -> String
    /// The text with, where the engine gives them, the time of each token (seconds from the start of `samples`).
    func transcribeTimed(_ samples: [Float], source: AudioSource, onPartial: (@Sendable (String) -> Void)?) async throws -> (text: String, tokens: [(token: String, start: Double, end: Double)]?)
}

extension ASRBackend {
    func transcribeTimed(_ samples: [Float], source: AudioSource, onPartial: (@Sendable (String) -> Void)?) async throws -> (text: String, tokens: [(token: String, start: Double, end: Double)]?) {
        (try await transcribe(samples, source: source, onPartial: onPartial), nil)
    }
}

/// Wraps FluidAudio's AsrManager.
struct FluidAudioASRBackend: ASRBackend {
    let manager: AsrManager

    func transcribe(_ samples: [Float], source: AudioSource, onPartial: (@Sendable (String) -> Void)?) async throws -> String {
        let result = try await manager.transcribe(samples, source: source)
        return result.text
    }

    func transcribeTimed(_ samples: [Float], source: AudioSource, onPartial: (@Sendable (String) -> Void)?) async throws -> (text: String, tokens: [(token: String, start: Double, end: Double)]?) {
        let result = try await manager.transcribe(samples, source: source)
        return (result.text, result.tokenTimings?.map { ($0.token, $0.startTime, $0.endTime) })
    }
}
