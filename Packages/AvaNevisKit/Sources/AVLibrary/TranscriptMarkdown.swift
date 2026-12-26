import AVCore
import Foundation

/// The desktop's transcript Markdown: writing it, reading it back, and telling
/// it apart from the note that stands beside a recording without a transcript.
enum TranscriptMarkdown {
    struct Line: Hashable {
        /// `nil` for text without a time.
        var start: TimeInterval?
        var end: TimeInterval?
        var speaker: String?
        var text: String
    }

    // MARK: Writing

    /// - Parameter segments: already cleaned with `writable(_:)`.
    static func build(
        audioFileName: String,
        datedAt stamp: String,
        duration: TimeInterval,
        languageLabel: String,
        engineLabel: String,
        segments: [TranscriptSegment]
    ) -> String {
        var lines = [
            "# Audio Transcript",
            "",
            "**File:** \(audioFileName)",
            "**Date:** \(stamp)",
            "**Duration:** \(DesktopNaming.headerDuration(duration))",
            "**Language:** \(languageLabel)",
        ]
        let engine = TextRules.collapsed(engineLabel)
        if !engine.isEmpty { lines.append("**Transcribed with:** \(engine)") }
        lines += ["", "---", "", "## Transcript", ""]
        return lines.joined(separator: "\n") + "\n" + (segments.isEmpty ? "\(Transcript.noSpeechNotice)\n" : body(segments))
    }

    /// The spoken lines, each with an empty line after it.
    private static func body(_ segments: [TranscriptSegment]) -> String {
        var lines: [String] = []
        let withSpeakers = segments.contains { $0.speaker != nil }
        for segment in segments {
            let range = "**[\(formatTranscriptTimestamp(segment.start)) - \(formatTranscriptTimestamp(segment.end))]**"
            if withSpeakers {
                lines.append(range + (segment.speaker.map { " **\($0):**" } ?? ""))
            } else {
                lines.append(range + "  ")
            }
            lines += [segment.text, ""]
        }
        return lines.joined(separator: "\n")
    }

    /// The same transcript with other lines: what stands above them stays as it is. `nil` when
    /// anything but spoken lines with times would be lost.
    static func replacingLines(of markdown: String, with segments: [TranscriptSegment]) -> String? {
        let text = TextRules.normalizedNewlines(markdown)
        let head = header.firstMatch(in: text)?[0] ?? ""
        // The desktop writes "Unknown" where nobody could be told. That is no word anybody said.
        let old = TextRules.lines(String(decoding: text.utf8.dropFirst(head.utf8.count), as: UTF8.self))
            .map { unknownSpeaker.firstMatch(in: $0).map { ($0[1] ?? "") + ($0[2] ?? "") } ?? String($0) }.joined(separator: "\n")
        let lines = parse(markdown)
        guard !lines.isEmpty, lines.allSatisfy({ $0.start != nil && $0.end != nil }) else { return nil }
        let rebuilt = body(Self.segments(markdown))
        guard SpeakerLabelling.letters(old) == SpeakerLabelling.letters(rebuilt) else { return nil }
        return head + (head.isEmpty ? "" : "\n") + body(segments)
    }

    /// Segments as they can be written: one line of text each, no empty ones,
    /// finite times, and speaker labels without the marks that end a label.
    static func writable(_ segments: [TranscriptSegment]) -> [TranscriptSegment] {
        segments.compactMap { segment in
            var clean = segment
            clean.text = TextRules.collapsed(segment.text)
            guard !clean.text.isEmpty else { return nil }
            clean.start = TextRules.seconds(segment.start)
            clean.end = max(clean.start, TextRules.seconds(segment.end))
            let speaker = TextRules.collapsed(String((segment.speaker ?? "").filter { $0 != "*" && $0 != ":" }))
            clean.speaker = speaker.isEmpty ? nil : TextRules.prefix(speaker, scalars: 64)
            return clean
        }
    }

    private static let languageNames: [String: String] = [
        "ar": "Arabic", "bg": "Bulgarian", "cs": "Czech", "da": "Danish", "de": "German", "el": "Greek",
        "en": "English", "es": "Spanish", "et": "Estonian", "fa": "Persian (Farsi)", "fi": "Finnish",
        "fil": "Filipino", "fr": "French", "hi": "Hindi", "hr": "Croatian", "hu": "Hungarian",
        "id": "Indonesian", "it": "Italian", "ja": "Japanese", "ko": "Korean", "lt": "Lithuanian",
        "lv": "Latvian", "mk": "Macedonian", "ms": "Malay", "mt": "Maltese", "nl": "Dutch", "pl": "Polish",
        "pt": "Portuguese", "ro": "Romanian", "ru": "Russian", "sk": "Slovak", "sl": "Slovenian",
        "sv": "Swedish", "th": "Thai", "tr": "Turkish", "uk": "Ukrainian", "vi": "Vietnamese",
        "yue": "Cantonese", "zh": "Chinese",
    ]

    /// The desktop's language code: only the primary part (`de-CH` is `de`).
    /// `nil` when no language was identified.
    static func primaryLanguage(_ code: String?) -> String? {
        let primary = (code ?? "").lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? ""
        let isCode = (2...8).contains(primary.utf8.count) && primary.utf8.allSatisfy { (0x61...0x7A).contains($0) }
        return isCode && !["auto", "und", "unknown", "none"].contains(primary) ? primary : nil
    }

    static func languageLabel(_ code: String?) -> String {
        guard let primary = primaryLanguage(code) else { return "Auto-detected" }
        return languageNames[primary] ?? primary.uppercased()
    }

    // MARK: Reading

    private static let header = TextPattern(
        #"^\s*# [^\n]*\n(?:[ \t]*\n|---[ \t]*\n|\*\*(?:File|Date|Duration|Language|Transcribed with):\*\*[^\n]*\n)*## Transcript[ \t]*(?:\n|$)"#
    )
    private static let clock = "[0-9]{1,2}:[0-9]{2}(?::[0-9]{2})?"
    private static let timed = TextPattern(#"^(?:\*\*)?\[(\#(clock))\s+-\s+(\#(clock))\](?:\*\*)?\s*(.*)$"#)
    /// The form of early releases: `**[00:06] SPEAKER_01:** text`.
    private static let startOnly = TextPattern(#"^\*\*\[(\#(clock))\]\s+([^*\n:]{1,64}):\*\*\s*(.*)$"#)
    private static let boldSpeaker = TextPattern(#"^\*\*([^*\n:]{1,64}):\*\*\s*(.*)$"#)
    private static let unknownSpeaker = TextPattern(
        #"^(\s*(?:(?:\*\*)?\[\#(clock)\s+-\s+\#(clock)\](?:\*\*)?\s*)?)\*\*Unknown:\*\*(.*)$"#, options: .caseInsensitive
    )
    private static let plainSpeaker = TextPattern(#"^(Speaker\s+[0-9]+|Unknown):\s*(.*)$"#, options: .caseInsensitive)
    private static let heading = TextPattern(#"^#{1,6}(?:\s|$)"#)

    /// The value of a header line such as `Duration`, or `nil`.
    static func headerValue(_ name: String, in markdown: String) -> String? {
        guard let top = header.firstMatch(in: TextRules.normalizedNewlines(markdown))?[0] else { return nil }
        let mark = "**\(name):**"
        return TextRules.lines(top).first { $0.hasPrefix(mark) }.map { TextRules.trimmed(String($0.dropFirst(mark.count))) }
    }

    /// The spoken lines. The header and the "no speech" notice are not speech.
    static func parse(_ markdown: String) -> [Line] {
        var body = TextRules.normalizedNewlines(markdown)
        if let top = header.firstMatch(in: body)?[0] {
            body = String(decoding: body.utf8.dropFirst(top.utf8.count), as: UTF8.self)
            if TextRules.trimmed(body) == Transcript.noSpeechNotice { return [] }
        }
        let lines = TextRules.lines(body).map(TextRules.trimmed)
        var result: [Line] = []
        var index = 0
        while index < lines.count {
            let line = lines[index]
            if let groups = timed.firstMatch(in: line) {
                var (speaker, text) = splitSpeaker(TextRules.collapsed(groups[3] ?? ""))
                if text.isEmpty, let next = bodyLine(after: index, in: lines) {
                    if speaker == nil {
                        (speaker, text) = splitSpeaker(TextRules.collapsed(lines[next]))
                    } else {
                        text = TextRules.collapsed(lines[next])
                    }
                    index = next
                }
                if !text.isEmpty {
                    result.append(Line(
                        start: TextRules.timestampSeconds(groups[1] ?? ""),
                        end: TextRules.timestampSeconds(groups[2] ?? ""),
                        speaker: speaker, text: text
                    ))
                }
                index += 1
            } else if let groups = startOnly.firstMatch(in: line) {
                let text = TextRules.collapsed(groups[3] ?? "")
                if !text.isEmpty {
                    result.append(Line(start: TextRules.timestampSeconds(groups[1] ?? ""), end: nil, speaker: known(groups[2]), text: text))
                }
                index += 1
            } else if line.isEmpty || isStructure(line) {
                index += 1
            } else {
                let labelled = boldSpeaker.firstMatch(in: line)
                var parts = [labelled.map { $0[2] ?? "" } ?? line]
                index += 1
                while index < lines.count, !lines[index].isEmpty, !isStructure(lines[index]), !isMarker(lines[index]) {
                    parts.append(lines[index])
                    index += 1
                }
                let text = TextRules.collapsed(parts.joined(separator: " "))
                if !text.isEmpty { result.append(Line(start: nil, end: nil, speaker: known(labelled?[1]), text: text)) }
            }
        }
        return result
    }

    /// The spoken lines as segments. Times are whole seconds; a line without
    /// times starts where the line before it ended.
    static func segments(_ markdown: String) -> [TranscriptSegment] {
        let lines = parse(markdown)
        var clock: TimeInterval = 0
        return lines.enumerated().map { index, line in
            let start = line.start ?? clock
            let next = index + 1 < lines.count ? lines[index + 1].start : nil
            let end = max(start, line.end ?? (line.start == nil ? start : next ?? start))
            clock = end
            return TranscriptSegment(start: start, end: end, text: line.text, speaker: line.speaker)
        }
    }

    private static func known(_ speaker: String?) -> String? {
        let clean = TextRules.collapsed(speaker ?? "")
        return clean.isEmpty || clean.lowercased() == "unknown" ? nil : clean
    }

    private static func splitSpeaker(_ text: String) -> (String?, String) {
        guard let groups = boldSpeaker.firstMatch(in: text) ?? plainSpeaker.firstMatch(in: text) else { return (nil, text) }
        return (known(groups[1]), TextRules.collapsed(groups[2] ?? ""))
    }

    private static func isStructure(_ line: String) -> Bool {
        heading.matches(line) || ["---", "***", "___"].contains(line)
    }

    private static func isMarker(_ line: String) -> Bool {
        timed.matches(line) || startOnly.matches(line) || boldSpeaker.matches(line)
    }

    /// The line with the words that belong to a time line without any. The text
    /// stands directly below it, so there even a line like `---` is speech.
    private static func bodyLine(after index: Int, in lines: [String]) -> Int? {
        guard let next = lines[(index + 1)...].firstIndex(where: { !$0.isEmpty }) else { return nil }
        if timed.matches(lines[next]) || startOnly.matches(lines[next]) { return nil }
        if next > index + 1, isStructure(lines[next]) || boldSpeaker.matches(lines[next]) { return nil }
        return next
    }

    // MARK: The note beside a recording without a transcript

    enum Note { case waiting, audioOnly }

    /// The text the desktop app saves after Stop. Its scan recognises the whole
    /// text, so nothing may be added to it.
    static func note(audioFileName: String, stamp: String, duration: TimeInterval, audioOnly: Bool) -> String {
        [
            "# Recording Awaiting Transcription",
            "",
            "**File:** \(audioFileName)",
            "**Date:** \(stamp)",
            "**Duration:** \(DesktopNaming.noteDuration(duration))",
            "**Status:** \(audioOnly ? "Saved without a transcript" : "Transcription pending")",
            "",
            "The recording was saved successfully, but a transcript is not available yet.",
            audioOnly
                ? "You can transcribe it from AvaNevis History."
                : "Use Retry transcription in AvaNevis History to generate a transcript.",
            "",
        ].joined(separator: "\n")
    }

    private static let awaitingNote = TextPattern(
        #"# Recording Awaiting Transcription\n\n(?:\*\*(?:File|Date|Duration):\*\* [^\n]*\n)+\*\*Status:\*\* ([^\n]+)\n\n"#
            + #"The recording was saved successfully, but a transcript is not available yet\.\n"#
            + #"(?:Use Retry transcription in|You can transcribe it from) AvaNevis[^\n]*\n(?:\n\*\*Last error:\*\* [^\n]*\n)?"#
    )
    private static let recoveredNote = TextPattern(
        #"# Recording (?:Saved Before Quit|Ended Early|Recovered After Unexpected Exit)\n\n\*\*Date:\*\* [^\n]*\n\*\*Duration:\*\* [^\n]*\n\n"#
            + #"(?:Transcription was not completed because the app quit|Desktop audio was lost, so the recording ended early"#
            + #"|The recorder exited unexpectedly, but the audio file was recovered)[^\n]*\n"#
            + #"Open (?:AvaNevis again|History) [^\n]*\n"#
    )

    /// Which note this is, or `nil` for a real transcript. A note with anything
    /// added to it counts as a transcript, as on desktop.
    static func note(in text: String) -> Note? {
        let text = TextRules.normalizedNewlines(text)
        if let groups = awaitingNote.wholeMatch(in: text) {
            return groups[1] == "Saved without a transcript" ? .audioOnly : .waiting
        }
        return recoveredNote.wholeMatch(in: text) != nil ? .waiting : nil
    }

    /// What every note begins with: both patterns above, and what `note(audioFileName:…)` writes.
    static let noteStart = Array("# Recording ".utf8)

    /// Whether a text that begins with these bytes is a transcript, however it goes on: it is
    /// not empty, and it cannot be a note. `false` says nothing: then the whole text decides.
    static func isTranscript(startingWith bytes: [UInt8]) -> Bool {
        guard let first = bytes.first, (0x21...0x7E).contains(first) else { return false }
        return !bytes.starts(with: noteStart)
    }

    private static let durationLine = TextPattern(#"\*\*Duration:\*\*\s*([0-9]+(?::[0-9]+){1,2})"#)

    static func duration(in text: String) -> TimeInterval? {
        durationLine.firstMatch(in: text)?[1].flatMap(TextRules.timestampSeconds)
    }
}
