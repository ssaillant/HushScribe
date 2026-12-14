@preconcurrency import AVFoundation
import FluidAudio
import os

// VAD + ASR pipeline
final class StreamingTranscriber: @unchecked Sendable {
    private let asrBackend: any ASRBackend
    private let vadManager: VadManager
    private let speaker: Speaker
    private let audioSource: AudioSource
    private let onSpeechStart: (@Sendable () -> Void)?
    private let onPartial: @Sendable (String) -> Void
    /// The text of a finished piece and, for live sound, when its speech began and ended.
    private let onFinal: @Sendable (String, DateInterval?) -> Void
    /// The other side's sound, kept in memory to tell its voices apart afterwards (system audio only).
    private let voiceBuffer: RemoteVoiceBuffer?
    private let log = Logger(subsystem: "com.drcursor.hushscribe", category: "StreamingTranscriber")

    /// Resampler from source format to 16kHz mono Float32.
    private var converter: AVAudioConverter?
    private let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16000,
        channels: 1,
        interleaved: false
    )!

    init(
        asrBackend: any ASRBackend,
        vadManager: VadManager,
        speaker: Speaker,
        audioSource: AudioSource = .microphone,
        voiceBuffer: RemoteVoiceBuffer? = nil,
        onSpeechStart: (@Sendable () -> Void)? = nil,
        onPartial: @escaping @Sendable (String) -> Void,
        onFinal: @escaping @Sendable (String, DateInterval?) -> Void
    ) {
        self.asrBackend = asrBackend
        self.vadManager = vadManager
        self.speaker = speaker
        self.audioSource = audioSource
        self.onSpeechStart = onSpeechStart
        self.onPartial = onPartial
        self.onFinal = onFinal
        self.voiceBuffer = voiceBuffer
    }

    /// Silero VAD expects chunks of 4096 samples (256ms at 16kHz).
    private static let vadChunkSize = 4096
    // Continuous speech used to be flushed every 6 s at a fixed sample count. That cut words
    // in half and started each piece without context, so words at the joins were lost or
    // replaced by invented ones.
    /// During continuous speech, transcribe after at most ~14 s (one recogniser window)...
    private static let maxSegment = 224_000
    /// ...cutting at the quietest moment of the last 4 s, so the cut falls between words.
    private static let splitSearch = 64_000
    /// Audio kept from just before the detector reports speech (it reports late).
    private static let preRoll = 8_192

    /// Index at which to cut `samples`: the centre of the quietest 100 ms in its last 4 s.
    static func quietestSplit(_ samples: [Float]) -> Int {
        let win = 1_600, hop = 800
        let start = max(win, samples.count - splitSearch)
        var best = samples.count, bestEnergy = Float.greatestFiniteMagnitude
        var i = start
        while i + win <= samples.count - win {
            var e: Float = 0
            for j in i..<(i + win) { e += samples[j] * samples[j] }
            if e < bestEnergy { bestEnergy = e; best = i + win / 2 }
            i += hop
        }
        return best
    }

    /// Where the speech starts and ends inside a piece of sound, in seconds from its first sample.
    /// Loudness is measured in 20 ms steps; speech is where it rises clearly above the quietest
    /// steps and is at least a twelfth of the loud ones. A click of one step does not count.
    /// When the background is too loud to tell, the whole piece is returned.
    static func speechBounds(_ samples: [Float]) -> (from: Double, to: Double) {
        let step = 320
        let whole = (0.0, Double(samples.count) / 16_000)
        let n = samples.count / step
        guard n >= 10 else { return whole }
        var level = [Float](repeating: 0, count: n)
        for i in 0..<n {
            var e: Float = 0
            for j in (i * step)..<((i + 1) * step) { e += samples[j] * samples[j] }
            level[i] = (e / Float(step)).squareRoot()
        }
        let sorted = level.sorted()
        let quiet = sorted[n / 10], loud = sorted[min(n - 1, n * 95 / 100)]
        let threshold = max(quiet * 3, loud / 12)
        guard loud > 0, threshold < loud / 2 else { return whole }
        func isSpeech(_ i: Int) -> Bool {       // this step and at least one of the two around it
            level[i] > threshold && ((i > 0 && level[i - 1] > threshold) || (i + 1 < n && level[i + 1] > threshold))
        }
        guard let first = (0..<n).first(where: isSpeech), let last = (0..<n).last(where: isSpeech), last > first else { return whole }
        return (Double(first * step) / 16_000, Double((last + 1) * step) / 16_000)
    }

    /// Main loop: reads audio buffers, runs VAD, transcribes speech segments.
    /// - Parameter offsetTracker: optional tracker updated with total 16 kHz samples consumed,
    ///   used during file transcription to compute file-relative utterance timestamps.
    /// Returns `true` if the loop exited due to fatal (repeated) errors.
    @discardableResult
    func run(stream: AsyncStream<AVAudioPCMBuffer>, offsetTracker: FileOffsetTracker? = nil) async -> Bool {
        var vadState = await vadManager.makeStreamState()
        var speechSamples: [Float] = []
        var vadBuffer: [Float] = []
        var isSpeaking = false
        var recent: [Float] = []        // the last moments of non-speech audio (pre-roll)
        var bufferCount = 0
        var consecutiveErrors = 0
        var totalVADSamples = 0
        var streamBase: Int?            // where this stream's first sample sits in the voice buffer
        var segStart = 0                // first sample of speechSamples, counted from the stream's start
        // local-meeting-ai: the clock time of the stream's first sample, to time each piece exactly.
        // Sound cannot arrive before it was made, so the earliest "arrival minus sound so far" is the
        // best estimate; a jump of more than 10 s means sound was lost and the clock is set again.
        var samplesSeen = 0
        var clockBase: Double?

        outerLoop: for await buffer in stream {
            bufferCount += 1
            if bufferCount <= 3 {
                let fmt = buffer.format
                diagLog("[\(speaker.rawValue)] buffer #\(bufferCount): frames=\(buffer.frameLength) sr=\(fmt.sampleRate) ch=\(fmt.channelCount) interleaved=\(fmt.isInterleaved) common=\(fmt.commonFormat.rawValue)")
            }

            guard let samples = extractSamples(buffer) else { continue }

            if bufferCount <= 3 {
                let maxVal = samples.max() ?? 0
                diagLog("[\(speaker.rawValue)] samples: count=\(samples.count) max=\(maxVal)")
            }

            if let voiceBuffer {
                let at = voiceBuffer.append(samples)
                if streamBase == nil { streamBase = at }
            }
            samplesSeen += samples.count
            let seen = Date().timeIntervalSinceReferenceDate - Double(samplesSeen) / 16_000
            if let base = clockBase, seen >= base, seen - base <= 10 {} else { clockBase = seen }
            vadBuffer.append(contentsOf: samples)

            while vadBuffer.count >= Self.vadChunkSize {
                let chunk = Array(vadBuffer.prefix(Self.vadChunkSize))
                vadBuffer.removeFirst(Self.vadChunkSize)
                totalVADSamples += Self.vadChunkSize
                offsetTracker?.set(totalVADSamples)

                do {
                    let result = try await vadManager.processStreamingChunk(
                        chunk,
                        state: vadState,
                        config: .default,
                        returnSeconds: true,
                        timeResolution: 2
                    )
                    vadState = result.state
                    consecutiveErrors = 0

                    if let event = result.event {
                        switch event.kind {
                        case .speechStart:
                            isSpeaking = true
                            segStart = totalVADSamples - Self.vadChunkSize - recent.count
                            speechSamples = recent      // keep the onset the detector was late for
                            recent.removeAll(keepingCapacity: true)
                            onSpeechStart?()
                            diagLog("[\(self.speaker.rawValue)] speech start")

                        case .speechEnd:
                            isSpeaking = false
                            diagLog("[\(self.speaker.rawValue)] speech end, samples=\(speechSamples.count)")
                            if speechSamples.count > 8000 {
                                let segment = speechSamples
                                speechSamples.removeAll(keepingCapacity: true)
                                if await !transcribeSegment(segment, at: (streamBase ?? 0) + segStart, clock: clockBase.map { $0 + Double(segStart) / 16_000 }) {
                                    consecutiveErrors += 1
                                    if consecutiveErrors > 10 { break outerLoop }
                                } else {
                                    consecutiveErrors = 0
                                }
                            } else {
                                speechSamples.removeAll(keepingCapacity: true)
                            }
                        }
                    }

                    if !isSpeaking {
                        recent.append(contentsOf: chunk)
                        if recent.count > Self.preRoll { recent.removeFirst(recent.count - Self.preRoll) }
                    }
                    if isSpeaking {
                        speechSamples.append(contentsOf: chunk)

                        // Long unbroken speech: transcribe up to the quietest recent moment and
                        // carry the rest into the next piece, so no audio is dropped.
                        if speechSamples.count >= Self.maxSegment {
                            let cut = Self.quietestSplit(speechSamples)
                            let segment = Array(speechSamples[..<cut])
                            speechSamples = Array(speechSamples[cut...])
                            let at = (streamBase ?? 0) + segStart
                            let clock = clockBase.map { $0 + Double(segStart) / 16_000 }
                            segStart += cut
                            if await !transcribeSegment(segment, at: at, clock: clock) {
                                consecutiveErrors += 1
                                if consecutiveErrors > 10 { break outerLoop }
                            } else {
                                consecutiveErrors = 0
                            }
                        }
                    }
                } catch {
                    log.error("VAD error: \(error.localizedDescription)")
                    consecutiveErrors += 1
                    if consecutiveErrors > 10 { break outerLoop }
                }
            }
        }

        if speechSamples.count > 8000 {
            _ = await transcribeSegment(speechSamples, at: (streamBase ?? 0) + segStart, clock: clockBase.map { $0 + Double(segStart) / 16_000 })
        }

        return consecutiveErrors > 10
    }

    /// Returns `true` on success, `false` on ASR error.
    /// `clock`: the clock time (seconds since the reference date) of the first sample, if known.
    private func transcribeSegment(_ samples: [Float], at start: Int = 0, clock: Double? = nil) async -> Bool {
        do {
            let keep = voiceBuffer?.isEnabled ?? false
            let text: String
            var tokens: [(token: String, start: Double, end: Double)]?
            (text, tokens) = try await asrBackend.transcribeTimed(samples, source: audioSource, onPartial: onPartial)
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return true }
            if keep {
                let offset = Double(start) / Double(RemoteVoiceBuffer.sampleRate)
                voiceBuffer?.add(.init(
                    start: start, end: start + samples.count, text: trimmed,
                    wordTimes: tokens.flatMap { VoiceSeparation.wordTimes(tokens: $0, text: trimmed, offset: offset) }))
            }
            log.info("[\(self.speaker.rawValue)] transcribed: \(trimmed.prefix(80))")
            // When the speech itself began and ended. A piece starts half a second before the speech
            // and ends after the detector's wait for silence, so its edges are trimmed by loudness.
            // (The recogniser's word times were tried first: in a test with known sound they put the
            // first word 0.2 s early and the last word's end 0.6 s late.)
            var spoken: DateInterval?
            if let clock {
                let (from, to) = Self.speechBounds(samples)
                spoken = DateInterval(start: Date(timeIntervalSinceReferenceDate: clock + from), duration: max(0.05, to - from))
            }
            onFinal(trimmed, spoken)
            return true
        } catch {
            log.error("ASR error: \(error.localizedDescription)")
            return false
        }
    }

    /// Extract [Float] samples from an AVAudioPCMBuffer, resampling if needed.
    private func extractSamples(_ buffer: AVAudioPCMBuffer) -> [Float]? {
        let sourceFormat = buffer.format
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return nil }

        // Fast path: already Float32 at 16kHz (common for system audio from ScreenCaptureKit)
        if sourceFormat.commonFormat == .pcmFormatFloat32 && sourceFormat.sampleRate == 16000 {
            guard let channelData = buffer.floatChannelData else { return nil }
            if sourceFormat.channelCount == 1 {
                // Mono — direct copy
                return Array(UnsafeBufferPointer(start: channelData[0], count: frameLength))
            } else {
                // Multi-channel — take first channel only
                return Array(UnsafeBufferPointer(start: channelData[0], count: frameLength))
            }
        }

        // Slow path: need to resample via AVAudioConverter
        if converter == nil || converter?.inputFormat != sourceFormat {
            converter = AVAudioConverter(from: sourceFormat, to: targetFormat)
        }
        guard let converter else { return nil }

        let ratio = targetFormat.sampleRate / sourceFormat.sampleRate
        let outputFrames = AVAudioFrameCount(Double(buffer.frameLength) * ratio)
        guard outputFrames > 0 else { return nil }

        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: targetFormat,
            frameCapacity: outputFrames
        ) else { return nil }

        var error: NSError?
        final class ConsumedFlag: @unchecked Sendable { var value = false }
        let consumed = ConsumedFlag()
        converter.convert(to: outputBuffer, error: &error) { _, outStatus in
            if consumed.value {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed.value = true
            outStatus.pointee = .haveData
            return buffer
        }

        if let error {
            log.error("Resample error: \(error.localizedDescription)")
            return nil
        }

        guard let channelData = outputBuffer.floatChannelData else { return nil }
        return Array(UnsafeBufferPointer(
            start: channelData[0],
            count: Int(outputBuffer.frameLength)
        ))
    }
}
