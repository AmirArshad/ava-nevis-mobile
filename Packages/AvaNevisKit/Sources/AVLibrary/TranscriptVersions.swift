import AVCore
import Foundation

/// What is hand-made on a transcript, and the older transcripts a recording keeps.
///
/// The functions of the protocol are `async` although they never wait: otherwise a caller
/// that has this very type would get the stand-ins of the protocol.
extension FileRecordingLibrary {
    // MARK: Hand-made things

    public func transcriptHandwork(for id: RecordingID) async throws -> TranscriptHandwork? { try handwork(row(id)) }

    /// Of the transcript a row describes. `nil` without one.
    func handwork(_ row: JSONObject) throws -> TranscriptHandwork? {
        guard let markdown = try readableTranscript(row) else { return nil }
        let names = SpeakerNames(record: row)
        let hash = TextRules.transcriptHash(markdown)
        // Every hash that was stored with the text when it was made: the record's own, the
        // desktop's for a transcript without timings, and the timing file's. The desktop
        // hashes the text as it is, this app with `\n` line ends.
        let made = [
            row["captionsSourceTranscriptHash"]?.stringValue,
            row["transcriptionResult"]?.objectValue?["transcriptHash"]?.stringValue,
            captionsName(row).flatMap { try? folder.contents($0) }
                .flatMap { (try? JSONValue.parse($0))?.value.objectValue?["sourceTranscriptHash"]?.stringValue },
        ].compactMap(\.self)
        let asItIs = "sha256:" + TextRules.sha256Hex(Data(markdown.utf8))
        return TranscriptHandwork(
            speakerNames: names.inOrder(ofSpeakers: labelledSegments(row, markdown: markdown).map(\.speaker)),
            textEdited: made.contains { $0 != hash && $0 != asItIs },
            stamp: "sha256:" + TextRules.sha256Hex(Data([
                RecordMapping.fileName(row, "transcriptPath") ?? "", hash, names.fingerprint,
            ].joined(separator: "\n").utf8))
        )
    }

    /// `transcriptText`, but a transcript that is there and cannot be read is no missing one.
    private func readableTranscript(_ row: JSONObject) throws -> String? {
        if let text = transcriptText(row) { return text }
        if let name = RecordMapping.fileName(row, "transcriptPath"), folder.info(name) != nil {
            do throws(POSIXError) { _ = try folder.contents(name) } catch {
                throw LibraryError.writeFailed("The saved transcript could not be read: \(error.localizedDescription)")
            }
        }
        return nil
    }

    // MARK: Older transcripts

    public func saveTranscript(_ transcript: Transcript, for id: RecordingID, replacing answer: ReplacementAnswer?) async throws {
        try saveNow(transcript, for: id, replacing: answer)
    }

    public func transcriptVersions(for id: RecordingID) async throws -> [TranscriptVersion] {
        let row = try row(id)
        return RecordMapping.versions(row).reversed().map { version in
            let old = RecordMapping.row(row, with: version)
            let markdown = transcriptText(old)
            let handwork = try? handwork(old)
            let run = markdown.map { transcript(old, markdown: $0).engineRun } ?? mapping.engineRun(old)
            return TranscriptVersion(
                id: TranscriptVersionID(RecordMapping.id(version)),
                engineRun: run,
                keptAt: mapping.keptAt(version) ?? run.completedAt,
                speakerNames: handwork?.speakerNames ?? SpeakerNames(record: old).inOrder(ofSpeakers: []),
                textEdited: handwork?.textEdited ?? false,
                isReadable: markdown != nil
            )
        }
    }

    public func transcript(for id: RecordingID, version: TranscriptVersionID) async throws -> Transcript {
        let (row, markdown) = try self.version(version, of: id)
        return transcript(row, markdown: markdown)
    }

    /// The name of the file also says what made the transcript and on which day.
    public func exportTranscript(_ id: RecordingID, version: TranscriptVersionID, as format: TranscriptExportFormat) async throws -> URL {
        let (row, markdown) = try self.version(version, of: id)
        let run = transcript(row, markdown: markdown).engineRun
        let day = naming.headerStamp(run.completedAt).prefix(10)
        let detail = "\(TextRules.prefix(TextRules.collapsed(run.engineLabel), scalars: 28)) \(day)"
        return try export(row, markdown: markdown, as: format, base: TranscriptExport.fileBaseName(title: RecordMapping.title(row), detail: detail))
    }

    public func plainTranscript(_ id: RecordingID, version: TranscriptVersionID?) async throws -> String {
        let row: JSONObject, markdown: String
        if let version {
            (row, markdown) = try self.version(version, of: id)
        } else {
            row = try self.row(id)
            guard let text = try readableTranscript(row) else { throw TranscriptExportError.noTranscript }
            markdown = text
        }
        // From the lines on the page, and not from the file: it knows older forms of a line, too.
        return transcript(row, markdown: markdown).segments.map { line in
            "[\(formatTranscriptTimestamp(line.start))] " + (line.speaker.map { "\($0): " } ?? "") + line.text
        }.joined(separator: "\n")
    }

    /// The row as it was with this version, and its text.
    private func version(_ version: TranscriptVersionID, of id: RecordingID) throws -> (row: JSONObject, markdown: String) {
        let row = try row(id)
        guard let entry = RecordMapping.versions(row).first(where: { RecordMapping.id($0) == version.rawValue }) else {
            throw LibraryError.versionNotFound(id, version)
        }
        let old = RecordMapping.row(row, with: entry)
        guard let markdown = try readableTranscript(old) else { throw LibraryError.versionNotFound(id, version) }
        return (old, markdown)
    }

    public func deleteTranscriptVersion(_ version: TranscriptVersionID, for id: RecordingID) async throws {
        try start()
        var rows = try load()
        guard let index = rows.firstIndex(where: { RecordMapping.id($0) == id.rawValue }) else { throw LibraryError.notFound(id) }
        let entries = RecordMapping.versions(rows[index]).filter { RecordMapping.id($0) == version.rawValue }
        guard !entries.isEmpty else { throw LibraryError.versionNotFound(id, version) }
        let files = entries.flatMap { entry in
            let old = RecordMapping.row(rows[index], with: entry)
            return transcriptFiles(old) + [captionsName(old), Self.speakersName(old)].compactMap(\.self)
        }.filter { $0.lowercased().hasSuffix(".md") || $0.lowercased().hasSuffix(".json") }

        let unchanged = rows
        RecordMapping.removeVersion(version.rawValue, from: &rows[index])
        try noteTranscriptFiles(files, of: id)
        try folder.hooks.cut(.transcriptFilesNoted)
        do throws(SaveFailure) { try save(rows) } catch {
            // In doubt the next start decides by the list that is there then.
            if case .notSaved = error { try? dropTranscriptFiles([], of: id, unchanged) }
            throw error.reported
        }
        try folder.hooks.cut(.metadataSaved)
        try dropTranscriptFiles(files, of: id, rows)
        broadcaster.send(.updated(id))
    }

    // MARK: Files that nothing needs any more

    private static func speakersName(_ row: JSONObject) -> String? {
        row["ai"]?.objectValue?["diarization"]?.objectValue.flatMap { RecordMapping.fileName($0, "segmentsPath") }
    }

    /// The transcript, the timing file and the speakers file that a row names itself. The
    /// speakers file of the desktop is not this app's to remove with a transcript.
    func transcriptFiles(_ row: JSONObject) -> [String] {
        [
            RecordMapping.fileName(row, "transcriptPath").flatMap { $0.lowercased().hasSuffix(".md") ? $0 : nil },
            RecordMapping.fileName(row, "captionsPath").flatMap { $0.lowercased().hasSuffix(".json") ? $0 : nil },
            Self.speakersName(row).flatMap { $0.hasSuffix(".speakers.json") && $0.contains(".transcript-") ? $0 : nil },
        ].compactMap(\.self)
    }

    /// See `TranscriptFilesNote`. A note that an earlier change could not remove is added to.
    func noteTranscriptFiles(_ files: [String], of id: RecordingID) throws {
        let name = TranscriptFilesNote.fileName(recordingID: id.rawValue)
        let earlier = (try? transcriptFilesNote(name))?.files ?? []
        do {
            let note = TranscriptFilesNote(recordingID: id.rawValue, files: Set(earlier + files).sorted())
            try folder.write(JSONEncoder().encode(note), to: name)
        } catch {
            // An earlier note is still right, and one that got its name removes nothing that is used.
            throw LibraryError.writeFailed("The transcripts of this recording could not be changed: \(error.localizedDescription)")
        }
    }

    /// Nil when there is none or it makes no sense. One that cannot be read right now throws.
    private func transcriptFilesNote(_ name: String) throws(POSIXError) -> TranscriptFilesNote? {
        guard folder.info(name) != nil else { return nil }
        let data = try folder.contents(name)
        return try? JSONDecoder().decode(TranscriptFilesNote.self, from: data)
    }

    /// Removes those of `files` that no recording in `rows` uses, and then the note about them.
    /// While the note names one that is still there and unused, it stays for the next start.
    func dropTranscriptFiles(_ files: [String], of id: RecordingID, _ rows: [JSONObject]) throws {
        func isLeft(_ name: String) -> Bool {
            !name.hasPrefix(".") && !Self.isLibraryFile(name) && folder.info(name) != nil && !isUsed(name, by: id, rows)
        }
        for name in files where isLeft(name) { try? folder.remove(name) }
        try folder.hooks.cut(.transcriptFilesDropped)
        let note = TranscriptFilesNote.fileName(recordingID: id.rawValue)
        guard (try? folder.sync()) != nil else { return }
        do {
            guard try transcriptFilesNote(note)?.files.contains(where: isLeft) != true else { return }
        } catch { return }
        try? folder.remove(note)
    }

    /// `FileReferences` always counts the unnumbered timing file as named by its recording. Here
    /// it counts for `id` only when its transcript or an older one really has no other.
    private func isUsed(_ name: String, by id: RecordingID, _ rows: [JSONObject]) -> Bool {
        let own = rows.filter { RecordMapping.id($0) == id.rawValue }
        let others = rows.filter { RecordMapping.id($0) != id.rawValue }
        if FileReferences(others).contains(name) || FileReferences(own, withImplied: false).contains(name) { return true }
        return own.contains { row in
            ([row] + RecordMapping.versions(row).map { RecordMapping.row(row, with: $0) })
                .contains { captionsName($0)?.lowercased() == name.lowercased() }
        }
    }

    /// At a start with a list that can be trusted: what a crash in the middle of a change left.
    func settleTranscriptFiles(_ rows: [JSONObject]) {
        for name in (try? folder.names()) ?? [] where name.hasPrefix(TranscriptFilesNote.prefix) {
            let found: TranscriptFilesNote?
            // What cannot be read now is tried again at the next start.
            do { found = try transcriptFilesNote(name) } catch { continue }
            guard let note = found, name == TranscriptFilesNote.fileName(recordingID: note.recordingID),
                  rows.contains(where: { RecordMapping.id($0) == note.recordingID })
            else {
                // Nothing says any more whose files these are, so they stay.
                try? folder.remove(name)
                continue
            }
            try? dropTranscriptFiles(note.files, of: RecordingID(note.recordingID), rows)
        }
    }
}
