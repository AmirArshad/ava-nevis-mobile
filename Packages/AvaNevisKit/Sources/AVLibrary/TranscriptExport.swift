import AVCore
import Foundation

/// Why a transcript could not be exported.
public enum TranscriptExportError: Error, Hashable, Sendable, LocalizedError {
    case noTranscript
    /// There is no caption timing file. The transcript alone only has whole seconds.
    case subtitleTimingsMissing
    /// The transcript was changed after its timings were made.
    case subtitleTimingsStale
    case subtitleTimingsInvalid

    // The desktop's wording.
    public var errorDescription: String? {
        switch self {
        case .noTranscript:
            "This recording has no transcript yet."
        case .subtitleTimingsMissing:
            "Subtitles need exact line timings. Transcribe the recording again to create them."
        case .subtitleTimingsStale:
            "This transcript changed after its subtitle timings were created. Transcribe the recording again to update them."
        case .subtitleTimingsInvalid:
            "The saved subtitle timings are damaged. Transcribe the recording again to create them."
        }
    }
}

/// The names the user gave to speakers, from the record's `ai.diarization.speakerNames`.
struct SpeakerNames: Hashable, Sendable {
    private var names: [String: String] = [:]
    /// The labels with a name, in the order of the record.
    private var labels: [String] = []

    private static let label = "(?:Speaker (?:[1-9][0-9]?)|SPEAKER_[0-9]{2})"
    static let key = TextPattern(label)
    private static let lineLabel = TextPattern(
        #"^(\s*(?:(?:\*\*)?\[[0-9]{1,2}:[0-9]{2}(?::[0-9]{2})?\s+-\s+[0-9]{1,2}:[0-9]{2}(?::[0-9]{2})?\](?:\*\*)?\s*)?)\*\*(\#(label)):\*\*"#,
        options: .anchorsMatchLines
    )
    private static let markup = TextPattern(#"[\\`_{}\[\]<>!#~|]"#)

    init(record: JSONObject) {
        let stored = record["ai"]?.objectValue?["diarization"]?.objectValue?["speakerNames"]?.objectValue
        for entry in stored?.entries ?? [] where Self.key.wholeMatch(in: entry.key) != nil {
            if let name = entry.value.stringValue.map(Self.clean), !name.isEmpty {
                names[entry.key] = name
                labels.append(entry.key)
            }
        }
    }

    /// The names, each once: by the first line of their speakers, then those without a line.
    /// A label that was "renamed" to itself is no name.
    func inOrder(ofSpeakers speakers: [String?]) -> [String] {
        var seen: Set<String> = []
        return (speakers.compactMap(\.self) + labels).compactMap { label in
            guard let name = names[label], name != label, seen.insert(name).inserted else { return nil }
            return name
        }
    }

    static func clean(_ name: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in name.unicodeScalars where scalar != "*" {
            switch scalar.properties.generalCategory {
            case .control, .format, .surrogate, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator: continue
            default: scalars.append(scalar)
            }
        }
        var text = String(scalars)
        while text.contains("-->") { text = text.replacingOccurrences(of: "-->", with: "") }
        return TextRules.trimmed(TextRules.prefix(TextRules.trimmed(text), scalars: 64))
    }

    /// Part of what the search index depends on.
    var fingerprint: String { names.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\n") }

    /// The desktop's hash of the names: over `{"Speaker 1": "Sara"}` with sorted keys. Empty without names.
    var desktopHash: String {
        guard !names.isEmpty else { return "" }
        func quoted(_ text: String) -> String { String(decoding: JSONValue.string(text).serialized(), as: UTF8.self) }
        let pairs = names.sorted { $0.key < $1.key }.map { "\(quoted($0.key)): \(quoted($0.value))" }
        return "sha256:" + TextRules.sha256Hex(Data("{\(pairs.joined(separator: ", "))}".utf8))
    }

    /// The name the user gave.
    func name(of label: String) -> String? { names[label].flatMap { $0 == label ? nil : $0 } }

    func display(_ speaker: String?) -> String? { speaker.map { names[$0] ?? $0 } }

    func applied(toMarkdown markdown: String) -> String {
        guard !names.isEmpty else { return markdown }
        return Self.lineLabel.replacing(in: markdown) { groups in
            guard let speaker = groups[2], let name = names[speaker] else { return groups[0] ?? "" }
            let escaped = Self.markup.replacing(in: name) { "\\" + ($0[0] ?? "") }
            return "\(groups[1] ?? "")**\(escaped):**"
        }
    }
}

/// Text forms of a transcript, by the rules of the desktop's exporters.
enum TranscriptExport {
    private static let heading = TextPattern(#"^#{1,6}\s+(.*)$"#)
    private static let timed = TextPattern(
        #"^(?:\*\*)?\[([0-9]{1,2}:[0-9]{2}(?::[0-9]{2})?(?:\s*-\s*[0-9]{1,2}:[0-9]{2}(?::[0-9]{2})?)?)\](?:\*\*)?\s*(.*)$"#
    )
    private static let labelled = TextPattern(#"^\*\*([^*]+):\*\*\s*(.*)$"#)
    private static let bold = TextPattern(#"\*\*([^*]+)\*\*"#)
    private static let speakerLabel = TextPattern(#"^(\s*(?:(?:\*\*)?\[[^\n]+?\](?:\*\*)?\s*)?\*\*)([^*\n]+)(:\*\*)"#)
    private static let escapedMark = TextPattern(#"\\([\\`_{}\[\]<>!#~|])"#)
    private static let blankLines = TextPattern(#"\n{3,}"#)

    static func plainText(_ markdown: String) -> String {
        func unbold(_ text: String) -> String { bold.replacing(in: text) { $0[1] ?? "" } }
        var output: [String] = []
        for source in TextRules.lines(TextRules.normalizedNewlines(markdown)) {
            let raw = speakerLabel.replacing(in: source) { groups in
                (groups[1] ?? "") + escapedMark.replacing(in: groups[2] ?? "") { $0[1] ?? "" } + (groups[3] ?? "")
            }
            let line = TextRules.trimmed(raw)
            if ["---", "***", "___"].contains(line) { continue }
            if let groups = heading.firstMatch(in: line) {
                output.append(TextRules.trimmed(groups[1] ?? ""))
            } else if let groups = timed.firstMatch(in: line) {
                let rest = TextRules.trimmed(unbold(groups[2] ?? ""))
                output.append(rest.isEmpty ? "[\(groups[1] ?? "")]" : "[\(groups[1] ?? "")] \(rest)")
            } else if let groups = labelled.firstMatch(in: line) {
                let label = TextRules.trimmed(groups[1] ?? "")
                let value = TextRules.trimmed(unbold(groups[2] ?? ""))
                output.append(value.isEmpty ? "\(label):" : "\(label): \(value)")
            } else {
                output.append(TextRules.trimmed(raw).isEmpty ? "" : trimmedEnd(unbold(raw)))
            }
        }
        return TextRules.trimmed(blankLines.replacing(in: output.joined(separator: "\n")) { _ in "\n\n" }) + "\n"
    }

    private static func trimmedEnd(_ text: String) -> String {
        var view = Substring(text).unicodeScalars
        while let last = view.last, TextRules.isSpace(last) { view.removeLast() }
        return String(view)
    }

    static func srt(_ cues: [CaptionCue], names: SpeakerNames) -> String {
        subtitleCues(cues, names).enumerated().map { index, cue in
            "\(index + 1)\n\(stamp(cue.startMs, ",")) --> \(stamp(cue.endMs, ","))\n\(body(cue))"
        }.joined(separator: "\n\n") + "\n"
    }

    static func vtt(_ cues: [CaptionCue], names: SpeakerNames) -> String {
        "WEBVTT\n\n" + subtitleCues(cues, names).map { cue in
            "\(stamp(cue.startMs, ".")) --> \(stamp(cue.endMs, "."))\n\(escaped(body(cue)))"
        }.joined(separator: "\n\n") + "\n"
    }

    /// The mark between two times, with all dashes before it: taking out only `-->`
    /// would make a new one of `--->`.
    private static let arrow = TextPattern("--+>")

    private static func subtitleCues(_ cues: [CaptionCue], _ names: SpeakerNames) -> [CaptionCue] {
        CaptionCueBuilder.monotonic(cues.compactMap { cue in
            var clean = cue
            clean.text = TextRules.collapsed(arrow.replacing(in: cue.text) { _ in "->" })
            clean.speaker = names.display(cue.speaker).map(TextRules.collapsed).flatMap { $0.isEmpty ? nil : $0 }
            return clean.text.isEmpty ? nil : clean
        })
    }

    private static func body(_ cue: CaptionCue) -> String {
        cue.speaker.map { "\($0): \(cue.text)" } ?? cue.text
    }

    /// In WebVTT these three begin a tag or a character reference. SRT has no such rule.
    /// Literally, so that one with an accent on it is found too.
    private static func escaped(_ text: String) -> String {
        [("&", "&amp;"), ("<", "&lt;"), (">", "&gt;")].reduce(text) {
            $0.replacingOccurrences(of: $1.0, with: $1.1, options: .literal)
        }
    }

    private static func stamp(_ milliseconds: Int, _ separator: String) -> String {
        func pad(_ value: Int, _ width: Int) -> String {
            let text = String(value)
            return String(repeating: "0", count: max(0, width - text.count)) + text
        }
        return "\(pad(milliseconds / 3_600_000, 2)):\(pad(milliseconds / 60_000 % 60, 2)):\(pad(milliseconds / 1000 % 60, 2))"
            + separator + pad(milliseconds % 1000, 3)
    }

    private static let unsafe = TextPattern(#"[<>:"/\\|?*\x{00}-\x{1F}\x{7F}-\x{9F}\x{2028}\x{2029}]"#)
    private static let knownExtension = TextPattern(#"\.(?:md|markdown|txt|json|srt|vtt)$"#, options: .caseInsensitive)
    private static let reserved = TextPattern(#"^(?:con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\..*)?$"#, options: .caseInsensitive)

    /// A file name, without extension, that is safe on every system the file may
    /// travel to and never hidden.
    ///
    /// - Parameter detail: stands in brackets after the title, also after a long one.
    static func fileBaseName(title: String, detail: String? = nil) -> String {
        func trimDots(_ text: String) -> String {
            var view = Substring(text)
            while let last = view.last, last == "." || last == " " { view.removeLast() }
            while let first = view.first, first == "." || first == " " { view.removeFirst() }
            return String(view)
        }
        var name = trimDots(TextRules.prefix(TextRules.collapsed(unsafe.replacing(in: title) { _ in " " }), scalars: 120))
        name = trimDots(knownExtension.replacing(in: name) { _ in "" })
        let suffix = detail.map { " (\(TextRules.prefix(TextRules.collapsed(unsafe.replacing(in: $0) { _ in " " }), scalars: 40)))" } ?? ""
        // A file name holds 255 bytes; this leaves room for a number and the extension.
        while !name.isEmpty, name.utf8.count + suffix.utf8.count > 200 { name.removeLast() }
        name = trimDots(name)
        if name.isEmpty { return "transcript" + suffix }
        return (reserved.matches(name) ? "file \(name)" : name) + suffix
    }
}
