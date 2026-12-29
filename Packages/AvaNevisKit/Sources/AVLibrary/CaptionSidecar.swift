import AVCore
import Foundation

struct CaptionCue: Hashable, Sendable {
    var startMs: Int
    var endMs: Int
    var text: String
    var speaker: String?
}

/// The desktop's caption timing file, schema version 1.
///
/// Beside the desktop's fields this app writes `mobileSegments`: the engine's
/// own segments with their word timings, in milliseconds. Cues are cut to
/// subtitle length, so they alone could not give the transcript back.
struct CaptionSidecar: Hashable, Sendable {
    static let schemaVersion = 1

    var sourceTranscriptHash: String
    var engine: String
    var timingPrecision: String
    var cues: [CaptionCue]
    var segments: [TranscriptSegment]?
    /// The segments that were split off the one before them where the speaker changes, and
    /// whether a space parted the two. In the file: `continues` with `space` or `none`.
    var splits: [Int: Bool] = [:]

    // MARK: File form

    /// - Parameter old: the file this one replaces. What is not known in it stays.
    func serialized(over old: Data? = nil) -> Data {
        var object = old.flatMap { (try? JSONValue.parse($0))?.value.objectValue } ?? JSONObject()
        for (key, value) in [
            ("schemaVersion", .int(Self.schemaVersion)),
            ("sourceTranscriptHash", .string(sourceTranscriptHash)),
            ("engine", .string(engine)),
            ("timingPrecision", .string(timingPrecision)),
            ("cues", .array(cues.map { cue in
                Self.timedObject(cue.startMs, cue.endMs, cue.text, cue.speaker)
            })),
        ] as [(String, JSONValue)] { object[key] = value }
        if let segments {
            object["mobileSegments"] = .array(segments.enumerated().map { index, segment in
                guard case .object(var item) = Self.timedObject(
                    Self.wholeMilliseconds(segment.start), Self.wholeMilliseconds(segment.end), segment.text, segment.speaker
                ) else { return .null }
                if let words = segment.words {
                    item["words"] = .array(words.map {
                        Self.timedObject(Self.wholeMilliseconds($0.start), Self.wholeMilliseconds($0.end), $0.text, nil)
                    })
                }
                if let spaced = splits[index] { item["continues"] = .string(spaced ? "space" : "none") }
                return .object(item)
            })
        }
        return JSONValue.object(object).serialized() + Data("\n".utf8)
    }

    private static func timedObject(_ start: Int, _ end: Int, _ text: String, _ speaker: String?) -> JSONValue {
        var object = JSONObject([("startMs", .int(start)), ("endMs", .int(end)), ("text", .string(text))])
        if let speaker { object["speaker"] = .string(speaker) }
        return .object(object)
    }

    enum Problem: Error, Hashable { case invalid, stale }

    /// Reads a timing file, by the desktop's rules, and checks that it belongs
    /// to this transcript. Unlike the desktop, any engine name is accepted.
    init(data: Data, transcriptHash: String) throws(Problem) {
        try self.init((try? JSONValue.parse(data))?.value.objectValue, transcriptHash: transcriptHash)
    }

    /// Of a file that is parsed already.
    init(_ object: JSONObject?, transcriptHash: String) throws(Problem) {
        guard let object,
              object["schemaVersion"]?.intValue == Self.schemaVersion,
              let hash = object["sourceTranscriptHash"]?.stringValue,
              let engine = object["engine"]?.stringValue, !engine.isEmpty,
              let precision = object["timingPrecision"]?.stringValue, ["segment", "word"].contains(precision),
              let items = object["cues"]?.arrayValue
        else { throw .invalid }
        guard hash == transcriptHash else { throw .stale }

        var cues: [CaptionCue] = []
        var previousEnd = 0
        for item in items {
            guard let cue = Self.cue(item), cue.startMs >= previousEnd, cue.endMs > cue.startMs,
                  !TextRules.trimmed(cue.text).isEmpty
            else { throw .invalid }
            previousEnd = cue.endMs
            cues.append(cue)
        }
        sourceTranscriptHash = hash
        self.engine = engine
        timingPrecision = precision
        self.cues = cues
        segments = Self.segments(object["mobileSegments"])
        for (index, item) in (object["mobileSegments"]?.arrayValue ?? []).enumerated() {
            if let mark = item.objectValue?["continues"]?.stringValue { splits[index] = mark != "none" }
        }
    }

    init(sourceTranscriptHash: String, engine: String, segments: [TranscriptSegment], duration: TimeInterval) {
        self.sourceTranscriptHash = sourceTranscriptHash
        self.engine = engine
        self.segments = segments
        (cues, timingPrecision) = CaptionCueBuilder.cues(from: segments, duration: duration)
    }

    private static func cue(_ value: JSONValue) -> CaptionCue? {
        guard let object = value.objectValue, let start = object["startMs"]?.intValue, let end = object["endMs"]?.intValue,
              // Near the largest number there would be no room left to count on.
              start >= 0, end <= Int.max / 2, let text = object["text"]?.stringValue
        else { return nil }
        var speaker: String?
        switch object["speaker"] {
        case nil, .null?: break
        case .string(let name)? where !TextRules.trimmed(name).isEmpty: speaker = name
        default: return nil
        }
        return CaptionCue(startMs: start, endMs: end, text: text, speaker: speaker)
    }

    /// All segments or none: a damaged list falls back to the cues.
    private static func segments(_ value: JSONValue?) -> [TranscriptSegment]? {
        guard let items = value?.arrayValue else { return nil }
        var result: [TranscriptSegment] = []
        for item in items {
            guard let base = cue(item) else { return nil }
            var words: [WordTiming]?
            if let list = item.objectValue?["words"]?.arrayValue {
                let parsed = list.compactMap(cue)
                guard parsed.count == list.count else { return nil }
                words = parsed.map { WordTiming(start: seconds($0.startMs), end: seconds($0.endMs), text: $0.text) }
            }
            result.append(TranscriptSegment(
                start: seconds(base.startMs), end: seconds(base.endMs), text: base.text, speaker: base.speaker, words: words
            ))
        }
        return result
    }

    var transcriptSegments: [TranscriptSegment] {
        segments ?? cues.map {
            TranscriptSegment(start: Self.seconds($0.startMs), end: Self.seconds($0.endMs), text: $0.text, speaker: $0.speaker)
        }
    }

    static func seconds(_ milliseconds: Int) -> TimeInterval { Double(milliseconds) / 1000 }

    /// Never past the time itself: the transcript shows whole seconds, and the same ones must come
    /// out when it is written again from these. The small addition keeps a time that was read from
    /// here as it is.
    private static func wholeMilliseconds(_ seconds: TimeInterval) -> Int {
        Int((TextRules.seconds(seconds) * 1000 + 0.0001).rounded(.down))
    }

    static func milliseconds(_ seconds: TimeInterval) -> Int {
        Int((TextRules.seconds(seconds) * 1000).rounded(.toNearestOrEven))
    }
}

/// Cuts segments into subtitle-length cues by the desktop's rules. Only real
/// word timings are used to cut; without them a segment stays one cue, because
/// a cut by text length would invent timings.
enum CaptionCueBuilder {
    static let maximumDurationMs = 7000
    static let maximumLength = 84
    static let minimumDurationMs = 100

    private struct Word {
        var startMs: Int
        var endMs: Int
        var text: String
        var joinsPrevious: Bool
    }

    private static let sentenceEnd = Set<Unicode.Scalar>(".!?。！？؟۔".unicodeScalars)
    private static let attached = Set<Unicode.Scalar>(",.;:!?%)]}…，。！？、；：،؛؟۔".unicodeScalars)

    static func cues(from segments: [TranscriptSegment], duration: TimeInterval) -> ([CaptionCue], String) {
        let limit = duration.isFinite && duration > 0 ? CaptionSidecar.milliseconds(duration) : nil
        var raw: [CaptionCue] = []
        var allTimed = true
        for segment in segments {
            let speaker = segment.speaker.map(TextRules.collapsed).flatMap { $0.isEmpty ? nil : $0 }
            if let words = words(of: segment) {
                raw += cut(words, speaker: speaker)
                continue
            }
            let text = TextRules.collapsed(segment.text)
            guard !text.isEmpty else { continue }
            allTimed = false
            let start = min(CaptionSidecar.milliseconds(segment.start), limit ?? .max)
            let end = max(start, min(CaptionSidecar.milliseconds(segment.end), limit ?? .max))
            raw.append(CaptionCue(startMs: start, endMs: end, text: text, speaker: speaker))
        }
        let sorted = raw.enumerated().sorted {
            ($0.element.startMs, $0.element.endMs, $0.offset) < ($1.element.startMs, $1.element.endMs, $1.offset)
        }.map(\.element)
        let cues = monotonic(sorted, limit: limit)
        return (cues, allTimed && !cues.isEmpty ? "word" : "segment")
    }

    /// Makes cues follow each other without overlap, each at least 100 ms long.
    static func monotonic(_ sorted: [CaptionCue], limit: Int? = nil) -> [CaptionCue] {
        var result: [CaptionCue] = []
        for var cue in sorted {
            if let limit, cue.startMs > limit {
                cue.startMs = limit
                cue.endMs = max(limit, cue.endMs)
            }
            if let previous = result.last, cue.startMs < previous.endMs {
                if cue.startMs - previous.startMs >= minimumDurationMs {
                    result[result.count - 1].endMs = cue.startMs
                } else {
                    cue.startMs = previous.endMs
                }
            }
            cue.endMs = max(cue.endMs, cue.startMs + minimumDurationMs)
            result.append(cue)
        }
        return result
    }

    private static func words(of segment: TranscriptSegment) -> [Word]? {
        guard let timings = segment.words, !timings.isEmpty else { return nil }
        func startsWithSpace(_ text: String) -> Bool { text.unicodeScalars.first.map(TextRules.isSpace) ?? false }
        // Some engines mark a new word with a leading space; then a token without one continues the word.
        let marksSpaces = timings.dropFirst().contains { startsWithSpace($0.text) }
        var words: [Word] = []
        for (index, timing) in timings.enumerated() {
            let text = TextRules.collapsed(timing.text)
            guard !text.isEmpty else { continue }
            guard timing.start.isFinite, timing.end.isFinite else { return nil }
            let start = CaptionSidecar.milliseconds(timing.start)
            words.append(Word(
                startMs: start,
                endMs: max(start, CaptionSidecar.milliseconds(timing.end)),
                text: text,
                joinsPrevious: index > 0 && marksSpaces && !startsWithSpace(timing.text)
            ))
        }
        return words.isEmpty ? nil : words
    }

    private static func joined(_ words: [Word]) -> String {
        var text = ""
        for (index, word) in words.enumerated() {
            if index > 0, !word.joinsPrevious, !word.text.unicodeScalars.allSatisfy(attached.contains) { text += " " }
            text += word.text
        }
        return text
    }

    private static func cut(_ words: [Word], speaker: String?) -> [CaptionCue] {
        var cues: [CaptionCue] = []
        var bucket: [Word] = []
        func flush() {
            guard let first = bucket.first, let last = bucket.last else { return }
            cues.append(CaptionCue(startMs: first.startMs, endMs: max(first.startMs, last.endMs), text: joined(bucket), speaker: speaker))
            bucket.removeAll()
        }
        for word in words {
            if let first = bucket.first, let last = bucket.last {
                let duration = max(word.endMs, last.endMs) - first.startMs
                if duration > maximumDurationMs || joined(bucket + [word]).unicodeScalars.count > maximumLength { flush() }
            }
            bucket.append(word)
            if let last = word.text.unicodeScalars.last, sentenceEnd.contains(last),
               word.endMs - bucket[0].startMs >= 1200 || joined(bucket).unicodeScalars.count >= 25 {
                flush()
            }
        }
        flush()
        return cues
    }
}
