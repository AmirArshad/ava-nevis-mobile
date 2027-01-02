import AVCore
import Foundation

/// Summaries in the library: `ai.summary` of the record names the files of the current one,
/// `keptSummaries` those beside it.
///
/// A new summary gets files of its own, like a new transcript, and one metadata write makes
/// it real. Until then the earlier one is untouched; a crash leaves files that no record
/// names, and the note about them (`TranscriptFilesNote`) lets the next start remove them.
extension FileRecordingLibrary: SummaryLibrary {
    public func summaries(for id: RecordingID) async throws -> [RecordingSummary] {
        let row = try row(id)
        let hash = transcriptText(row).map(TextRules.transcriptHash)
        let names = SpeakerNames(record: row).desktopHash
        return Self.storedSummaries(row).map { summary($0, transcriptHash: hash, namesHash: names) }
    }

    public func summarySource(for id: RecordingID) async throws -> SummarySource? {
        let row = try row(id)
        return transcriptText(row).map { source(row, markdown: $0) }
    }

    private func source(_ row: JSONObject, markdown: String) -> SummarySource {
        let transcript = transcript(row, markdown: markdown)
        return SummarySource(
            segments: transcript.segments, language: transcript.language, hash: TextRules.transcriptHash(markdown),
            speakerNamesHash: SpeakerNames(record: row).desktopHash, tag: Self.tag(row)
        )
    }

    /// Of a recording, or the one that a summary was made with.
    private static func tag(_ object: JSONObject) -> String? { object["tag"]?.stringValue.flatMap(RecordingTag.normalized) }

    // MARK: Reading

    /// The current one first, then the others, the last one kept first.
    private static func storedSummaries(_ row: JSONObject) -> [JSONObject] {
        ([currentSummary(row)] + keptSummaries(row).reversed()).compactMap(\.self).filter { !files($0).isEmpty }
    }

    private static func currentSummary(_ row: JSONObject) -> JSONObject? { row["ai"]?.objectValue?["summary"]?.objectValue }

    private static func keptSummaries(_ row: JSONObject) -> [JSONObject] {
        (row[RecordMapping.Key.keptSummaries]?.arrayValue ?? []).compactMap(\.objectValue)
    }

    private static func files(_ stored: JSONObject) -> [String] {
        [("jsonPath", ".json"), ("markdownPath", ".md")].compactMap { key, suffix in
            RecordMapping.fileName(stored, key).flatMap { $0.lowercased().hasSuffix(suffix) && !isLibraryFile($0) ? $0 : nil }
        }
    }

    private static func summaryID(_ stored: JSONObject) -> SummaryID { SummaryID(files(stored).first ?? "") }

    private static func isMadeHere(_ stored: JSONObject) -> Bool { SummaryFile.isMadeHere(modelID: stored["modelId"]?.stringValue) }

    private func contents(_ stored: JSONObject) -> SummaryFile.Contents? {
        Self.files(stored).first { $0.lowercased().hasSuffix(".json") }
            .flatMap { try? folder.contents($0, atMost: SummaryFile.largest) }.flatMap(SummaryFile.read)
    }

    private func summary(_ stored: JSONObject, transcriptHash: String?, namesHash: String) -> RecordingSummary {
        let file = contents(stored)
        func text(_ key: String) -> String? { stored[key]?.stringValue ?? file?.metadata[key]?.stringValue }
        // What the desktop does: without a stored hash nothing is said.
        let madeFrom = text("sourceTranscriptHash")
        var device = file.flatMap { SummaryFile.device($0.metadata) }
        // Its file cannot be read, but it is known to be from this app.
        if device == nil, Self.isMadeHere(stored) { device = SummaryDevice(model: "", name: "", osVersion: "", appVersion: "") }
        return RecordingSummary(
            id: Self.summaryID(stored),
            text: file?.text,
            model: text("model") ?? "",
            device: device,
            madeAt: text("generatedAt").flatMap(naming.parse),
            // Also when a speaker has another name by now: the summary still has the old one.
            isOutdated: madeFrom.map { $0.lowercased() != transcriptHash } ?? false
                // Without a stored hash it knew no names, as on the desktop.
                || (text("speakerNamesHash") ?? "").lowercased() != namesHash,
            missing: file.map { SummaryFile.missing($0.metadata) } ?? [],
            languageIsUnsure: text("languageCheck") == "unsure",
            format: stored["template"]?.stringValue.map(SummaryFormat.init(rawValue:)) ?? file?.format,
            writer: SummaryFile.writer(modelID: text("modelId"))
        )
    }

    // MARK: Saving

    private static func isMade(_ stored: JSONObject, by job: WorkJobID) -> Bool {
        files(stored).contains { $0.hasSuffix(".summary-\(job.rawValue.uuidString.lowercased()).json") }
    }

    public func summaryIsSaved(by job: WorkJobID, for id: RecordingID) async throws -> Bool {
        try Self.storedSummaries(row(id)).contains { Self.isMade($0, by: job) }
    }

    public func saveSummary(_ summary: FinishedSummary, for id: RecordingID, replacing replaced: SummaryID?) async throws {
        try start()
        var rows = try load()
        guard let index = rows.firstIndex(where: { RecordMapping.id($0) == id.rawValue }) else { throw LibraryError.notFound(id) }
        let before = rows[index]
        if Self.storedSummaries(before).contains(where: { Self.isMade($0, by: summary.job) }) { return }
        guard let audioName = RecordMapping.fileName(before, "audioPath") else { throw LibraryError.audioMissing(id) }
        guard let markdown = transcriptText(before), TextRules.transcriptHash(markdown) == summary.source.hash else {
            throw SummarySaveError.transcriptChanged
        }
        let text = SummaryFile.clean(summary.text)
        guard !text.overview.isEmpty else { throw LibraryError.writeFailed("The summary is empty.") }

        let madeAt = naming.isoUTC(summary.madeAt)
        let base = "\(DesktopNaming.stem(audioName)).summary-\(summary.job.rawValue.uuidString.lowercased())"
        let jsonName = base + ".json", markdownName = base + ".md"
        // What the file and the record both say.
        let shared: [(String, JSONValue)] = [
            ("language", .string(TranscriptMarkdown.primaryLanguage(summary.language) ?? summary.language)),
            ("languageSource", .string("recording")),
            ("transcriptLanguage", .string(TranscriptMarkdown.primaryLanguage(summary.language) ?? summary.language)),
            ("languageCheck", .string(summary.languageIsUnsure ? "unsure" : "passed")),
            ("modelId", .string(SummaryFile.modelID(summary.modelID))),
            ("model", .string(summary.model)),
            ("tag", .optional(summary.tag.flatMap(RecordingTag.normalized))),
            ("template", .string(summary.format.rawValue)),
            ("templateVersion", .string(SummaryFormat.version)),
            ("generatedAt", .string(madeAt)),
            ("sourceTranscriptHash", .string(summary.source.hash)),
            ("speakerNamesHash", .string(summary.source.speakerNamesHash)),
        ]
        let mobile = JSONObject([
            ("device", .object(JSONObject([
                ("model", .string(summary.device.model)), ("name", .string(summary.device.name)),
                ("osVersion", .string(summary.device.osVersion)), ("appVersion", .string(summary.device.appVersion)),
            ]))),
            ("missing", .array(summary.missing.map {
                .object(JSONObject([("start", .double(TextRules.seconds($0.start))), ("end", .double(TextRules.seconds($0.end)))]))
            })),
        ])
        let file = SummaryFile.json(
            text, format: summary.format, metadata: JSONObject([("profile", .string(SummaryFile.profile))] + shared + [("mobile", .object(mobile))]), facts: summary.facts
        )
        let page = SummaryFile.markdown(
            text, format: summary.format, tag: summary.tag.flatMap(RecordingTag.normalized), language: summary.language, model: summary.model, madeAt: madeAt, deviceName: summary.device.name, missing: summary.missing
        )

        // Only the one that somebody agreed to replace goes. Any other one stays, word for word.
        let current = Self.currentSummary(before)
        let kept = Self.keptSummaries(before) + [current].compactMap(\.self).filter { !Self.files($0).isEmpty }
        func goes(_ stored: JSONObject) -> Bool { Self.isMadeHere(stored) && Self.summaryID(stored) == replaced }
        var ai = before["ai"]?.objectValue ?? JSONObject()
        ai["summary"] = .object(JSONObject(
            [("status", .string("completed"))] + shared + [
                ("modelProfile", .string(SummaryFile.profile)),
                ("jsonPath", .string(folder[jsonName].path)), ("markdownPath", .string(folder[markdownName].path)), ("error", .null),
            ]
        ))
        rows[index]["ai"] = .object(ai)
        Self.setKept(kept.filter { !goes($0) }, in: &rows[index])

        try change(rows, of: id, adding: [jsonName, markdownName], leaving: kept.filter(goes).flatMap(Self.files)) {
            try self.folder.write(JSONValue.object(file).serialized() + Data("\n".utf8), to: jsonName)
            try self.folder.write(Data(page.utf8), to: markdownName)
        }
    }

    private static func setKept(_ kept: [JSONObject], in row: inout JSONObject) {
        row[RecordMapping.Key.keptSummaries] = kept.isEmpty ? nil : .array(kept.map(JSONValue.object))
    }

    /// Writes the files, then the list, then removes what the list no longer names.
    func change(
        _ rows: [JSONObject], of id: RecordingID, what: String = "The summary", adding: [String], leaving: [String], write: () throws -> Void
    ) throws {
        let unchanged = try load()
        try noteTranscriptFiles(adding + leaving, of: id)
        try folder.hooks.cut(.transcriptFilesNoted)
        do { try write() } catch {
            try? dropTranscriptFiles(adding, of: id, unchanged)
            throw LibraryError.writeFailed("\(what) could not be saved: \(ErrorReason.text(error))")
        }
        try folder.hooks.cut(.transcriptWritten)
        do throws(SaveFailure) { try save(rows) } catch {
            // In doubt the new files stay: the library on disk may list them.
            if case .notSaved = error { try? dropTranscriptFiles(adding, of: id, unchanged) }
            throw error.reported
        }
        try folder.hooks.cut(.metadataSaved)
        try dropTranscriptFiles(leaving, of: id, rows)
        broadcaster.send(.updated(id))
    }

    // MARK: Removing and sharing

    public func deleteSummary(_ summary: SummaryID, for id: RecordingID) async throws {
        try start()
        var rows = try load()
        guard let index = rows.firstIndex(where: { RecordMapping.id($0) == id.rawValue }) else { throw LibraryError.notFound(id) }
        guard let stored = Self.storedSummaries(rows[index]).first(where: { Self.summaryID($0) == summary }) else { throw SummarySaveError.notFound }
        var kept = Self.keptSummaries(rows[index]).filter { Self.summaryID($0) != summary }
        if let current = Self.currentSummary(rows[index]), Self.summaryID(current) == summary {
            // The desktop shows the current one only, so another one takes its place.
            var ai = rows[index]["ai"]?.objectValue ?? JSONObject()
            ai["summary"] = kept.popLast().map(JSONValue.object)
            rows[index]["ai"] = ai.isEmpty ? nil : .object(ai)
        }
        Self.setKept(kept, in: &rows[index])
        try change(rows, of: id, adding: [], leaving: Self.files(stored)) {}
    }

    public func exportSummary(_ summary: SummaryID, for id: RecordingID) async throws -> URL {
        let row = try row(id)
        return try writeExport(
            markdown(summary, in: row), base: TranscriptExport.fileBaseName(title: RecordMapping.title(row), detail: "summary"),
            fileExtension: "md"
        )
    }

    public func plainSummary(_ summary: SummaryID, for id: RecordingID) async throws -> String {
        TranscriptExport.plainText(try markdown(summary, in: row(id)))
    }

    private func markdown(_ summary: SummaryID, in row: JSONObject) throws -> String {
        guard let stored = Self.storedSummaries(row).first(where: { Self.summaryID($0) == summary }) else { throw SummarySaveError.notFound }
        // Written together with its JSON file, which is only needed when this one is not there.
        if let page = Self.files(stored).first(where: { $0.lowercased().hasSuffix(".md") }).flatMap(folder.text) { return page }
        let made = self.summary(stored, transcriptHash: nil, namesHash: "")
        guard let text = made.text.map({
            SummaryFile.markdown(
                $0, format: made.format, tag: Self.tag(stored), language: stored["language"]?.stringValue ?? "en", model: made.model, madeAt: stored["generatedAt"]?.stringValue ?? "", deviceName: made.device?.name ?? "Computer", missing: made.missing
            )
        }) else { throw SummarySaveError.notFound }
        return text
    }
}
