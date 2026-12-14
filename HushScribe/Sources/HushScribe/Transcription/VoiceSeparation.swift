import FluidAudio
import Foundation

// local-meeting-ai: telling the people on the other side of a call apart.
//
// The other side's sound is held in memory while the call lasts and is thrown away when
// the call ends. It is never written to disk. When the call stops, the voices are grouped
// ("Speaker 2", "Speaker 3", ...) and the transcript's "Them" lines get those labels.

/// The other side of a call: its sound (in memory only) and where each transcribed piece sits in it.
final class RemoteVoiceBuffer: @unchecked Sendable {
    struct Piece: Sendable {
        let start: Int              // first sample of the piece
        let end: Int                // one past its last sample
        let text: String
        let wordTimes: [WordTime]?  // seconds from the start of the call, one per word of `text`
    }

    struct WordTime: Sendable, Equatable { var start: Double; var end: Double }

    static let sampleRate = 16_000
    /// Four hours (about 460 MB). Past that the rest of the call keeps the label "Them".
    static let maxSamples = sampleRate * 60 * 60 * 4

    private let lock = NSLock()
    private var samples: [Int16] = []
    private var total = 0
    private var pieces: [Piece] = []
    private var enabled = false

    /// Start of a call: forget anything left over.
    func begin(enabled: Bool) {
        lock.lock(); defer { lock.unlock() }
        samples = []; pieces = []; total = 0
        self.enabled = enabled
    }

    var isEnabled: Bool { lock.lock(); defer { lock.unlock() }; return enabled }

    /// Adds sound and returns the position of its first sample.
    @discardableResult
    func append(_ new: [Float]) -> Int {
        lock.lock(); defer { lock.unlock() }
        let at = total
        total += new.count
        guard enabled, at == samples.count, samples.count + new.count <= Self.maxSamples else { return at }
        samples.reserveCapacity(samples.count + new.count)
        for v in new { samples.append(Int16(max(-1, min(1, v)) * 32767)) }
        return at
    }

    func add(_ piece: Piece) {
        lock.lock(); defer { lock.unlock() }
        if enabled { pieces.append(piece) }
    }

    /// End of a call: hands over what was kept and forgets it.
    func take() -> (audio: [Float], pieces: [Piece]) {
        lock.lock(); defer { lock.unlock() }
        let audio = samples.map { Float($0) / 32767 }
        let p = pieces
        samples = []; pieces = []; total = 0
        return (audio, p)
    }
}

enum VoiceSeparation {
    typealias Segment = (speakerId: String, startTime: Float, endTime: Float)

    struct Part: Equatable, Sendable {
        let speaker: String?        // nil: could not tell, stays "Them"
        let text: String
        /// How long before the end of the whole piece this part ended, so that each part of a
        /// split piece gets its own time in the transcript.
        var secondsEarlier: Double = 0
        /// For a part of a split piece: how long after the piece's first word it began, and how
        /// long it lasted (0: not known, or the piece was not split).
        var offset: Double = 0
        var length: Double = 0
    }

    struct Labelled: Sendable {
        let text: String
        let parts: [Part]
    }

    /// How alike two stretches of sound must be to count as one person (0 to 1). The library's own
    /// 0.6 put four to six clearly different voices into one or two groups in tests; 0.75 to 0.9 kept
    /// them apart. `defaults write com.drcursor.hushscribe lmaVoiceThreshold 0.85` changes it.
    static var threshold: Double {
        let v = UserDefaults.standard.double(forKey: "lmaVoiceThreshold")
        return v >= 0.5 && v <= 0.95 ? v : 0.8
    }

    static func diarizerConfig() -> OfflineDiarizerConfig {
        var config = OfflineDiarizerConfig.default
        config.clustering.threshold = threshold
        return config
    }

    /// A voice heard for less than this in total is treated as noise, not as a person.
    static let minSpeakerSeconds: Float = 4
    /// A change of speaker inside one piece counts only if both sides have at least this many words.
    static let minRunWords = 4

    /// One time span per word of `text`, from the recogniser's token times. Nil when they do not line up.
    static func wordTimes(tokens: [(token: String, start: Double, end: Double)], text: String, offset: Double) -> [RemoteVoiceBuffer.WordTime]? {
        var words: [RemoteVoiceBuffer.WordTime] = []
        var open = false
        for t in tokens {
            for c in t.token.replacingOccurrences(of: "▁", with: " ") {
                if c == " " || c == "\n" { open = false; continue }
                if open { words[words.count - 1].end = max(words[words.count - 1].end, offset + t.end) }
                else { words.append(.init(start: offset + t.start, end: offset + t.end)); open = true }
            }
        }
        let n = text.split(whereSeparator: { $0 == " " || $0 == "\n" }).count
        guard n > 0, words.count == n else { return nil }
        return words
    }

    /// Without token times: words spread over the piece in proportion to their length.
    static func spreadWords(_ words: [String], from a: Double, to b: Double) -> [RemoteVoiceBuffer.WordTime] {
        let total = Double(max(1, words.reduce(0) { $0 + $1.count + 1 }))
        var at = 0.0
        return words.map { w in
            let s = a + (b - a) * at / total
            at += Double(w.count + 1)
            return .init(start: s, end: a + (b - a) * at / total)
        }
    }

    /// Voices in order of first appearance become "Speaker 2", "Speaker 3", ... ("You" is speaker 1).
    /// Voices heard only for a moment are left out.
    static func names(for segments: [Segment]) -> [String: String] {
        var seconds: [String: Float] = [:]
        for s in segments { seconds[s.speakerId, default: 0] += max(0, s.endTime - s.startTime) }
        var out: [String: String] = [:]
        var n = 2
        for s in segments.sorted(by: { $0.startTime < $1.startTime })
        where out[s.speakerId] == nil && (seconds[s.speakerId] ?? 0) >= minSpeakerSeconds {
            out[s.speakerId] = "Speaker \(n)"; n += 1
        }
        return out
    }

    private static func speaker(at t: Double, _ segments: [Segment], _ names: [String: String]) -> String? {
        var best: String?
        var bestGap = 1.5
        for s in segments {
            guard let name = names[s.speakerId] else { continue }
            if t >= Double(s.startTime) && t <= Double(s.endTime) { return name }
            let gap = min(abs(t - Double(s.startTime)), abs(t - Double(s.endTime)))
            if gap < bestGap { bestGap = gap; best = name }
        }
        return best
    }

    private static func mainSpeaker(from a: Double, to b: Double, _ segments: [Segment], _ names: [String: String]) -> String? {
        var seconds: [String: Double] = [:]
        for s in segments {
            guard let name = names[s.speakerId] else { continue }
            let overlap = min(b, Double(s.endTime)) - max(a, Double(s.startTime))
            if overlap > 0 { seconds[name, default: 0] += overlap }
        }
        if let top = seconds.max(by: { $0.value < $1.value }) { return top.key }
        return speaker(at: (a + b) / 2, segments, names)
    }

    /// Who said one transcribed piece. A piece in which the speaker changes is split there.
    static func label(_ piece: RemoteVoiceBuffer.Piece, segments: [Segment], names: [String: String]) -> [Part] {
        let rate = Double(RemoteVoiceBuffer.sampleRate)
        let from = Double(piece.start) / rate, to = Double(piece.end) / rate
        let whole = mainSpeaker(from: from, to: to, segments, names)
        let words = piece.text.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init)
        guard words.count >= 2 * minRunWords else { return [Part(speaker: whole, text: piece.text)] }
        var times = piece.wordTimes ?? []
        if times.count != words.count { times = spreadWords(words, from: from, to: to) }

        var who: [String?] = times.map { mainSpeaker(from: $0.start, to: max($0.end, $0.start + 0.05), segments, names) }
        // A word nobody was heard on takes the speaker of the word before it.
        var last: String? = who.first(where: { $0 != nil }) ?? nil
        for i in who.indices { if let w = who[i] { last = w } else { who[i] = last } }
        guard who.contains(where: { $0 != nil }) else { return [Part(speaker: whole, text: piece.text)] }

        // Runs of words by the same speaker; short runs are folded into a neighbour.
        var runs: [(speaker: String?, from: Int, to: Int)] = []
        func tidy() {
            var merged: [(speaker: String?, from: Int, to: Int)] = []
            for r in runs where r.to > r.from {
                if let m = merged.last, m.speaker == r.speaker { merged[merged.count - 1].to = r.to } else { merged.append(r) }
            }
            runs = merged
        }
        for i in who.indices { runs.append((who[i], i, i + 1)) }
        tidy()
        while runs.count > 1, let i = runs.indices.min(by: { runs[$0].to - runs[$0].from < runs[$1].to - runs[$1].from }),
              runs[i].to - runs[i].from < minRunWords {
            let left = i > 0 ? runs[i - 1].to - runs[i - 1].from : -1
            let right = i < runs.count - 1 ? runs[i + 1].to - runs[i + 1].from : -1
            if left >= right { runs[i - 1].to = runs[i].to } else { runs[i + 1].from = runs[i].from }
            runs[i].to = runs[i].from
            tidy()
        }

        // People change at a pause, usually at the end of a sentence: move each change to the
        // most likely such place within three words of where the voices say it is.
        if runs.count > 1 {
            for r in 1..<runs.count {
                let cut = runs[r].from
                let lo = max(runs[r - 1].from + 1, cut - 3), hi = min(runs[r].to - 1, cut + 3)
                guard lo <= hi else { continue }
                func score(_ k: Int) -> Double {
                    var s = max(0, times[k].start - times[k - 1].end)
                    if let c = words[k - 1].last { s += ".?!".contains(c) ? 0.4 : (",;:".contains(c) ? 0.1 : 0) }
                    return s - 0.02 * Double(abs(k - cut))
                }
                let best = (lo...hi).max(by: { score($0) < score($1) }) ?? cut
                runs[r - 1].to = best; runs[r].from = best
            }
            tidy()
        }
        let end = times[times.count - 1].end
        return runs.map {
            Part(speaker: $0.speaker, text: words[$0.from..<$0.to].joined(separator: " "),
                 secondsEarlier: max(0, end - times[$0.to - 1].end),
                 offset: max(0, times[$0.from].start - times[0].start),
                 length: runs.count > 1 ? max(0.05, times[$0.to - 1].end - times[$0.from].start) : 0)
        }
    }

    /// Labels for every piece, or nil when fewer than two voices were found (nothing to tell apart).
    static func label(pieces: [RemoteVoiceBuffer.Piece], segments: [Segment]) -> [Labelled]? {
        let names = names(for: segments)
        guard names.count >= 2 else { return nil }
        return pieces.map { Labelled(text: $0.text, parts: label($0, segments: segments, names: names)) }
    }

    /// A clock time "HH:mm:ss" moved back by some seconds.
    static func earlier(_ time: String, by seconds: Double) -> String {
        let p = time.split(separator: ":").compactMap { Int($0) }
        guard p.count == 3, seconds >= 0.5 else { return time }
        let s = ((p[0] * 3600 + p[1] * 60 + p[2] - Int(seconds.rounded())) % 86_400 + 86_400) % 86_400
        return String(format: "%02d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
    }

    /// The transcript with its "Them" lines relabelled. Lines are matched to pieces in order, by their text.
    static func rewrite(_ content: String, with labelled: [Labelled]) -> (content: String, speakers: Set<String>) {
        guard let regex = try? NSRegularExpression(pattern: #"\*\*Them\*\* \((\d{2}:\d{2}:\d{2})\)(?: <!--t ([0-9.]+) ([0-9.]+)-->)?\n([^\n]*)\n"#) else {
            return (content, [])
        }
        let ns = content as NSString
        var out = ""
        var cursor = 0
        var next = 0
        var speakers: Set<String> = []
        for m in regex.matches(in: content, range: NSRange(location: 0, length: ns.length)) {
            let time = ns.substring(with: m.range(at: 1))
            let text = ns.substring(with: m.range(at: 4)).trimmingCharacters(in: .whitespaces)
            // The exact start and length of the speech, where the line carries them.
            let began = m.range(at: 2).location == NSNotFound ? nil : Double(ns.substring(with: m.range(at: 2)))
            let lasted = m.range(at: 3).location == NSNotFound ? nil : Double(ns.substring(with: m.range(at: 3)))
            guard let j = (next..<min(next + 8, labelled.count)).first(where: { labelled[$0].text == text }) else { continue }
            next = j + 1
            out += ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
            out += labelled[j].parts.map { part -> String in
                if let s = part.speaker { speakers.insert(s) }
                var exact = ""
                if let began, let lasted {
                    let split = part.length > 0
                    exact = String(format: " <!--t %.2f %.2f-->", locale: Locale(identifier: "en_US_POSIX"),
                                   split ? began + part.offset : began, split ? part.length : lasted)
                }
                return "**\(part.speaker ?? "Them")** (\(earlier(time, by: part.secondsEarlier)))\(exact)\n\(part.text)\n"
            }.joined(separator: "\n")
            cursor = m.range.location + m.range.length
        }
        out += ns.substring(from: cursor)
        return (out, speakers)
    }
}
