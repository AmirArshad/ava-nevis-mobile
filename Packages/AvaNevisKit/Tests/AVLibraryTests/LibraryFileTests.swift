import AVCore
@testable import AVLibrary
import Foundation
import Testing

@Suite struct DesktopLibraryTests {
    let id = RecordingID("20260302_101500")

    @Test func aDesktopRecordIsRead() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        let before = try Data(contentsOf: files["meetings.json"])
        let library = files.open()
        let recording = try #require(await library.recordings().first)
        #expect(recording.id == id)
        #expect(recording.title == "Roadmap sync")
        #expect(recording.duration == 11)
        #expect(recording.tag == "interview")
        #expect(recording.transcription == .completed)
        #expect(recording.engineRun?.engineLabel == "Whisper small")
        #expect(recording.engineRun?.actualCompute == "cuda")
        // A desktop path means nothing here: the file is found by its name.
        #expect(try await library.audioURL(for: id) == files["meeting_\(id).opus"])
        #expect(try Data(contentsOf: files["meetings.json"]) == before)
    }

    /// An empty answer would let the next save write over the whole list.
    @Test func aListThatCannotBeLookedUpIsNotAnEmptyOne() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        let library = files.open()
        #expect(try await library.recordings().count == 1)
        let folder = files["meetings.json"].deletingLastPathComponent().path
        chmod(folder, 0)
        defer { chmod(folder, 0o755) }
        await #expect(throws: (any Error).self) { try await library.recordings() }
        chmod(folder, 0o755)
        #expect(try await library.recordings().map(\.id) == [id])
    }

    @Test func renamingChangesOnlyTheTitle() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        let names = try files.names()
        try await files.open().rename(id, to: "  New\n title  ")
        #expect(try files.text("meetings.json") == "[\n\(desktopRecord(title: "New title"))\n]")
        #expect(try files.names() == names)
    }

    @Test func savingATranscriptKeepsEveryFieldItDoesNotOwn() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        let before = try files.rows()[0]
        let library = files.open()
        try await library.save(transcript([(0, 5, "New words.")]), for: id, choosing: .replace)
        let after = try files.rows()[0]
        for key in ["id", "title", "date", "duration", "durationSeconds", "audioPath", "tag", "transcriptionRequest",
                    "speakerNames", "tags", "futureField"] {
            #expect(after[key] == before[key] && after[key] != nil, "\(key)")
        }
        // The summary says itself which transcript it was made from. Speaker count, names
        // and segment file belong to the old transcript, whether the new one has labels or not.
        let ai = try #require(after["ai"]?.objectValue)
        #expect(ai["summary"] != nil && ai["summary"] == before["ai"]?.objectValue?["summary"])
        #expect(ai["diarization"] == nil)
        // The desktop's device of the old run is not true for the new one.
        #expect(after["transcriptionDevice"] == nil && after["transcriptionComputeType"] == nil)
        #expect(after["transcriptionResult"] == RecordMapping.unknownResult)
        #expect(after["transcriptionEngine"] == .string("parakeet"))
        #expect(after["model"] == .string("parakeet-tdt-0.6b-v3-coreml"))
        #expect(try await library.recording(id)?.engineRun == run)
        // The replaced transcript and both of its timing files are gone, the rest stays.
        #expect(!files.exists("meeting_\(id).md") && !files.exists("meeting_\(id).captions.json"))
        #expect(files.exists("meeting_\(id).summary.md") && files.exists("meeting_\(id).speakers.json"))
    }

    @Test(arguments: ["\"999999999999999999:00\"", "\"9223372036854775807:59:59\"", "1e300"])
    func anImpossibleLengthIsReadAndNeverCrashes(_ length: String) async throws {
        let files = try TestLibrary()
        let field = length.hasPrefix("\"") ? "\"duration\": \(length)" : "\"durationSeconds\": \(length)"
        try files.seedDesktop([desktopRecord()
            .replacingOccurrences(of: "\"duration\": \"0:11\"", with: field)
            .replacingOccurrences(of: "\"durationSeconds\": 11.0", with: "\"other\": 0")])
        let library = files.open()
        let duration = try #require(await library.recording(id)?.duration)
        #expect(duration > 1e6 && duration < 1e12)
        #expect(try await library.transcript(for: id)?.duration == duration)
        // The stored value is not touched.
        try await library.rename(id, to: "B")
        #expect(try files.text("meetings.json").contains(length))
    }

    /// The desktop transcribes again later and keeps this app's keys.
    @Test func anOldRunIsNotShownForANewerDesktopTranscript() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        try await files.open().save(transcript([(0, 5, "Phone.")]), for: id, choosing: .replace)
        var row = try files.rows()[0]
        row["transcriptPath"] = .string("/x/meeting_\(id).transcript-desktop.md")
        row["transcriptionEngine"] = .string("qwen3-asr")
        row["model"] = .string("qwen3-asr-1.7b")
        try files.write(desktopTranscript, to: "meeting_\(id).transcript-desktop.md")
        try LibraryContents.serialize([row]).write(to: files["meetings.json"])
        #expect(try await files.open().recording(id)?.engineRun?.engineLabel == "Qwen3-ASR 1.7B")
    }

    @Test func titlesAreChecked() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        let library = files.open()
        for title in ["", " \n\t ", "\u{200B}", String(repeating: "a", count: 201)] {
            await #expect(throws: LibraryError.invalidTitle) { try await library.rename(id, to: title) }
        }
        try await library.rename(id, to: String(repeating: "ب", count: 200))
        await #expect(throws: LibraryError.notFound(RecordingID("x"))) { try await library.rename(RecordingID("x"), to: "a") }
    }

    @Test func tagsAreSetAndCleared() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        let library = files.open()
        try await library.setTag("Voice Memo", for: id)
        #expect(try await library.recording(id)?.tag == "voice-note")
        await #expect(throws: InvalidRecordingTag(value: "secret")) { try await library.setTag("secret", for: id) }
        try await library.setTag(nil, for: id)
        #expect(try await library.recording(id)?.tag == nil)
        #expect(try files.rows()[0]["tag"] == .null)
    }

    /// A tag this version does not know must not keep a recording from being saved.
    @Test(arguments: [("lecture", "lecture"), (nil, nil), ("of-a-newer-app", nil)] as [(String?, String?)])
    func aCaptureBringsItsTag(_ given: String?, _ saved: String?) async throws {
        let files = try TestLibrary()
        let library = files.open()
        var capture = try files.capture()
        capture.tag = given
        let id = try await library.commit(capture)
        #expect(try await library.recording(id)?.tag == saved)
    }

    @Test func statusChangesTouchNoFiles() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        let names = try files.names()
        let library = files.open()
        let request = TranscriptionRequest(engine: .appleSpeech, language: "de-CH")
        try await library.markTranscriptionPending(id, request: request)
        var recording = try #require(await library.recording(id))
        #expect(recording.transcription == .pending)
        #expect(recording.transcriptionRequest == request)
        #expect(recording.engineRun?.engineLabel == "Whisper small")
        try await library.markTranscriptionFailed(id, code: "ENGINE_FAILED", message: "It\nbroke.")
        recording = try #require(await library.recording(id))
        #expect(recording.transcription == .failed(code: "ENGINE_FAILED", message: "It broke."))
        #expect(recording.transcriptionRequest == request)
        #expect(try await library.transcript(for: id)?.segments.count == 2)
        #expect(try files.names() == names)
    }

    @Test func newestFirst() async throws {
        let files = try TestLibrary()
        let library = files.open()
        for offset in [0, 200, -100] {
            _ = try await library.commit(files.capture("s\(offset)", at: TestLibrary.clock.addingTimeInterval(Double(offset))))
        }
        let dates = try await library.recordings().map(\.date)
        #expect(dates == dates.sorted(by: >) && dates.count == 3)
    }

    @Test func changesAreAnnounced() async throws {
        let files = try TestLibrary()
        let library = files.open()
        let stream = await library.changes()
        let id = try await library.commit(files.capture())
        try await library.rename(id, to: "A")
        try await library.rename(id, to: "A")
        try await library.delete(id)
        var seen: [LibraryChange] = []
        for await change in stream {
            seen.append(change)
            if change == .deleted(id) { break }
        }
        #expect(seen == [.reloaded, .added(id), .updated(id), .deleted(id)])
    }

    /// A page that is busy reading hours of text hears of all of them afterwards.
    @Test func noChangeIsLostWhileNobodyListens() async throws {
        let files = try TestLibrary()
        let library = files.open()
        let stream = await library.changes()
        let id = try await library.commit(files.capture())
        for number in 0..<100 { try await library.rename(id, to: "Name \(number)") }
        try await library.delete(id)
        var seen: [LibraryChange] = []
        for await change in stream {
            seen.append(change)
            if change == .deleted(id) { break }
        }
        #expect(seen == [.reloaded, .added(id)] + Array(repeating: .updated(id), count: 100) + [.deleted(id)])
    }
}

@Suite struct DamagedLibraryTests {
    static let sound = desktopRecord()
    /// Each kind of damage, and the IDs that must be left.
    static let cases: [(name: String, file: String, ids: [String])] = [
        ("not a list", "{\"meetings\": [\(sound)]}", ["20260302_101500"]),
        ("not objects", "[1, \(sound), \"x\", null]", ["20260302_101500"]),
        ("no ID", "[\(sound), {\"title\": \"A\", \"audioPath\": \"/r/meeting_20260101_080000.opus\"}]",
         ["20260302_101500", "20260101_080000"]),
        ("repeated ID", "[\(sound), {\"id\": \"20260302_101500\", \"audioPath\": \"/r/other.opus\"}]",
         ["20260302_101500", "recovered"]),
        ("same recording twice", "[\(sound), \(sound)]", ["20260302_101500"]),
    ]

    @Test(arguments: cases.indices)
    func soundRowsAreKept(_ index: Int) async throws {
        let files = try TestLibrary()
        try files.seedFiles("20260302_101500")
        let damaged = Self.cases[index]
        try files.write(damaged.file, to: "meetings.json")
        let library = files.open()
        let report = try await library.start()
        let backup = try #require(report.damage?.backupName)
        #expect(backup == "meetings.corrupt.20261225_153000.json")
        #expect(try files.text(backup) == damaged.file)
        let ids = try await library.recordings().map(\.id.rawValue)
        #expect(ids.count == damaged.ids.count)
        for id in damaged.ids { #expect(ids.contains { $0.hasPrefix(id) }, "\(damaged.name): \(id)") }
        // The kept row is whole, and the repaired file is sound at the next launch.
        let kept = try #require(files.rows().first { $0["id"] == .string("20260302_101500") })
        #expect(try kept == JSONValue.parse(Data(Self.sound.utf8)).value.objectValue)
        #expect(try await files.open().start().damage == nil)
        #expect(try files.names { $0.hasPrefix("meetings.corrupt") }.count == 1)
    }

    @Test func invalidJSONIsBackedUpAndTheFilesAreListedAgain() async throws {
        let files = try TestLibrary()
        try files.seedFiles("20260302_101500")
        let bytes = Data("[\(Self.sound)".utf8.dropLast(40)) + Data([0xFF, 0x00])
        try bytes.write(to: files["meetings.json"])
        let library = files.open()
        let report = try await library.start()
        #expect(report.damage?.recordingsKept == 0)
        #expect(try Data(contentsOf: files[#require(report.damage?.backupName)]) == bytes)
        #expect(report.imported == [RecordingID("20260302_101500")])
        #expect(try await library.transcript(for: RecordingID("20260302_101500"))?.segments.count == 2)
    }

    @Test func withoutABackupTheFileIsLeftAlone() async throws {
        let files = try TestLibrary()
        try files.seedFiles("20260302_101500")
        let damaged = "[1, \(Self.sound)]"
        try files.write(damaged, to: "meetings.json")
        files.failures.refuse { $0.hasPrefix("meetings.corrupt") }
        let library = files.open()
        #expect(try await library.start().damage?.backupName == nil)
        #expect(try await library.recordings().count == 1)
        await #expect(throws: LibraryError.self) { try await library.rename(RecordingID("20260302_101500"), to: "B") }
        await #expect(throws: LibraryError.self) { try await library.commit(files.capture()) }
        #expect(try files.text("meetings.json") == damaged)
        // Once the disk takes the backup, saving works again.
        files.failures.refuse { _ in false }
        try await library.rename(RecordingID("20260302_101500"), to: "B")
        #expect(try files.names { $0.hasPrefix("meetings.corrupt") }.count == 1)
        #expect(await library.damageReport()?.backupName != nil)
    }

    /// Behind the first unlock the file is there but cannot be read.
    @Test func anUnreadableLibraryIsNotAnEmptyOne() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        chmod(files["meetings.json"].path, 0)
        defer { chmod(files["meetings.json"].path, 0o644) }
        let library = files.open()
        await #expect(throws: (any Error).self) { try await library.recordings() }
        await #expect(throws: (any Error).self) { try await library.commit(files.capture()) }
        chmod(files["meetings.json"].path, 0o644)
        #expect(try await library.recordings().count == 1)
        #expect(try files.names { $0.hasPrefix("meetings.corrupt") }.isEmpty)
    }

    /// A real refusal by the file system, not a simulated one.
    @Test func aReadOnlyFolderLeavesTheOldFile() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        let library = files.open()
        try await library.start()
        let before = try Data(contentsOf: files["meetings.json"])
        chmod(files.directories.recordings.path, 0o555)
        defer { chmod(files.directories.recordings.path, 0o755) }
        let id = RecordingID("20260302_101500")
        await #expect(throws: LibraryError.self) { try await library.rename(id, to: "B") }
        await #expect(throws: LibraryError.self) { try await library.delete(id) }
        await #expect(throws: LibraryError.self) { try await library.saveTranscript(transcript([(0, 1, "x")]), for: id) }
        #expect(try Data(contentsOf: files["meetings.json"]) == before)
        #expect(try await library.recording(id)?.title == "Roadmap sync")
    }
}
