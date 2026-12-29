import AVCore
import Foundation

/// The desktop's summary files: `{"summary": …, "metadata": …, "runStats": …}` and the
/// Markdown beside it.
///
/// Every format of the desktop can be read: a part is a list of objects, and in each the
/// first text is the entry and the second one goes on about it. Written is only its General
/// format (`other`). `metadata.mobile` is a key of this app; the desktop keeps the file as it is.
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
    static let template = "other"
    static let templateVersion = "tag-templates-v1"
    static let profile = "balanced"

    private static let ownerKeys: Set = ["owner"]
    private static let noteKeys: Set = ["speaker", "party", "theme", "kind"]

    // MARK: Reading

    struct Contents {
        var text: SummaryText
        var metadata: JSONObject
    }

    static func read(_ data: Data) -> Contents? {
        guard let file = (try? JSONValue.parse(data))?.value.objectValue, let summary = file["summary"]?.objectValue else { return nil }
        let overview = TextRules.collapsed(summary["summary"]?.stringValue ?? "")
        guard !overview.isEmpty else { return nil }
        let sections = summary.entries.compactMap { entry -> SummarySection? in
            let items = (entry.value.arrayValue ?? []).compactMap { $0.objectValue.flatMap(item) }
            return items.isEmpty ? nil : SummarySection(key: entry.key, items: items)
        }
        return Contents(text: SummaryText(overview: overview, sections: sections), metadata: file["metadata"]?.objectValue ?? JSONObject())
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
            case _ where ownerKeys.contains(entry.key): result.owner = said(entry.value)
            case _ where noteKeys.contains(entry.key): result.note = said(entry.value)
            default: if let text = said(entry.value) { words.append(text) }
            }
        }
        guard let first = words.first else { return nil }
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
                    times: item.times.map(TextRules.seconds)
                )
            }
            return items.isEmpty ? nil : SummarySection(key: section.key, items: items)
        })
    }

    private static let sections = [SummarySection.keyPoints, SummarySection.outcomes, SummarySection.nextSteps, SummarySection.openQuestions]

    /// - Parameter text: already cleaned with `clean(_:)`.
    static func json(_ text: SummaryText, metadata: JSONObject, facts: SummaryRunFacts) -> JSONObject {
        var summary = JSONObject([("summary", .string(text.overview)), ("template", .string(template))])
        for key in sections {
            let items = text.sections.first { $0.key == key }?.items ?? []
            summary[key] = .array(items.map { .object(object($0, in: key)) })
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

    private static func object(_ item: SummaryItem, in key: String) -> JSONObject {
        let time = item.times.first.map { formatTranscriptTimestamp($0) }
        switch key {
        case SummarySection.keyPoints:
            return JSONObject([
                ("title", .string(item.title ?? item.text)), ("summary", .string(item.text)),
                ("timestamps", .array(item.times.map { .string(formatTranscriptTimestamp($0)) })),
            ])
        case SummarySection.nextSteps:
            return JSONObject([
                ("step", .string(item.text)), ("owner", .string(item.owner ?? "Unknown")), ("due", .optional(item.due)),
                ("timestamp", .optional(time)),
            ])
        default:
            let name = key == SummarySection.outcomes ? "takeaway" : "question"
            return JSONObject([(name, .string(item.text)), ("timestamp", .optional(time))])
        }
    }

    /// The desktop shows and exports this text. Its headings are in the language of the summary.
    static func markdown(
        _ text: SummaryText, language: String, model: String, madeAt: String, deviceName: String, missing: [SummaryRange]
    ) -> String {
        let items = text.sections.flatMap(\.items)
        let labels = SummaryLabels(language: language, prose: ([text.overview] + items.map(\.text)).joined(separator: "\n"))
        var lines = ["# \(labels.title)", "", text.overview, "", "---", "", "**\(labels.model):** \(model)", "**\(labels.generated):** \(madeAt)"]
        // The desktop has no words for these three, so they stay English.
        lines.append("**Device:** \(deviceName)")
        lines.append("**Note:** Details may be wrong. Check the recording.")
        if !missing.isEmpty {
            lines.append("**Not summarized:** " + missing.map {
                "\(formatTranscriptTimestamp($0.start)) - \(formatTranscriptTimestamp($0.end))"
            }.joined(separator: ", "))
        }
        lines.append("")
        for section in text.sections {
            lines += ["## \(labels.section(section.key))", ""]
            for item in section.items {
                var facts = [item.owner.map { "\(labels.owner): \($0)" }, item.due.map { "\(labels.due): \($0)" }, item.note].compactMap(\.self)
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
