import AVCore
import Foundation

/// The desktop's summary files: `{"summary": …, "metadata": …, "runStats": …}` and the
/// Markdown beside it.
///
/// `SummaryFormat` has the parts and the names of their entries. A part that no format has can be read too:
/// it is a list of objects, and in each the first text is the entry and the second one goes on about it.
/// `metadata.mobile` is a key of this app; the desktop keeps the file as it is.
enum SummaryFile {
    /// Many times what a summary takes. A larger file is not read.
    static let largest: Int64 = 2_000_000
    private static let appleModelID = "apple-system-language-model"
    /// Before the name of a downloaded model. The desktop has the same models under their own
    /// names, and its summaries must not be taken for ones of this app.
    private static let ownPrefix = "mobile-"

    /// What `modelId` says for a summary this app makes.
    static func modelID(_ downloaded: ModelID?) -> String { downloaded.map { ownPrefix + $0.rawValue } ?? appleModelID }
    static func isMadeHere(modelID: String?) -> Bool { modelID == appleModelID || modelID?.hasPrefix(ownPrefix) == true }
    /// Who wrote a summary of this app. `nil` for any other.
    static func writer(modelID: String?) -> SummaryWriter? {
        guard let modelID, isMadeHere(modelID: modelID) else { return nil }
        return modelID == appleModelID ? .apple : .downloaded(ModelID(rawValue: String(modelID.dropFirst(ownPrefix.count))))
    }
    static let profile = "balanced"

    private static let noteKeys = Set(SummaryFormat.Fact.allCases.map(\.rawValue)).subtracting(["owner", "due"])

    // MARK: Reading

    struct Contents {
        var text: SummaryText
        var metadata: JSONObject
        /// `nil` when the file names none, or one this app does not know.
        var format: SummaryFormat?
    }

    static func read(_ data: Data) -> Contents? {
        guard let file = (try? JSONValue.parse(data))?.value.objectValue, let summary = file["summary"]?.objectValue else { return nil }
        let overview = TextRules.collapsed(summary["summary"]?.stringValue ?? "")
        guard !overview.isEmpty else { return nil }
        let metadata = file["metadata"]?.objectValue ?? JSONObject()
        let named = (metadata["template"] ?? summary["template"])?.stringValue
        let format = named.flatMap(SummaryFormat.init(rawValue:))
        let sections = summary.entries.compactMap { entry -> SummarySection? in
            // A format this app does not know can have other names in a part of the same key.
            let part = named != nil && format == nil ? nil : part(entry.key, of: format)
            let items = (entry.value.arrayValue ?? []).compactMap { value in
                value.objectValue.flatMap { object in part.flatMap { item(object, in: $0) } ?? item(object) }
            }
            return items.isEmpty ? nil : SummarySection(key: entry.key, items: items)
        }
        return Contents(text: SummaryText(overview: overview, sections: sections), metadata: metadata, format: format)
    }

    /// Also when the file does not name its format: the names in a part of one key are the same in all of them.
    private static func part(_ key: String, of format: SummaryFormat?) -> SummaryFormat.Part? {
        format?.part(key) ?? SummaryFormat.allCases.lazy.compactMap { $0.part(key) }.first
    }

    /// Other names under which the desktop takes the words of an entry (`_field` in its `templates.py`).
    private static func names(of part: SummaryFormat.Part) -> [String] {
        let others: [String] = switch part.text.name {
        case "statement": ["goal", "problem"]
        case "step": ["task", "action"]
        case "task": ["action", "step"]
        case "title" where part.key == "topics": ["topic"]
        default: []
        }
        return [part.text.name] + others + ["title", "point"]
    }

    /// `nil` when none of the names is there.
    private static func item(_ object: JSONObject, in part: SummaryFormat.Part) -> SummaryItem? {
        let words = names(of: part).lazy.compactMap { object[$0].flatMap(said) }.first
        let detail = part.detail.flatMap { object[$0.name] }.flatMap(said)
        guard let text = detail ?? words else { return nil }
        // A name can be a fact in one part and the words of another.
        var facts = JSONObject(object.entries.filter { $0.key != part.text.name && $0.key != part.detail?.name }.map { ($0.key, $0.value) })
        facts["text"] = .string(text)
        var result = item(facts) ?? SummaryItem(text: text)
        (result.title, result.text) = (words == text ? nil : words, text)
        return result
    }

    private static func item(_ object: JSONObject) -> SummaryItem? {
        var words: [String] = []
        var result = SummaryItem(text: "")
        for entry in object.entries {
            switch entry.key {
            case "timestamp", "timestamps":
                let values = entry.value.arrayValue?.compactMap(\.stringValue) ?? [entry.value.stringValue].compactMap(\.self)
                result.times += values.compactMap(TextRules.timestampSeconds).map(TextRules.seconds)
            case "due": result.due = said(entry.value)
            case "owner": result.owner = said(entry.value)
            case _ where noteKeys.contains(entry.key): result.note = said(entry.value)
            default: if let text = said(entry.value) { words.append(text) }
            }
        }
        guard let first = words.first ?? result.note else { return nil }
        if words.isEmpty { result.note = nil }
        if words.count > 1, words[1] != first {
            result.title = first
            result.text = words[1]
        } else {
            result.text = first
        }
        return result
    }

    /// `nil` also for the desktop's words for "nobody said".
    private static func said(_ value: JSONValue) -> String? {
        let text = TextRules.collapsed(value.stringValue ?? "")
        return text.isEmpty || ["unknown", "null", "none"].contains(text.lowercased()) ? nil : text
    }

    static func device(_ metadata: JSONObject) -> SummaryDevice? {
        guard let device = metadata["mobile"]?.objectValue?["device"]?.objectValue else { return nil }
        func text(_ key: String) -> String { device[key]?.stringValue ?? "" }
        return SummaryDevice(model: text("model"), name: text("name"), osVersion: text("osVersion"), appVersion: text("appVersion"))
    }

    static func missing(_ metadata: JSONObject) -> [SummaryRange] {
        (metadata["mobile"]?.objectValue?["missing"]?.arrayValue ?? []).compactMap { value in
            guard let range = value.objectValue, let start = range["start"]?.doubleValue, let end = range["end"]?.doubleValue else { return nil }
            return SummaryRange(start: TextRules.seconds(start), end: TextRules.seconds(end))
        }
    }

    // MARK: Writing

    /// One line, without the empty ends a model can leave.
    static func clean(_ text: SummaryText) -> SummaryText {
        func line(_ text: String?) -> String? {
            let line = TextRules.collapsed(text ?? "")
            return line.isEmpty ? nil : line
        }
        return SummaryText(overview: line(text.overview) ?? "", sections: text.sections.compactMap { section in
            let items = section.items.compactMap { item -> SummaryItem? in
                guard let words = line(item.text) else { return nil }
                return SummaryItem(
                    title: line(item.title), text: words, owner: line(item.owner), due: line(item.due),
                    note: line(item.note), times: item.times.map(TextRules.seconds)
                )
            }
            return items.isEmpty ? nil : SummarySection(key: section.key, items: items)
        })
    }

    /// - Parameter text: already cleaned with `clean(_:)`.
    static func json(_ text: SummaryText, format: SummaryFormat, metadata: JSONObject, facts: SummaryRunFacts) -> JSONObject {
        var summary = JSONObject([("summary", .string(text.overview)), ("template", .string(format.rawValue))])
        for part in format.parts {
            let items = text.sections.first { $0.key == part.key }?.items ?? []
            summary[part.key] = .array(items.map { .object(object($0, in: part)) })
        }
        var stats = JSONObject([("version", .int(1))])
        // The desktop's limits.
        if let tokens = facts.contextTokens, (1...1_000_000).contains(tokens) { stats["contextTokens"] = .int(tokens) }
        stats["durationMs"] = .int(Int((min(max(0, facts.seconds), 604_800) * 1000).rounded()))
        stats["chunks"] = .int(facts.pieces)
        stats["merges"] = .int(facts.merges)
        stats["splits"] = .int(facts.splits)
        stats["retries"] = .int(facts.retries)
        stats["promptCount"] = .int(facts.pieces + facts.merges + facts.splits + facts.retries)
        return JSONObject([("summary", .object(summary)), ("metadata", .object(metadata)), ("runStats", .object(stats))])
    }

    private static func object(_ item: SummaryItem, in part: SummaryFormat.Part) -> JSONObject {
        var object = JSONObject([(part.text.name, .string(part.detail == nil ? item.text : item.title ?? item.text))])
        if let detail = part.detail { object[detail.name] = .string(item.text) }
        for fact in part.facts {
            object[fact.rawValue] = switch fact {
            case .owner: .string(item.owner ?? "Unknown")
            case .due: .optional(item.due)
            case .speaker, .party, .theme, .kind: .string(item.note ?? "Unknown")
            }
        }
        let times = item.times.map { formatTranscriptTimestamp($0) }
        if part.hasSeveralTimes {
            object["timestamps"] = .array(times.map(JSONValue.string))
        } else {
            object["timestamp"] = .optional(times.first)
        }
        return object
    }

    /// The desktop shows and exports this text. Its headings are in the language of the summary.
    static func markdown(
        _ text: SummaryText, format: SummaryFormat?, tag: String?, language: String, model: String, madeAt: String, deviceName: String, missing: [SummaryRange]
    ) -> String {
        let items = text.sections.flatMap(\.items)
        let labels = SummaryLabels(language: language, prose: ([text.overview] + items.map(\.text)).joined(separator: "\n"))
        var lines = ["# \(labels.title)", "", text.overview, "", "---", ""]
        if let tag { lines.append("**\(labels.tag):** \(labels.tag(tag))") }
        // The desktop names the format only when it is not the one that goes with the tag.
        if let format, format.rawValue != tag ?? SummaryFormat.other.rawValue { lines.append("**\(labels.format):** \(labels.tag(format.rawValue))") }
        lines += ["**\(labels.model):** \(model)", "**\(labels.generated):** \(madeAt)"]
        // The desktop has no words for these three, so they stay English.
        lines.append("**Device:** \(deviceName)")
        lines.append("**Note:** Details may be wrong. Check the recording.")
        if !missing.isEmpty {
            lines.append("**Not summarized:** " + missing.map {
                "\(formatTranscriptTimestamp($0.start)) - \(formatTranscriptTimestamp($0.end))"
            }.joined(separator: ", "))
        }
        lines.append("")
        // The parts of the format in its order, then what else a file had in it.
        let keys = (format?.parts ?? []).map(\.key)
        let sections = keys.map { key in text.sections.first { $0.key == key } ?? SummarySection(key: key, items: []) }
            + text.sections.filter { !keys.contains($0.key) }
        for section in sections where !section.items.isEmpty || format?.showsEmptyParts == true {
            lines += ["## \(labels.section(section.key))", ""]
            if section.items.isEmpty { lines.append(labels.empty) }
            let note = part(section.key, of: format)?.facts.first { $0 != .owner && $0 != .due }
            for item in section.items {
                var facts = [
                    item.owner.map { "\(labels.owner): \($0)" }, item.due.map { "\(labels.due): \($0)" },
                    item.note.map { words in note.map { "\(labels.fact($0)): \(words)" } ?? words },
                ].compactMap(\.self)
                if !item.times.isEmpty {
                    let label = item.times.count == 1 ? labels.timestamp : labels.timestamps
                    facts.append("\(label): " + item.times.map { formatTranscriptTimestamp($0) }.joined(separator: ", "))
                }
                let words = [item.title, item.text].compactMap(\.self).joined(separator: ": ")
                lines.append("- \(words)" + (facts.isEmpty ? "" : " (\(facts.joined(separator: "; ")))"))
            }
            lines.append("")
        }
        return TextRules.trimmed(lines.joined(separator: "\n")) + "\n"
    }
}
