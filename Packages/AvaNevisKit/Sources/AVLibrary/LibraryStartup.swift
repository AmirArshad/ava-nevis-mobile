import AVCore
import Foundation

/// What the library settles when it opens. The rule is the desktop's: the
/// library file decides, and in any doubt files stay.
extension FileRecordingLibrary {
    /// Never throws: a recording must be possible even when old files are stuck.
    func settleLeftovers(_ report: inout LibraryStartupReport) {
        do {
            let isLibraryPresent = folder.exists(LibraryFolder.libraryName)
            let rows = try load()
            // Before anything can fail. Noting the names in doubt ends it.
            leftoversAreUnjudged = rows.isEmpty
            // First of all: what a move or a restore left half way is in this folder for the
            // moment, and would be imported or taken for a discarded copy.
            let held = settleRecentlyDeletedAtStart(rows, &report)
            for name in try folder.names() where LibraryFolder.isOwnTemporary(name) { try? folder.remove(name) }
            let deleted = isLibraryPresent && damage == nil ? filesOfACompletedDelete() : []
            if rows.isEmpty, let deleted { try rememberLeftoversInDoubt(except: deleted) }
            let canJudge = isLibraryPresent && canJudgeLeftovers(by: rows)
            _ = settleInterruptedDeletes(rows, canRemove: canJudge, deleted: deleted, &report)
            if canJudge { settleTranscriptFiles(rows) }
            // `nil`: which files belong to Recently Deleted is not known now.
            if let held {
                let waiting = settleInterruptedCommits(rows, canRemove: canJudge, held: held, &report)
                try importUnlisted(rows, waiting: waiting.union(held), &report)
            } else {
                report.problems.append("Audio files that no recording lists were not looked for.")
            }
            do { try pruneDeletedCaptures(rows) } catch {
                report.problems.append("The list of deleted captures could not be tidied up: \(error.localizedDescription)")
            }
            do { try tidyUpNamesInDoubt() } catch {
                report.problems.append("The list of files to keep could not be tidied up: \(error.localizedDescription)")
            }
            // Write the sound rows back, now that the damaged file has its copy.
            if damage?.backupName != nil, report.imported.isEmpty { try save(rows) }
        } catch {
            let reason = (error as? SaveFailure)?.reported ?? error
            report.problems.append("Unfinished work could not be settled: \(ErrorReason.text(reason))")
        }
    }

    // MARK: Interrupted deletes of an earlier version
    //
    // It removed files for good. Such leftovers can still be on disk, and a desktop
    // library can have them too.

    /// An empty list can be a lost one: the file does not tell which.
    private func canJudgeLeftovers(by rows: [JSONObject]) -> Bool {
        damage == nil && !rows.isEmpty && rows.allSatisfy { RecordMapping.fileName($0, "audioPath") != nil }
    }

    /// The files of a delete that was cut off after its save. The library file is byte
    /// for byte the one that delete wrote, so the user's delete is what emptied it.
    /// `nil` when the note or the list cannot be read now, so that this is not known.
    ///
    /// Names in doubt must still be left out: they were noted when the list was found
    /// damaged or lost, and a list written after that can look the same.
    private func filesOfACompletedDelete() -> Set<String>? {
        guard folder.exists(DeletionNote.name) else { return [] }
        guard let data = try? folder.contents(DeletionNote.name),
              let library = try? folder.contents(LibraryFolder.libraryName)
        else { return nil }
        guard let note = try? JSONDecoder().decode(DeletionNote.self, from: data),
              DeletionNote.hash(library) == note.libraryHash
        else { return [] }
        return Set(note.files)
    }

    /// Before a recording leaves the list, which ends what an earlier note proves. Returns
    /// the files of earlier deletes that could not be removed, for a new note. `rows` still
    /// has the recording, so the usual rule can judge, for the last time perhaps.
    func settleEarlierDeletes(_ rows: [JSONObject]) -> Set<String> {
        var report = LibraryStartupReport()
        return settleInterruptedDeletes(rows, canRemove: canJudgeLeftovers(by: rows), deleted: filesOfACompletedDelete(), &report)
    }

    /// Before an empty list that `start` could not judge its leftovers by is replaced.
    /// What is not proven to be deleted by now is kept: the next list proves nothing.
    func judgeLeftoversByEmptyList() throws {
        guard leftoversAreUnjudged else { return }
        try rememberLeftoversInDoubt(except: filesOfACompletedDelete() ?? [])
    }

    /// Names of leftovers that a damaged, empty or lost library could not
    /// account for. `nil`: some of them cannot be read, so everything is in doubt.
    private func leftoversInDoubt() -> Set<String>? {
        guard let files = try? doubtFiles() else { return nil }
        var all: Set<String> = []
        for file in files {
            guard let names = file.names else { return nil }
            all.formUnion(names)
        }
        return all
    }

    /// The desktop's file and its form, then any further one. `names` is `nil` when that
    /// file cannot be read.
    private func doubtFiles() throws -> [(name: String, names: Set<String>?)] {
        try folder.names().filter(LibraryFolder.isDoubtFile).map { name in
            let data = try? folder.contents(name)
            let names = data.flatMap { try? JSONValue.parse($0) }?.value.arrayValue
            return (name, names.map { Set($0.compactMap(\.stringValue)) })
        }
    }

    private func leftovers() throws -> Set<String> {
        Set(try folder.names().filter { LibraryFolder.originalName(ofTombstone: $0) != nil })
    }

    private func writeNamesInDoubt(_ names: Set<String>, to file: String) throws {
        try folder.write(JSONValue.array(names.sorted().map(JSONValue.string)).serialized(), to: file)
    }

    /// Notes the files set aside before the list that cannot account for them is replaced.
    ///
    /// A file of names that cannot be read must not be written over, and must not stop a
    /// recording from being saved. The names then go into a further file, and into the
    /// same one the next time.
    func rememberLeftoversInDoubt(except deleted: Set<String> = []) throws {
        for name in try folder.names() where name.hasPrefix(TranscriptFilesNote.prefix) { try? folder.remove(name) }
        let present = try leftovers()
        let current = present.subtracting(deleted)
        let files = try doubtFiles()
        let known = files.reduce(into: Set<String>()) { $0.formUnion($1.names ?? []) }
        if !current.isSubset(of: known) {
            var target = LibraryFolder.doubtName
            var names: Set<String> = []
            if let readable = files.first(where: { $0.names != nil }) {
                target = readable.name
                names = readable.names ?? []
            } else {
                var number = 2
                while folder.exists(target) {
                    target = "\(LibraryFolder.doubtName)-\(number)"
                    number += 1
                }
            }
            // A name whose file is gone says nothing any more.
            try writeNamesInDoubt(names.intersection(present).union(current), to: target)
        }
        leftoversAreUnjudged = false
    }

    /// Brings the names back into the first file once that can be read. Until then a
    /// further file goes when none of the files it names is left.
    private func tidyUpNamesInDoubt() throws {
        let files = try doubtFiles()
        let further = files.filter { $0.name != LibraryFolder.doubtName }
        guard !further.isEmpty else { return }
        let present = try leftovers()
        var first: Set<String>? = []
        if let file = files.first(where: { $0.name == LibraryFolder.doubtName }) { first = file.names }
        for file in further {
            guard let names = file.names?.intersection(present) else { continue }
            if !names.isEmpty {
                guard let known = first else { continue }
                if !names.isSubset(of: known) {
                    try writeNamesInDoubt(known.union(names), to: LibraryFolder.doubtName)
                    first = known.union(names)
                }
            }
            // Last, so that a crash leaves the names in both.
            try folder.remove(file.name)
        }
        try folder.sync()
    }

    /// - Parameter deleted: files that go even when the list cannot judge. `nil` when
    ///   the note about them cannot be used now; it then stays for the next start.
    /// - Returns: files that are to go and are still there.
    private func settleInterruptedDeletes(
        _ rows: [JSONObject], canRemove: Bool, deleted: Set<String>?, _ report: inout LibraryStartupReport
    ) -> Set<String> {
        let references = FileReferences(rows), stems = Self.audioStems(rows)
        let doubt = leftoversInDoubt()
        let names = (try? folder.names()) ?? []
        var changed = false
        var condemned: Set<String> = []
        for name in names {
            guard let original = LibraryFolder.originalName(ofTombstone: name), folder.info(name) != nil else { continue }
            do {
                if references.contains(original) || Self.isAttached(original, to: stems) {
                    // Never over an existing file.
                    guard !folder.exists(original) else { continue }
                    try folder.rename(name, to: original)
                    report.restoredFiles.append(original)
                    changed = true
                } else if canRemove || deleted?.contains(name) == true, doubt?.contains(name) != true {
                    condemned.insert(name)
                    // While the names in doubt cannot be read, this can be one of them.
                    guard doubt != nil else { continue }
                    try folder.remove(name)
                    changed = true
                }
            } catch {
                report.problems.append("\(original) could not be settled: \(error.localizedDescription)")
            }
        }
        let left = condemned.filter(folder.exists)
        do {
            if changed { try folder.sync() }
            // Without its note a file could only be kept, so the note goes last.
            if let deleted, left.isDisjoint(with: deleted) { try folder.remove(DeletionNote.name) }
        } catch {
            report.problems.append("An interrupted delete could not be finished: \(error.localizedDescription)")
        }
        return left
    }

    /// A file that carries the ID of a listed recording was set aside with it,
    /// although the record does not name it.
    ///
    /// - Parameter stems: `audioStems` of the list.
    static func isAttached(_ name: String, to stems: Set<String>) -> Bool {
        let name = name.lowercased()
        return name.indices.contains { name[$0] == "." && stems.contains(String(name[..<$0])) }
    }

    /// The names of the listed audio files without their endings, in lower case.
    static func audioStems(_ rows: [JSONObject]) -> Set<String> {
        Set(rows.compactMap { RecordMapping.fileName($0, "audioPath").map { DesktopNaming.stem($0).lowercased() } })
    }

    // MARK: Kept leftovers

    /// The files that were set aside and stay for good, because no list can account for
    /// them or because another file has their name. Without those that a list has
    /// condemned: they go as soon as they can be removed. Changes nothing.
    ///
    /// - Parameter isDamaged: also when nobody has loaded the damaged list yet.
    func leftoversKept(_ rows: [JSONObject], isDamaged: Bool) -> [String] {
        let references = FileReferences(rows), stems = Self.audioStems(rows)
        let doubt = leftoversInDoubt()
        let deleted = filesOfACompletedDelete() ?? []
        let canRemove = !isDamaged && folder.exists(LibraryFolder.libraryName) && canJudgeLeftovers(by: rows)
        return ((try? folder.names()) ?? []).filter { name in
            guard let original = LibraryFolder.originalName(ofTombstone: name), folder.info(name) != nil else { return false }
            // It belongs to a listed recording and goes back, unless its place is taken.
            if references.contains(original) || Self.isAttached(original, to: stems) { return folder.exists(original) }
            guard let doubt else { return true }
            return doubt.contains(name) || !(canRemove || deleted.contains(name))
        }
    }

    /// What a commit copied in, sorted by whether its capture is still there. Without its
    /// capture, or from an import that was cut off, the copy is never listed, and it is removed
    /// once the list can be trusted.
    func unfinishedCopies(_ rows: [JSONObject]) -> (ofCaptures: Set<String>, abandoned: Set<String>) {
        let sessions = Set(rows.compactMap(RecordMapping.commitSource))
        let references = FileReferences(rows)
        var (ofCaptures, abandoned): (Set<String>, Set<String>) = ([], [])
        for name in ((try? folder.names()) ?? []) where name.hasPrefix(CommitIntent.prefix) {
            guard let intent = intent(name), !sessions.contains(intent.sessionID), !references.contains(intent.audioName) else { continue }
            let files = [intent.audioName, "\(DesktopNaming.stem(intent.audioName)).md"]
            if !intent.isImport, FileManager.default.fileExists(atPath: directories.captures.appendingPathComponent("\(intent.sessionID).capture").path) {
                ofCaptures.formUnion(files)
            } else {
                abandoned.formUnion(files)
            }
        }
        return (ofCaptures, abandoned)
    }

    // MARK: Interrupted commits

    /// Returns the audio names that belong to an unfinished commit and are not imported.
    ///
    /// The rule is the table at `FinishedCaptureSink` in AVCore, which the recorder
    /// follows too. Without its metadata a copy is not a recording yet. While the
    /// capture is there, also when it is marked discarded or locked by a running
    /// recorder, the recorder saves or discards it. When the capture is gone and
    /// was never listed, it was discarded, and a discarded recording must not
    /// come back through its copy. An import that was cut off is like a capture that is gone.
    private func settleInterruptedCommits(
        _ rows: [JSONObject], canRemove: Bool, held: Set<String>, _ report: inout LibraryStartupReport
    ) -> Set<String> {
        let sessions = Set(rows.compactMap(RecordMapping.commitSource))
        let references = FileReferences(rows)
        var waiting: Set<String> = []
        for name in (try? folder.names()) ?? [] where name.hasPrefix(CommitIntent.prefix) {
            guard let intent = intent(name) else { continue }
            if sessions.contains(intent.sessionID) || references.contains(intent.audioName) {
                try? folder.remove(name)
                continue
            }
            let capture = directories.captures.appendingPathComponent("\(intent.sessionID).capture")
            let isAbandoned = intent.isImport || FileManager.default.fileExists(atPath: directories.captures.path)
                && !FileManager.default.fileExists(atPath: capture.path)
            if canRemove, isAbandoned, !held.contains(intent.audioName) {
                do {
                    try folder.remove(intent.audioName)
                    try folder.remove("\(DesktopNaming.stem(intent.audioName)).md")
                    try folder.sync()
                    try folder.remove(name)
                    continue
                } catch {
                    report.problems.append("\(intent.audioName) could not be settled: \(error.localizedDescription)")
                }
            }
            waiting.insert(intent.audioName)
        }
        return waiting
    }

    // MARK: Audio that no recording lists

    private func importUnlisted(_ rows: [JSONObject], waiting: Set<String>, _ report: inout LibraryStartupReport) throws {
        let listed = Self.listedStems(rows).union(waiting.map { DesktopNaming.stem($0).lowercased() })

        // By name without extension, in lower case: `foo.opus` and `FOO.wav` would share their Markdown
        // file. Of a WAV and an Opus file with one name the WAV is taken, as on desktop.
        var candidates: [String: String] = [:]
        for name in try folder.names() where isImportable(name) {
            let stem = DesktopNaming.stem(name).lowercased()
            guard !listed.contains(stem) else { continue }
            if candidates[stem] == nil || name.lowercased().hasSuffix(".wav") { candidates[stem] = name }
        }
        guard !candidates.isEmpty else { return }

        var taken = Set(rows.map(RecordMapping.id))
        var added: [JSONObject] = []
        var notes: [String] = []
        for audioName in candidates.sorted(by: { $0.key < $1.key }).map(\.value) {
            let stem = DesktopNaming.stem(audioName)
            let scanned = naming.scannedName(stem: stem, now: now())
            var id = scanned.id
            // An ID that is not in the file's own name can belong to an unfinished commit, or to another file.
            if taken.contains(id) || DesktopNaming.id(fromStem: stem) != id {
                let base = id.split(separator: "_").prefix(2).joined(separator: "_")
                id = try freeID(base, taken: taken)
            }
            taken.insert(id)
            guard let row = try importedRow(id: id, scanned: scanned, stem: stem, audioName: audioName, notes: &notes, &report) else { continue }
            added.append(row)
        }
        guard !added.isEmpty else { return }
        do throws(SaveFailure) {
            try save(added.reversed() + rows)
        } catch {
            if case .notSaved = error { for note in notes { try? folder.remove(note) } }
            throw error
        }
        report.imported = added.map { RecordingID(RecordMapping.id($0)) }
    }

    /// Finished audio only: no hidden or temporary names, no recorder or
    /// recovery pieces, no empty files, nothing with an open capture beside it.
    func isImportable(_ name: String) -> Bool {
        let lower = name.lowercased()
        guard !name.hasPrefix("."), lower.hasSuffix(".opus") || lower.hasSuffix(".wav"),
              ![".temp.wav", "_temp.wav", ".recovering.opus", ".recovering.wav"].contains(where: lower.hasSuffix),
              let info = folder.info(name), info.size > 0
        else { return false }
        return !folder.exists("\(DesktopNaming.stem(name)).capture")
    }

    private func importedRow(
        id: String, scanned: DesktopNaming.ScannedName, stem: String, audioName: String, notes: inout [String],
        _ report: inout LibraryStartupReport
    ) throws -> JSONObject? {
        let transcriptName = "\(stem).md"
        var existing: String?
        if folder.exists(transcriptName) {
            guard folder.info(transcriptName) != nil else { return nil }
            // One that cannot be read now is not a missing one: the note would take its place.
            // The audio waits for a start that can read it.
            do throws(POSIXError) { existing = String(decoding: try folder.contents(transcriptName), as: UTF8.self) } catch {
                report.problems.append("\(audioName) was not added, because its transcript could not be read: \(ErrorReason.text(error))")
                return nil
            }
        }
        let note = existing.flatMap(TranscriptMarkdown.note(in:))
        let audioOnly = note == .audioOnly || hasAudioOnlyHandoff(stem: stem, audioName: audioName)
        let isTranscript = existing != nil && note == nil && !audioOnly
        let duration = TextRules.seconds(
            (isTranscript ? existing.flatMap(TranscriptMarkdown.duration(in:)) : nil)
                ?? AudioProbe.duration(of: folder[audioName])
                ?? existing.flatMap(TranscriptMarkdown.duration(in:)) ?? 0
        )

        if existing == nil {
            let text = TranscriptMarkdown.note(
                audioFileName: audioName, stamp: naming.headerStamp(now()), duration: duration, audioOnly: audioOnly
            )
            try folder.write(Data(text.utf8), to: transcriptName)
            notes.append(transcriptName)
        }
        var row = mapping.newRow(
            id: id, title: scanned.title, date: scanned.date, duration: duration,
            audioPath: folder[audioName].path, transcriptPath: folder[transcriptName].path,
            language: "en", model: "unknown",
            status: audioOnly ? "failed" : isTranscript ? "completed" : "pending",
            error: audioOnly ? TranscriptionStatus.audioOnlyCode : nil
        )
        if isTranscript, let existing {
            row["transcriptionResult"] = RecordMapping.unknownResult
            let captionsName = "\(stem).captions.json"
            let hash = TextRules.transcriptHash(existing)
            if folder.info(captionsName) != nil, let data = try? Data(contentsOf: folder[captionsName]),
               let sidecar = try? CaptionSidecar(data: data, transcriptHash: hash), !sidecar.cues.isEmpty {
                row["captionsPath"] = .string(folder[captionsName].path)
                row["captionsSourceTranscriptHash"] = .string(hash)
            }
        }
        return row
    }

    /// The desktop's recovery leaves this file for a capture that was "audio only".
    private func hasAudioOnlyHandoff(stem: String, audioName: String) -> Bool {
        let name = "\(stem).recovery-request.json"
        guard folder.info(name) != nil, let data = try? Data(contentsOf: folder[name]),
              let object = (try? JSONValue.parse(data))?.value.objectValue
        else { return false }
        return object["audioOnly"]?.boolValue == true
            && object["audioPath"]?.stringValue.flatMap(DesktopNaming.fileName(inPath:)) == audioName
    }
}
