import AVCore
@testable import AVLibrary
import Foundation
import Testing

private let day: TimeInterval = 86_400
private let id = RecordingID("20261225_153000")
/// The files of `deletable()`: audio, transcript, captions, speakers and an older attempt.
private let fileCount = 5

private extension TestLibrary {
    /// A recording with every kind of file, and with fields that this app does not know.
    /// Its capture is gone, as after a normal save.
    func deletable(others: Bool = false) async throws {
        let library = open()
        if others { _ = try await library.commit(capture("other", at: Self.clock - 60)) }
        let capture = try capture()
        #expect(try await library.commit(capture) == id)
        try await library.saveTranscript(transcript([(0, 5, "The roadmap ships."), (6, 11, "Agreed.")], speaker: "Speaker 1"), for: id)
        try await library.setTag("interview", for: id)
        try write("{\"segments\": []}", to: "meeting_\(id).speakers.json")
        try write("# An older attempt", to: "meeting_\(id).transcript-older.md")
        var rows = try rows()
        rows[0]["futureField"] = try JSONValue.parse(Data("{\"a\": [1, 2.50, 1e-05, null], \"logPath\": \"\"}".utf8)).value
        rows[0]["speakerNames"] = .object(JSONObject([("SPEAKER_00", .string("Dana"))]))
        try LibraryContents.serialize(rows).write(to: self["meetings.json"])
        for name in ["session-1", "other"] {
            try? FileManager.default.removeItem(at: directories.captures.appendingPathComponent("\(name).capture"))
        }
    }

    /// Every file of the recordings folder with its bytes.
    func contents() throws -> [String: Data] {
        try Dictionary(uniqueKeysWithValues: names().map { ($0, try Data(contentsOf: self[$0])) })
    }

    var deletedNames: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directories.recentlyDeleted.path)) ?? []).sorted()
    }

    func entry(_ deleted: DeletedRecordingID) -> URL { directories.recentlyDeleted.appendingPathComponent(deleted.rawValue) }

    /// How often this sound is anywhere in the app's folders.
    func copiesOfTheAudio() -> Int {
        let names = FileManager.default.enumerator(atPath: directories.root.path)?.compactMap { $0 as? String } ?? []
        return names.filter { $0.contains(".opus") }.count
    }

    func loseTheList(_ how: String) throws {
        switch how {
        case "missing": try FileManager.default.removeItem(at: self["meetings.json"])
        case "damaged": try write("[{\"id\": ", to: "meetings.json")
        default: try write("[]", to: "meetings.json")
        }
    }

    /// Runs `body` until `step` and then opens the app again.
    func crash(at step: LibraryStep, _ body: (FileRecordingLibrary) async throws -> Void) async throws -> FileRecordingLibrary {
        failures.cut(at: step)
        await #expect(throws: PowerCut.self, "\(step)") { try await body(open()) }
        failures.cut(at: nil)
        return open()
    }
}

private let moveSteps: [LibraryStep] = [.deletionNoted, .entryWritten] + (1...fileCount).map(LibraryStep.fileMoved) + [.filesSetAside, .metadataSaved]
private let restoreSteps: [LibraryStep] = [.restorePlanned] + (1...fileCount).map(LibraryStep.fileRestored) + [.filesRestored, .metadataSaved]
/// The record is one more file.
private let removalSteps: [LibraryStep] = [.removalDecided] + (1...fileCount + 1).map(LibraryStep.fileRemoved)

@Suite struct RecentlyDeletedTests {
    // MARK: There and back

    @Test(arguments: [true, false]) func aRestoreGivesEverythingBackAsItWas(others: Bool) async throws {
        let files = try TestLibrary()
        try await files.deletable(others: others)
        let before = try files.contents()
        let library = files.open()
        let recording = try #require(await library.recording(id))
        try await library.delete(id)
        #expect(try files.names { $0.contains("\(id)") }.isEmpty)
        #expect(try files.hidden().isEmpty)

        let deleted = try #require(await library.recentlyDeleted().first)
        #expect(deleted.recording == recording)
        #expect(deleted.deletedAt == TestLibrary.clock)
        #expect(deleted.removalDate == TestLibrary.clock + 30 * day)
        #expect(!deleted.isDue)
        #expect(deleted.byteCount == before.filter { $0.key.contains("\(id)") }.reduce(0) { $0 + Int64($1.value.count) })
        #expect(try await library.start().problems.isEmpty)

        // By another launch, so that nothing comes from memory.
        #expect(try await files.open().restore(deleted.id) == id)
        #expect(try files.contents() == before)
        #expect(files.deletedNames.isEmpty)
        #expect(try await files.open().recentlyDeleted().isEmpty)
        await #expect(throws: LibraryError.notInRecentlyDeleted(deleted.id)) { try await library.restore(deleted.id) }
    }

    @Test func aDesktopRecordingComesBackToo() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        let before = try files.contents()
        let library = files.open()
        try await library.delete(RecordingID("20260302_101500"))
        #expect(try files.names() == ["meetings.json"])
        try await library.restore(#require(await library.recentlyDeleted().first?.id))
        #expect(try files.rows() == [JSONValue.parse(Data(desktopRecord().utf8)).value.objectValue!])
        #expect(try files.contents() == before)
    }

    /// Whether it still waits for its transcript is part of the row.
    @Test func aPendingRequestComesBack() async throws {
        let files = try TestLibrary()
        let library = files.open()
        let capture = try files.capture()
        _ = try await library.commit(capture)
        try await library.delete(id)
        try await library.restore(#require(await library.recentlyDeleted().first?.id))
        let recording = try #require(await library.recording(id))
        #expect(recording.transcription == .pending && recording.transcriptionRequest == capture.transcription)
        // Its capture is still there, and is the capture of a listed recording again.
        #expect(try await library.recordingID(forCapture: capture.sessionID) == .saved(id))
        #expect(!files.exists(".deleted-captures.json"))
    }

    @Test func changesAreAnnounced() async throws {
        let files = try TestLibrary()
        try await files.deletable()
        let library = files.open()
        let stream = await library.changes()
        try await library.delete(id)
        try await library.restore(#require(await library.recentlyDeleted().first?.id))
        try await library.delete(id)
        try await library.deletePermanently(#require(await library.recentlyDeleted().first?.id))
        try await library.rename(library.commit(files.capture("last")), to: "End")
        var seen: [LibraryChange] = []
        for await change in stream {
            seen.append(change)
            if case .updated = change { break }
        }
        #expect(seen.dropLast(2) == [
            .reloaded, .deleted(id), .recentlyDeletedChanged, .added(id), .recentlyDeletedChanged,
            .deleted(id), .recentlyDeletedChanged, .recentlyDeletedChanged,
        ])
    }

    @Test func nothingElseSeesADeletedRecording() async throws {
        let files = try TestLibrary()
        try await files.deletable()
        let library = files.open()
        #expect(try await library.search("roadmap").hits.count == 1)
        let words = try await library.transcript(for: id)
        try await library.delete(id)
        let gone = LibraryError.notFound(id)
        #expect(try await library.recordings().isEmpty)
        #expect(try await library.recording(id) == nil)
        #expect(try await library.search("roadmap").hits.isEmpty)
        #expect(try await files.open().search("roadmap").hits.isEmpty)
        await #expect(throws: gone) { try await library.audioURL(for: id) }
        await #expect(throws: gone) { try await library.transcript(for: id) }
        await #expect(throws: gone) { try await library.exportTranscript(id, as: .srt) }
        await #expect(throws: gone) { try await library.saveTranscript(transcript([(0, 1, "x")]), for: id) }
        await #expect(throws: gone) { try await library.markTranscriptionFailed(id, code: "X", message: nil) }
        await #expect(throws: gone) {
            try await library.markTranscriptionPending(id, request: TranscriptionRequest(engine: .parakeetV3, language: nil))
        }
        await #expect(throws: gone) { try await library.rename(id, to: "x") }
        await #expect(throws: gone) { try await library.setTag(nil, for: id) }
        await #expect(throws: gone) { try await library.delete(id) }
        #expect(try files.names() == ["meetings.json"])

        try await library.restore(#require(await library.recentlyDeleted().first?.id))
        #expect(try await library.recordings().map(\.id) == [id])
        #expect(try await library.search("roadmap").hits.map(\.recordingID) == [id])
        #expect(try await library.transcript(for: id) == words)
        #expect(try Data(contentsOf: await library.audioURL(for: id)) == TestLibrary.audio)
        #expect(try String(contentsOf: await library.exportTranscript(id, as: .srt), encoding: .utf8).contains("roadmap"))
    }

    @Test func theLastDeletedComesFirst() async throws {
        let files = try TestLibrary()
        let library = files.open()
        var ids: [RecordingID] = []
        for number in 0..<3 { ids.append(try await library.commit(files.capture("s\(number)", at: TestLibrary.clock - Double(number)))) }
        for index in [1, 0, 2] {
            files.time.now += 60
            try await library.delete(ids[index])
        }
        #expect(try await library.recentlyDeleted().map(\.recording.id) == [ids[2], ids[0], ids[1]])
    }

    /// A new recording must not take the place that a restore gives back.
    @Test func theIDOfADeletedRecordingIsNotGivenAway() async throws {
        let files = try TestLibrary()
        try await files.deletable()
        let library = files.open()
        try await library.delete(id)
        #expect(try await library.commit(files.capture("new")).rawValue == "\(id)_1")
        #expect(try await library.restore(#require(await library.recentlyDeleted().first?.id)) == id)
    }

    @Test func filesOfAnotherRecordingStayWithIt() async throws {
        let files = try TestLibrary()
        let first = "20260302_101500", other = "20260302_101500_1"
        let sharing = desktopRecord(id: other).replacingOccurrences(of: "meeting_\(other).summary.md", with: "meeting_\(first).summary.md")
        try files.seedDesktop([desktopRecord(), sharing])
        try files.seedFiles(other)
        let before = try files.contents()
        let library = files.open()
        try await library.delete(RecordingID(first))
        #expect(files.exists("meeting_\(first).summary.md"))
        // With its ID taken, its other files get new names and the shared one keeps its own.
        let rows = try files.rows()
        try LibraryContents.serialize(rows + [JSONObject([("id", .string(first)), ("audioPath", .string("/r/x.opus"))])]).write(to: files["meetings.json"])
        #expect(try await library.restore(#require(await library.recentlyDeleted().first?.id)).rawValue == "\(first)_2")
        let summary = try #require(files.rows().first { $0["id"] == .string("\(first)_2") }?["ai"]?.objectValue?["summary"]?.objectValue)
        #expect(summary["markdownPath"] == .string("/home/someone/recordings/meeting_\(first).summary.md"))
        #expect(summary["jsonPath"] == .string("/home/someone/recordings/meeting_\(first)_2.summary.json"))
        #expect(try files.contents()["meeting_\(first).summary.md"] == before["meeting_\(first).summary.md"])
    }

    // MARK: A name that is taken

    /// The desktop's library has come in meanwhile, or somebody put a file there.
    private func takeAName(_ what: String, _ files: TestLibrary) throws {
        if what == "ID" {
            let row = desktopRecord(id: id.rawValue, title: "Newer")
            try files.write("[\n\(row)\n]", to: "meetings.json")
            try files.seedFiles(id.rawValue)
        } else {
            try files.write("foreign", to: "meeting_\(id).speakers.json")
        }
    }

    private func expectRenamed(_ files: TestLibrary, _ row: JSONObject, _ old: [String: Data], foreign: [String: Data]) async throws {
        let library = files.open()
        try await library.start()
        let newID = RecordingID("\(id)_1")
        // Nothing but the ID and the names of the files is another.
        let text = String(decoding: JSONValue.object(row).serialized(), as: UTF8.self)
            .replacingOccurrences(of: "meeting_\(id)", with: "meeting_\(newID)")
            .replacingOccurrences(of: "\"id\": \"\(id)\"", with: "\"id\": \"\(newID)\"")
        let restored = try #require(files.rows().first { $0["id"] == .string(newID.rawValue) })
        #expect(String(decoding: JSONValue.object(restored).serialized(), as: UTF8.self) == text)
        let now = try files.contents()
        for (name, data) in old where name != "meetings.json" {
            #expect(now[name.replacingOccurrences(of: "\(id)", with: "\(newID)")] == data, "\(name)")
        }
        for (name, data) in foreign where name != "meetings.json" { #expect(now[name] == data, "\(name)") }
        // The timings still belong to the transcript, and the run is still known.
        let recording = try #require(await library.recording(newID))
        #expect(recording.engineRun == run && recording.audioByteCount == Int64(TestLibrary.audio.count))
        #expect(try await library.transcript(for: newID)?.segments.map(\.text) == ["The roadmap ships.", "Agreed."])
        #expect(try String(contentsOf: await library.exportTranscript(newID, as: .vtt), encoding: .utf8).contains("roadmap"))
        #expect(files.deletedNames.isEmpty)
        // It goes with all its files again.
        try await library.delete(newID)
        #expect(try files.names { $0.contains("\(newID)") }.isEmpty)
    }

    @Test(arguments: ["ID", "file"]) func aTakenNameGivesTheRestoredRecordingAnother(_ what: String) async throws {
        let files = try TestLibrary()
        try await files.deletable()
        let (row, old) = (try files.rows()[0], try files.contents())
        try await files.open().delete(id)
        try takeAName(what, files)
        let foreign = try files.contents()
        let library = files.open()
        #expect(try await library.start().imported.isEmpty)
        let deleted = try #require(await library.recentlyDeleted().first)
        #expect(try await library.restore(deleted.id).rawValue == "\(id)_1")
        #expect(try await library.recordings().count == (what == "ID" ? 2 : 1))
        try await expectRenamed(files, row, old, foreign: foreign)
    }

    @Test(arguments: ["ID", "file"], restoreSteps) func aCrashWhileRestoringUnderAnotherName(_ what: String, _ step: LibraryStep) async throws {
        let files = try TestLibrary()
        try await files.deletable()
        let (row, old) = (try files.rows()[0], try files.contents())
        try await files.open().delete(id)
        try takeAName(what, files)
        let foreign = try files.contents()
        let library = try await files.crash(at: step) { library in
            _ = try await library.restore(#require(await library.recentlyDeleted().first?.id))
        }
        let report = try await library.start()
        #expect(report.imported.isEmpty && report.problems.isEmpty)
        if step != .metadataSaved {
            #expect(try files.contents() == foreign)
            let deleted = try #require(await library.recentlyDeleted().first)
            #expect(try await library.restore(deleted.id).rawValue == "\(id)_1")
        }
        try await expectRenamed(files, row, old, foreign: foreign)
    }

    // MARK: Crashes

    @Test(arguments: moveSteps, [true, false]) func aCrashWhileMovingLeavesAllOrNothing(_ step: LibraryStep, others: Bool) async throws {
        let files = try TestLibrary()
        try await files.deletable(others: others)
        let before = try files.contents()
        _ = try await files.crash(at: step) { try await $0.delete(id) }
        let isDeleted = step == .metadataSaved
        for _ in 0..<2 {
            let library = files.open()
            let report = try await library.start()
            #expect(report.imported.isEmpty && report.problems.isEmpty)
            #expect(try await library.recording(id) != nil || isDeleted)
            #expect(try await library.recentlyDeleted().count == (isDeleted ? 1 : 0))
            #expect(files.copiesOfTheAudio() == (others ? 2 : 1))
        }
        if isDeleted {
            let library = files.open()
            try await library.restore(#require(await library.recentlyDeleted().first?.id))
        }
        #expect(try files.contents() == before)
        #expect(files.deletedNames.isEmpty)
    }

    @Test(arguments: restoreSteps, [true, false]) func aCrashWhileRestoringLeavesAllOrNothing(_ step: LibraryStep, others: Bool) async throws {
        let files = try TestLibrary()
        try await files.deletable(others: others)
        let before = try files.contents()
        try await files.open().delete(id)
        _ = try await files.crash(at: step) { library in
            _ = try await library.restore(#require(await library.recentlyDeleted().first?.id))
        }
        let isListed = step == .metadataSaved
        for _ in 0..<2 {
            let library = files.open()
            let report = try await library.start()
            #expect(report.imported.isEmpty && report.problems.isEmpty)
            #expect(try await library.recordings().count == (others ? 1 : 0) + (isListed ? 1 : 0))
            #expect(try await library.recentlyDeleted().count == (isListed ? 0 : 1))
            #expect(files.copiesOfTheAudio() == (others ? 2 : 1))
        }
        if !isListed {
            let library = files.open()
            #expect(try await library.restore(#require(await library.recentlyDeleted().first?.id)) == id)
        }
        #expect(try files.contents() == before)
        #expect(files.deletedNames.isEmpty)
    }

    /// The crash, and then the list is lost. The recording is whole in Recently Deleted.
    @Test(arguments: moveSteps.dropFirst().map { ("move", $0) } + restoreSteps.map { ("restore", $0) }, ["missing", "damaged", "empty"])
    func aListLostAfterACrashCostsNothing(_ crash: (kind: String, step: LibraryStep), _ list: String) async throws {
        let files = try TestLibrary()
        try await files.deletable()
        let before = try files.contents()
        if crash.kind == "restore" { try await files.open().delete(id) }
        _ = try await files.crash(at: crash.step) { library in
            if crash.kind == "move" { return try await library.delete(id) }
            _ = try await library.restore(#require(await library.recentlyDeleted().first?.id))
        }
        try files.loseTheList(list)
        let library = files.open()
        #expect(try await library.start().imported.isEmpty)
        #expect(files.copiesOfTheAudio() == 1)
        try await library.restore(#require(await library.recentlyDeleted().first?.id))
        #expect(try files.contents().filter { !$0.key.hasPrefix("meetings.corrupt") } == before)
    }

    @Test(arguments: removalSteps, ["one", "all", "purge"]) func aCrashWhileRemovingNeverLeavesHalf(_ step: LibraryStep, _ how: String) async throws {
        let files = try TestLibrary()
        try await files.deletable(others: true)
        try await files.open().delete(id)
        if how == "purge" {
            files.time.now += 30 * day
            #expect(try await files.open().purgeExpiredRecentlyDeleted() == 0)
            files.time.now += day
        }
        let library = try await files.crash(at: step) { library in
            switch how {
            case "one": try await library.deletePermanently(#require(await library.recentlyDeleted().first?.id))
            case "all": try await library.deleteAllRecentlyDeleted()
            default: _ = try await library.purgeExpiredRecentlyDeleted()
            }
        }
        #expect(try await library.start().problems.isEmpty)
        #expect(files.deletedNames.isEmpty)
        #expect(try await library.recentlyDeleted().isEmpty)
        #expect(try await library.recentlyDeletedByteCount() == 0)
        #expect(try await library.recordings().count == 1)
        #expect(files.copiesOfTheAudio() == 1)
    }

    /// An older copy of the list comes back, for example from a device backup.
    @Test func aRecordingThatIsListedAgainGetsItsFilesBack() async throws {
        let files = try TestLibrary()
        try await files.deletable()
        let before = try files.contents()
        try await files.open().delete(id)
        try #require(before["meetings.json"]).write(to: files["meetings.json"])
        let library = files.open()
        #expect(try await library.start().restoredFiles.count == fileCount)
        #expect(try files.contents() == before)
        #expect(try await library.recentlyDeleted().isEmpty)
    }

    /// A commit's note outlived the recording. It calls the audio a discarded copy when no
    /// recording lists it, which is so while a restore is under way.
    @Test func aLeftoverCommitNoteCostsNoRestoredFile() async throws {
        let files = try TestLibrary()
        try await files.deletable(others: true)
        try await files.open().delete(id)
        let intent = CommitIntent(sessionID: "session-1", recordingID: id.rawValue, audioName: "meeting_\(id).opus")
        try JSONEncoder().encode(intent).write(to: files[CommitIntent.fileName(sessionID: "session-1")])
        let library = files.open()
        files.failures.cut(at: .filesRestored)
        await #expect(throws: PowerCut.self) {
            // Written again after the library had settled it.
            let deleted = try #require(await library.recentlyDeleted().first)
            try JSONEncoder().encode(intent).write(to: files[CommitIntent.fileName(sessionID: "session-1")])
            try await library.restore(deleted.id)
        }
        files.failures.cut(at: nil)
        try JSONEncoder().encode(intent).write(to: files[CommitIntent.fileName(sessionID: "session-1")])
        let next = files.open()
        #expect(try await next.restore(#require(await next.recentlyDeleted().first?.id)) == id)
        #expect(try Data(contentsOf: await next.audioURL(for: id)) == TestLibrary.audio)
    }

    // MARK: Failures

    static let moveFailures: [@Sendable (String) -> Bool] = [
        { $0 == ".entry.json" },
        { !$0.hasPrefix("recordings/") && $0.hasSuffix("/meeting_\(id).opus") },
        { !$0.hasPrefix("recordings/") && $0.hasSuffix("/meeting_\(id).transcript-older.md") },
        { !$0.hasPrefix("recordings/") && !$0.hasPrefix("recently-deleted/") && $0.hasSuffix("/") },
        { $0 == "recordings/" },
        { $0 == "meetings.json" },
    ]

    @Test(arguments: moveFailures.indices) func aMoveThatFailsChangesNothing(_ index: Int) async throws {
        let files = try TestLibrary()
        try await files.deletable(others: true)
        let before = try files.contents()
        let library = files.open()
        files.failures.refuse(Self.moveFailures[index])
        await #expect(throws: LibraryError.self) { try await library.delete(id) }
        files.failures.refuse { _ in false }
        #expect(try files.contents() == before)
        #expect(try await library.recordings().count == 2)
        #expect(try await library.recentlyDeleted().isEmpty)
        #expect(files.deletedNames.isEmpty)
        try await library.delete(id)
        #expect(try await library.recentlyDeleted().count == 1)
    }

    static let restoreFailures: [@Sendable (String) -> Bool] = [
        { $0 == ".entry.json" },
        { $0 == "recordings/meeting_\(id).opus" },
        { $0 == "recordings/meeting_\(id).transcript-older.md" },
        { $0 == "recordings/" },
        { $0 == "meetings.json" },
    ]

    @Test(arguments: restoreFailures.indices) func aRestoreThatFailsChangesNothing(_ index: Int) async throws {
        let files = try TestLibrary()
        try await files.deletable(others: true)
        let whole = try files.contents()
        let library = files.open()
        try await library.delete(id)
        let before = try files.contents()
        let deleted = try await library.recentlyDeleted()
        files.failures.refuse(Self.restoreFailures[index])
        await #expect(throws: LibraryError.self) { try await library.restore(deleted[0].id) }
        files.failures.refuse { _ in false }
        #expect(try files.contents() == before)
        #expect(try await library.recentlyDeleted() == deleted)
        #expect(try await library.restore(deleted[0].id) == id)
        #expect(try files.contents() == whole)
    }

    @Test(arguments: [true, false]) func aRemovalThatFailsChangesNothing(atTheRename: Bool) async throws {
        let files = try TestLibrary()
        try await files.deletable()
        let library = files.open()
        try await library.delete(id)
        let deleted = try await library.recentlyDeleted()
        files.failures.refuse { atTheRename ? $0.contains("/.removing-") : $0 == "recently-deleted/" }
        await #expect(throws: LibraryError.self) { try await library.deletePermanently(deleted[0].id) }
        files.failures.refuse { _ in false }
        #expect(try await library.recentlyDeleted() == deleted)
        try await library.deletePermanently(deleted[0].id)
        #expect(files.deletedNames.isEmpty)
        await #expect(throws: LibraryError.notInRecentlyDeleted(deleted[0].id)) { try await library.deletePermanently(deleted[0].id) }
    }

    /// The files could not be put back after a failure. The recording is still listed, so
    /// it is not shown as deleted, and nothing can remove its files.
    @Test func aListedRecordingIsNeverRemoved() async throws {
        let files = try TestLibrary()
        try await files.deletable()
        let before = try files.contents()
        let library = files.open()
        files.failures.refuse { $0 == "meetings.json" || $0.hasPrefix("recordings/") }
        await #expect(throws: LibraryError.self) { try await library.delete(id) }
        await #expect(throws: LibraryError.self) { try await library.delete(id) }
        #expect(try await library.recentlyDeleted().isEmpty)
        let token = DeletedRecordingID(try #require(files.deletedNames.first))
        await #expect(throws: LibraryError.self) { try await library.deletePermanently(token) }
        await #expect(throws: LibraryError.self) { try await library.deletePermanently([token]) }
        files.time.now += 90 * day
        for _ in 0..<2 {
            #expect(try await library.purgeExpiredRecentlyDeleted() == 0)
            files.time.now += 2 * day
        }
        files.failures.refuse { _ in false }
        #expect(try await library.recordings().count == 1)
        #expect(try await library.recentlyDeleted().isEmpty)
        #expect(try files.contents() == before)
    }

    // MARK: Lost lists and damaged entries

    @Test(arguments: ["missing", "damaged", "empty"]) func aLostListRemovesNothing(_ list: String) async throws {
        let files = try TestLibrary()
        try await files.deletable(others: true)
        let library = files.open()
        try await library.delete(id)
        let bytes = try files.entryContents()
        try files.loseTheList(list)
        for _ in 0..<2 {
            let next = files.open()
            #expect(try await next.start().imported.count <= 1)
            #expect(try await next.recentlyDeleted().map(\.recording.id) == [id])
            #expect(try files.entryContents() == bytes)
        }
        let next = files.open()
        #expect(try await next.restore(#require(await next.recentlyDeleted().first?.id)) == id)
        #expect(try await next.transcript(for: id)?.segments.count == 2)
        #expect(try await next.recordings().count == 2)
    }

    @Test(arguments: ["{\"schemaVersion\": 2}", "[1", "", nil]) func anEntryThatIsNotUnderstoodIsKept(_ record: String?) async throws {
        let files = try TestLibrary()
        try await files.deletable()
        try await files.open().delete(id)
        let entry = files.directories.recentlyDeleted.appendingPathComponent(files.deletedNames[0])
        if let record { try Data(record.utf8).write(to: entry.appendingPathComponent(".entry.json")) } else {
            try FileManager.default.removeItem(at: entry.appendingPathComponent(".entry.json"))
        }
        let before = try files.entryContents()
        let library = files.open()
        #expect(try await library.start().problems.count == 1)
        #expect(try await library.recentlyDeleted().isEmpty)
        files.time.now += 90 * day
        #expect(try await library.purgeExpiredRecentlyDeleted() == 0)
        #expect(try await library.recentlyDeletedUnreadableCount() == 1)
        let token = DeletedRecordingID(files.deletedNames[0])
        await #expect(throws: LibraryError.self) { try await library.deletePermanently([token]) }
        #expect(try files.entryContents() == before)
        #expect(try await library.recentlyDeletedByteCount() > Int64(TestLibrary.audio.count))
    }

    /// While a record cannot be read, nobody knows which files of the recordings folder
    /// belong to it, so none is imported.
    @Test func nothingIsImportedWhileARecordCannotBeRead() async throws {
        let files = try TestLibrary()
        try await files.deletable(others: true)
        let before = try files.contents()
        try await files.open().delete(id)
        _ = try await files.crash(at: .filesRestored) { library in
            _ = try await library.restore(#require(await library.recentlyDeleted().first?.id))
        }
        let record = files.directories.recentlyDeleted.appendingPathComponent(files.deletedNames[0]).appendingPathComponent(".entry.json")
        chmod(record.path, 0)
        #expect(try await files.open().start().imported.isEmpty)
        chmod(record.path, 0o644)
        let library = files.open()
        #expect(try await library.start().imported.isEmpty)
        #expect(try await library.restore(#require(await library.recentlyDeleted().first?.id)) == id)
        #expect(try files.contents() == before)
    }

    @Test func anEntryWithAMissingFileIsReportedAndCanBeRestored() async throws {
        let files = try TestLibrary()
        try await files.deletable()
        try await files.open().delete(id)
        let entry = files.directories.recentlyDeleted.appendingPathComponent(files.deletedNames[0])
        try FileManager.default.removeItem(at: entry.appendingPathComponent("meeting_\(id).speakers.json"))
        let library = files.open()
        #expect(try await library.start().problems.count == 1)
        #expect(try await library.restore(#require(await library.recentlyDeleted().first?.id)) == id)
        #expect(try Data(contentsOf: await library.audioURL(for: id)) == TestLibrary.audio)
    }

    // MARK: A capture that is still there

    @Test(arguments: [true, false]) func aLeftoverCaptureStaysDeleted(noteLost: Bool) async throws {
        let files = try TestLibrary()
        let capture = try files.capture()
        _ = try await files.open().commit(capture)
        try await files.open().delete(id)
        if noteLost { try files.write("not a list", to: ".deleted-captures.json") }
        func expectRefused() async throws {
            let library = files.open()
            #expect(try await library.recordingID(forCapture: capture.sessionID) == .deleted)
            await #expect(throws: LibraryError.self) { try await library.commit(capture) }
            #expect(try await library.recordings().isEmpty)
        }
        try await expectRefused()
        let library = files.open()
        try await library.deletePermanently(#require(await library.recentlyDeleted().first?.id))
        try await expectRefused()
        try await expectRefused()
    }

    // MARK: Removing for good, and the storage

    @Test func deletingAllGoesOnAfterOneThatCannotBeRemoved() async throws {
        let files = try TestLibrary()
        let library = files.open()
        for number in 0..<3 {
            let new = try await library.commit(files.capture("s\(number)", at: TestLibrary.clock - Double(number)))
            try await library.delete(new)
        }
        let stuck = try await library.recentlyDeleted()[1]
        #expect(chflags(files.entry(stuck.id).path, UInt32(UF_IMMUTABLE)) == 0)
        defer { chflags(files.entry(stuck.id).path, 0) }
        await #expect(throws: LibraryError.self) { try await library.deleteAllRecentlyDeleted() }
        #expect(try await library.recentlyDeleted() == [stuck])
        #expect(files.deletedNames == [stuck.id.rawValue])
        chflags(files.entry(stuck.id).path, 0)
        try await library.deleteAllRecentlyDeleted()
        #expect(files.deletedNames.isEmpty)
        // Nothing to do is no failure.
        try await library.deleteAllRecentlyDeleted()
    }

    /// The removal is decided, and one file does not go yet.
    @Test func whatCouldNotBeRemovedCountsAndGoesLater() async throws {
        let files = try TestLibrary()
        try await files.deletable()
        let library = files.open()
        #expect(try await library.recentlyDeletedByteCount() == 0)
        try await library.delete(id)
        let deleted = try #require(await library.recentlyDeleted().first)
        let record = try Data(contentsOf: files.entry(deleted.id).appendingPathComponent(".entry.json"))
        #expect(try await library.recentlyDeletedByteCount() == deleted.byteCount + Int64(record.count))
        let audio = files.entry(deleted.id).appendingPathComponent("meeting_\(id).opus")
        #expect(chflags(audio.path, UInt32(UF_IMMUTABLE)) == 0)
        try await library.deletePermanently(deleted.id)
        #expect(try await library.recentlyDeleted().isEmpty)
        #expect(try await library.recentlyDeletedByteCount() == Int64(TestLibrary.audio.count))
        let left = files.directories.recentlyDeleted.appendingPathComponent(try #require(files.deletedNames.first))
        chflags(left.appendingPathComponent("meeting_\(id).opus").path, 0)
        try await library.purgeExpiredRecentlyDeleted()
        #expect(try await library.recentlyDeletedByteCount() == 0)
        #expect(files.deletedNames.isEmpty)
    }

    @Test(arguments: [true, false]) func theBackupChoiceIsTheSameForDeletedRecordings(included: Bool) async throws {
        let files = try TestLibrary()
        try await files.deletable()
        let library = files.open()
        func isExcluded() throws -> Bool? {
            var url = files.directories.recentlyDeleted
            url.removeAllCachedResourceValues()
            return try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        }
        try await library.setIncludedInDeviceBackup(included)
        #expect(try isExcluded() == !included)
        // As if a file operation had reset it. Each change sets it again.
        func reset() throws {
            var url = files.directories.recentlyDeleted
            var values = URLResourceValues()
            values.isExcludedFromBackup = included
            try url.setResourceValues(values)
        }
        try reset()
        try await library.delete(id)
        #expect(try isExcluded() == !included)
        try reset()
        try await library.restore(#require(await library.recentlyDeleted().first?.id))
        #expect(try isExcluded() == !included)
        try await library.delete(id)
        try reset()
        try await library.deleteAllRecentlyDeleted()
        #expect(try isExcluded() == !included)
    }
}

private extension TestLibrary {
    /// Every file of Recently Deleted with its bytes.
    func entryContents() throws -> [String: Data] {
        var found: [String: Data] = [:]
        for name in deletedNames {
            let folder = directories.recentlyDeleted.appendingPathComponent(name)
            for file in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
                found["\(name)/\(file)"] = try Data(contentsOf: folder.appendingPathComponent(file))
            }
        }
        return found
    }
}

/// Each launch is a new library, as on a device.
@Suite struct RecentlyDeletedClockTests {
    private func deleted() async throws -> TestLibrary {
        let files = try TestLibrary()
        try await files.deletable()
        try await files.open().delete(id)
        return files
    }

    private func purge(_ files: TestLibrary, at time: Date) async throws -> Int {
        files.time.now = time
        return try await files.open().purgeExpiredRecentlyDeleted()
    }

    private func shown(_ files: TestLibrary) async throws -> DeletedRecording? { try await files.open().recentlyDeleted().first }

    private let start = TestLibrary.clock

    @Test func itGoesAfterThirtyDaysAndASecondCheck() async throws {
        let files = try await deleted()
        #expect(try await purge(files, at: start + 30 * day - 1) == 0)
        #expect(try await shown(files)?.isDue == false)
        // Due from here, and seen for the first time.
        #expect(try await purge(files, at: start + 30 * day) == 0)
        #expect(try await shown(files)?.isDue == true)
        #expect(try await purge(files, at: start + 31 * day - 1) == 0)
        #expect(try await purge(files, at: start + 31 * day) == 1)
        #expect(try await shown(files) == nil)
        #expect(files.deletedNames.isEmpty)
    }

    /// The app was not opened for a long time.
    @Test func theFirstCheckNeverRemoves() async throws {
        let files = try await deleted()
        #expect(try await purge(files, at: start + 400 * day) == 0)
        #expect(try await purge(files, at: start + 400 * day) == 0)
        #expect(try await purge(files, at: start + 401 * day) == 1)
    }

    @Test func aClockThatWasFarAheadForADayDestroysNothing() async throws {
        let files = try await deleted()
        #expect(try await purge(files, at: start + 3650 * day) == 0)
        #expect(try await shown(files)?.isDue == true)
        // Right again. The first sighting no longer counts.
        #expect(try await purge(files, at: start + 2 * day) == 0)
        #expect(try await shown(files)?.isDue == false)
        #expect(try await purge(files, at: start + 3652 * day) == 0)
        #expect(try await shown(files) != nil)
    }

    /// Still past its time, but earlier than the check that wrote it down.
    @Test func aSightingFromTheFutureDoesNotCount() async throws {
        let files = try await deleted()
        #expect(try await purge(files, at: start + 100 * day) == 0)
        #expect(try await purge(files, at: start + 40 * day) == 0)
        #expect(try await purge(files, at: start + 101 * day) == 0)
        #expect(try await purge(files, at: start + 102 * day) == 1)
    }

    /// The clock was a year ahead when the user deleted.
    @Test(arguments: [true, false]) func aDateInTheFutureCountsFromTheFirstCheck(byTheList: Bool) async throws {
        let files = try TestLibrary()
        try await files.deletable()
        files.time.now = start + 365 * day
        try await files.open().delete(id)
        files.time.now = start
        if byTheList { _ = try await shown(files) } else { #expect(try await purge(files, at: start) == 0) }
        files.time.now = start + day
        #expect(try await shown(files)?.deletedAt == start)
        #expect(try await shown(files)?.removalDate == start + 30 * day)
        #expect(try await purge(files, at: start + 30 * day) == 0)
        #expect(try await purge(files, at: start + 31 * day) == 1)
    }

    @Test func aClockSetBackNeverRemovesEarly() async throws {
        let files = try await deleted()
        #expect(try await purge(files, at: start - 1000 * day) == 0)
        #expect(try await shown(files)?.isDue == false)
        // Right again: the time runs from the real date, not from the early one.
        for time in [start + day, start + 2 * day, start + 3 * day] {
            #expect(try await purge(files, at: time) == 0)
            #expect(try await shown(files)?.deletedAt == start)
            #expect(try await shown(files)?.isDue == false)
        }
        #expect(try await purge(files, at: start + 30 * day) == 0)
        #expect(try await purge(files, at: start + 31 * day) == 1)
    }

    @Test func aCrashAfterTheFirstSighting() async throws {
        let files = try await deleted()
        files.time.now = start + 30 * day
        let library = try await files.crash(at: .removalNoted) { _ = try await $0.purgeExpiredRecentlyDeleted() }
        #expect(try await library.purgeExpiredRecentlyDeleted() == 0)
        #expect(try await library.recentlyDeleted().first?.isDue == true)
        #expect(try await purge(files, at: start + 31 * day) == 1)
    }

    /// On a full disk the sighting cannot be written, and without it nothing is removed.
    @Test func aSightingThatCannotBeWrittenRemovesNothing() async throws {
        let files = try await deleted()
        files.failures.refuse { $0 == ".entry.json" }
        for number in 30..<34 { #expect(try await purge(files, at: start + Double(number) * day) == 0) }
        files.failures.refuse { _ in false }
        #expect(try await purge(files, at: start + 40 * day) == 0)
        #expect(try await purge(files, at: start + 41 * day) == 1)
    }

    @Test func onlyWhatIsPastItsTimeGoes() async throws {
        let files = try await deleted()
        files.time.now = start + 10 * day
        let library = files.open()
        try await library.delete(library.commit(files.capture("later")))
        #expect(try await purge(files, at: start + 30 * day) == 0)
        #expect(try await purge(files, at: start + 35 * day) == 1)
        #expect(try await files.open().recentlyDeleted().map(\.deletedAt) == [start + 10 * day])
    }
}
