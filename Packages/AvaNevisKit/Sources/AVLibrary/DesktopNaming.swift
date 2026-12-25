import AVCore
import Foundation

/// The desktop's conventions for dates, IDs, titles and file names. Always the
/// Gregorian calendar and ASCII digits, whatever the device is set to.
struct DesktopNaming: Sendable {
    /// The desktop stores local time without a zone.
    var timeZone: @Sendable () -> TimeZone

    private func calendar(_ zone: TimeZone? = nil) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone ?? timeZone()
        return calendar
    }

    private static func padded(_ value: Int, _ width: Int = 2) -> String {
        let text = String(max(0, value))
        return String(repeating: "0", count: max(0, width - text.count)) + text
    }

    private func parts(_ date: Date, _ zone: TimeZone? = nil) -> (day: [String], time: [String], microseconds: Int) {
        // Whole microseconds first, so that a rounding never leaves the fields disagreeing.
        let total = (date.timeIntervalSince1970 * 1_000_000).rounded()
        let seconds = (total / 1_000_000).rounded(.down)
        let parts = calendar(zone).dateComponents(
            [.year, .month, .day, .hour, .minute, .second],
            from: Date(timeIntervalSince1970: seconds)
        )
        return (
            [Self.padded(parts.year ?? 0, 4), Self.padded(parts.month ?? 0), Self.padded(parts.day ?? 0)],
            [Self.padded(parts.hour ?? 0), Self.padded(parts.minute ?? 0), Self.padded(parts.second ?? 0)],
            Int(total - seconds * 1_000_000)
        )
    }

    /// `YYYYMMDD_HHMMSS`.
    func baseID(for date: Date) -> String {
        let parts = parts(date)
        return parts.day.joined() + "_" + parts.time.joined()
    }

    /// `Recording YYYY-MM-DD HH:MM`.
    func defaultTitle(for date: Date) -> String {
        let parts = parts(date)
        return "Recording \(parts.day.joined(separator: "-")) \(parts.time.prefix(2).joined(separator: ":"))"
    }

    /// Python's `datetime.isoformat()`: `YYYY-MM-DDTHH:MM:SS`, with microseconds when there are any.
    func isoLocal(_ date: Date) -> String { iso(date, nil) }

    /// The exact moment, `YYYY-MM-DDTHH:MM:SS[.ffffff]Z`.
    func isoUTC(_ date: Date) -> String { iso(date, .gmt) + "Z" }

    private func iso(_ date: Date, _ zone: TimeZone?) -> String {
        let parts = parts(date, zone)
        let fraction = parts.microseconds > 0 ? "." + Self.padded(parts.microseconds, 6) : ""
        return parts.day.joined(separator: "-") + "T" + parts.time.joined(separator: ":") + fraction
    }

    /// `YYYY-MM-DD HH:MM:SS`, as in the header of a transcript.
    func headerStamp(_ date: Date) -> String {
        let parts = parts(date)
        return parts.day.joined(separator: "-") + " " + parts.time.joined(separator: ":")
    }

    private static let isoPattern = TextPattern(
        #"([0-9]{4})-([0-9]{2})-([0-9]{2})(?:[T ]([0-9]{2}):([0-9]{2})(?::([0-9]{2})(?:[.,]([0-9]{1,9}))?)?)?\s*(Z|z|[+-][0-9]{2}:?[0-9]{2})?"#
    )

    /// Reads a stored date. Without a zone it is local time.
    func parse(_ text: String) -> Date? {
        guard let groups = Self.isoPattern.wholeMatch(in: TextRules.trimmed(text)) else { return nil }
        func number(_ index: Int) -> Int { groups[index].flatMap { Int($0) } ?? 0 }
        var zone: TimeZone?
        if let mark = groups[8] {
            let digits = mark.filter(\.isNumber)
            let offset = digits.count == 4 ? (Int(digits.prefix(2))! * 3600 + Int(digits.suffix(2))! * 60) : 0
            zone = TimeZone(secondsFromGMT: mark.hasPrefix("-") ? -offset : offset)
        }
        guard let whole = date([number(1), number(2), number(3), number(4), number(5), number(6)], zone) else { return nil }
        let fraction = groups[7].flatMap { Double("0." + $0) } ?? 0
        return whole.addingTimeInterval(fraction)
    }

    private func date(_ fields: [Int], _ zone: TimeZone?) -> Date? {
        guard (1...12).contains(fields[1]), (1...31).contains(fields[2]), fields[3] < 24, fields[4] < 60, fields[5] < 60 else { return nil }
        let calendar = calendar(zone)
        let wanted = DateComponents(year: fields[0], month: fields[1], day: fields[2], hour: fields[3], minute: fields[4], second: fields[5])
        guard let date = calendar.date(from: wanted) else { return nil }
        // 31 February would quietly become March.
        guard calendar.component(.day, from: date) == fields[2] || fields[3] == 0 && calendar.component(.month, from: date) == fields[1] else { return nil }
        return date
    }

    private static let idPattern = TextPattern(#"([0-9]{4})([0-9]{2})([0-9]{2})_([0-9]{2})([0-9]{2})([0-9]{2})(?:_[0-9]+)?"#)

    /// The local time inside an ID, with or without a `_N` suffix.
    func date(fromID id: String) -> Date? {
        guard let groups = Self.idPattern.wholeMatch(in: id) else { return nil }
        return date(groups.dropFirst().compactMap { $0.flatMap { Int($0) } }, nil)
    }

    private static let meetingStem = TextPattern(#"meeting_([0-9]{8}_[0-9]{6}(?:_[0-9]+)?)"#)
    private static let recorderStem = TextPattern(#"^recording_([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2})-([0-9]{2})-([0-9]{2})"#)

    static func id(fromStem stem: String) -> String? { meetingStem.wholeMatch(in: stem)?[1] }

    struct ScannedName {
        var id: String
        var title: String
        var date: Date
    }

    /// ID, title and date for an audio file that no recording lists, by the
    /// desktop's scan rules: from the file name, else from the time of the scan.
    func scannedName(stem: String, now: Date) -> ScannedName {
        if let id = Self.id(fromStem: stem) {
            let date = date(fromID: id)
            return ScannedName(id: id, title: date.map(defaultTitle) ?? "Recording \(id)", date: date ?? now)
        }
        if let groups = Self.recorderStem.firstMatch(in: stem) {
            // The desktop's recorder writes UTC into the name. The ID keeps it; date and title are local.
            let fields = groups.dropFirst().compactMap { $0 }
            if let started = date(fields.compactMap { Int($0) }, .gmt) {
                return ScannedName(
                    id: fields[0...2].joined() + "_" + fields[3...5].joined(),
                    title: "Recording \(headerStamp(started))",
                    date: started
                )
            }
        }
        return ScannedName(id: baseID(for: now), title: "Recording \(stem)", date: now)
    }

    /// The record's `duration`: `M:SS`, with no hour part.
    static func durationLabel(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return "\(total / 60):\(padded(total % 60))"
    }

    /// The transcript header's duration, Python's `str(timedelta)`: `H:MM:SS`.
    static func headerDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.isFinite ? seconds : 0))
        let days = total / 86_400
        let clock = "\(total % 86_400 / 3600):\(padded(total % 3600 / 60)):\(padded(total % 60))"
        return days == 0 ? clock : "\(days) day\(days == 1 ? "" : "s"), \(clock)"
    }

    /// The note's duration: `M:SS`, or `H:MM:SS` from one hour.
    static func noteDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.isFinite ? seconds : 0))
        return total >= 3600 ? "\(total / 3600):\(padded(total % 3600 / 60)):\(padded(total % 60))" : durationLabel(seconds)
    }

    static func stem(_ fileName: String) -> String {
        guard let dot = fileName.lastIndex(of: "."), dot != fileName.startIndex else { return fileName }
        return String(fileName[..<dot])
    }

    /// The file name in a stored path. Desktop paths may use either separator.
    /// Files are always looked up by name in this app's own folder: the folder's
    /// path changes with every install, and a desktop path means nothing here.
    static func fileName(inPath path: String) -> String? {
        let name = path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
        return name.isEmpty || name == "." || name == ".." || name.utf8.contains(0) ? nil : name
    }
}

/// The desktop's canonical recording tags.
public enum RecordingTag {
    /// Slug and English label, in the desktop's order.
    public static let all: [(slug: String, label: String)] = [
        ("meeting", "Meeting"), ("appointment", "Appointment"), ("call", "Phone / Support Call"),
        ("interview", "Interview"), ("lecture", "Lecture / Study"), ("podcast", "Podcast"),
        ("video", "Video"), ("voice-note", "Voice Note"), ("brainstorm", "Brainstorm"),
        ("music", "Music"), ("other", "Other"),
    ]

    private static let aliases: [String: String] = [
        "meetings": "meeting", "appointments": "appointment", "consultation": "appointment",
        "calls": "call", "phone / support call": "call", "phone/support call": "call",
        "phone-call": "call", "support-call": "call", "interviews": "interview",
        "lectures": "lecture", "lecture / study": "lecture", "lecture/study": "lecture",
        "study": "lecture", "class": "lecture", "podcasts": "podcast", "videos": "video",
        "voicenote": "voice-note", "voice-memo": "voice-note", "brainstorming": "brainstorm",
        "rehearsal": "music",
    ]

    /// The canonical slug for a slug, label or alias. `nil` when there is none.
    public static func normalized(_ value: String) -> String? {
        let text = TextRules.collapsed(value).lowercased()
        let hyphenated = text.replacingOccurrences(of: "[_ ]+", with: "-", options: .regularExpression)
        for candidate in [text, hyphenated] {
            if let slug = all.first(where: { $0.slug == candidate })?.slug ?? aliases[candidate] { return slug }
        }
        return nil
    }
}

/// `setTag` was given something that is not one of the desktop's tags.
public struct InvalidRecordingTag: Error, Hashable, Sendable {
    public var value: String
}
