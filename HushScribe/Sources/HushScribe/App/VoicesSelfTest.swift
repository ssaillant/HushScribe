@preconcurrency import AVFoundation
import FluidAudio
import Foundation

// local-meeting-ai: `HushScribe --voices-selftest <audio file>` runs a (synthetic) sound file
// through the same path as the other side of a call (speech detection, transcription, sound
// kept in memory, voices told apart, transcript relabelled) and prints the result. It records
// nothing and writes nothing. With LMA_REALTIME=1 the file is fed at the speed of live sound, so
// the exact start and length written for each piece can be compared with the file.
enum VoicesSelfTest {
    static func runIfAsked() {
        guard let i = CommandLine.arguments.firstIndex(of: "--voices-selftest"), CommandLine.arguments.count > i + 1 else { return }
        let url = URL(fileURLWithPath: CommandLine.arguments[i + 1])
        let english = UserDefaults.standard.bool(forKey: "lmaEnglishOnlySpeechModel")
        Task.detached {
            do { try await run(url, english: english) } catch { print("FAILED:", error.localizedDescription); exit(1) }
            exit(0)
        }
        dispatchMain()
    }

    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var text = ""
        var began = Date()
        func add(_ s: String, _ spoken: DateInterval?) {
            lock.lock()
            let exact = spoken.map { String(format: " <!--t %.2f %.2f-->", $0.start.timeIntervalSince(began), $0.duration) } ?? ""
            text += "**Them** (10:00:30)\(exact)\n\(s)\n\n"
            lock.unlock()
        }
        var value: String { lock.lock(); defer { lock.unlock() }; return text }
    }

    private static func run(_ url: URL, english: Bool) async throws {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let models = try await AsrModels.loadFromCache(version: english ? .v2 : .v3)
        let asr = AsrManager(config: .default)
        try await asr.loadModels(models)
        let vad = try await VadManager(config: VadConfig(defaultThreshold: 0.92))

        let buffer = RemoteVoiceBuffer()
        buffer.begin(enabled: true)
        let lines = Lines()
        let transcriber = StreamingTranscriber(
            asrBackend: FluidAudioASRBackend(manager: asr), vadManager: vad, speaker: .them,
            audioSource: .system, voiceBuffer: buffer, onPartial: { _ in }, onFinal: { text, spoken in lines.add(text, spoken) })

        let realtime = ProcessInfo.processInfo.environment["LMA_REALTIME"] == "1"
        let t0 = Date()
        lines.began = t0
        let stream = AsyncStream<AVAudioPCMBuffer> { cont in
            Task.detached {
                var sent = 0.0
                while file.framePosition < file.length {
                    guard let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800),
                          (try? file.read(into: b, frameCount: 4_800)) != nil, b.frameLength > 0 else { break }
                    sent += Double(b.frameLength) / format.sampleRate
                    if realtime {       // a buffer is delivered when its last sample has been "heard"
                        let wait = t0.addingTimeInterval(sent).timeIntervalSinceNow
                        if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
                    }
                    cont.yield(b)
                }
                cont.finish()
            }
        }
        _ = await transcriber.run(stream: stream)
        let t1 = Date()

        let (audio, pieces) = buffer.take()
        let env = ProcessInfo.processInfo.environment
        var config = VoiceSeparation.diarizerConfig()
        if let v = env["LMA_T"].flatMap(Double.init) { config.clustering.threshold = v }
        if let v = env["LMA_FA"].flatMap(Double.init) { config.clustering.warmStartFa = v }
        if let v = env["LMA_FB"].flatMap(Double.init) { config.clustering.warmStartFb = v }
        if let v = env["LMA_MIN"].flatMap(Int.init) { config.clustering.minSpeakers = v }
        let diarizer = OfflineDiarizerManager(config: config)
        try await diarizer.prepareModels()
        let result = env["LMA_URL"] != nil ? try await diarizer.process(url) : try await diarizer.process(audio: audio)
        let segments = result.segments.map { (speakerId: $0.speakerId, startTime: $0.startTimeSeconds, endTime: $0.endTimeSeconds) }
        let seconds = Double(audio.count) / 16_000
        print(String(format: "sound %.0f s | transcribed in %.0f s | voices told apart in %.0f s", seconds, t1.timeIntervalSince(t0), Date().timeIntervalSince(t1)))
        print("pieces \(pieces.count), with word times \(pieces.filter { $0.wordTimes != nil }.count) | segments \(segments.count) | voices \(Set(segments.map(\.speakerId)).count)")
        for p in pieces {
            let w = p.wordTimes ?? []
            print(String(format: "piece %.2f–%.2f s; first word %.2f–%.2f; last words ", Double(p.start) / 16_000, Double(p.end) / 16_000, w.first?.start ?? -1, w.first?.end ?? -1)
                  + w.suffix(3).map { String(format: "%.2f–%.2f", $0.start, $0.end) }.joined(separator: " "))
        }
        for s in segments { print(String(format: "  %6.1f – %6.1f  %@", s.startTime, s.endTime, s.speakerId)) }
        guard let labelled = VoiceSeparation.label(pieces: pieces, segments: segments) else {
            print("fewer than two voices: transcript left as it is\n" + lines.value); return
        }
        print("----\n" + VoiceSeparation.rewrite(lines.value, with: labelled).content)
    }
}
