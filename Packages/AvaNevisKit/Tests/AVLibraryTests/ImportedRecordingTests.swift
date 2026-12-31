import AVCore
@testable import AVLibrary
import Foundation
import Testing

private extension TestLibrary {
    func imported(
        _ id: String = "import-1", title: String = "Interview", audioOnly: Bool = false,
        request: TranscriptionRequest? = TranscriptionRequest(engine: .parakeetV3, language: "de")
    ) throws -> FinishedImport {
        let folder = directories.importStaging.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("audio.opus")
        try Self.audio.write(to: file)
        return FinishedImport(
            id: ImportID(rawValue: id), audioFile: file, importedAt: Self.clock, duration: 125.5, kind: .video, title: title,
            audioOnly: audioOnly, transcription: request
        )
    }
}

private let audioName = "meeting_20261225_153000.opus"

/// What comes from a file is saved on the same way as a capture. `CommitTests` has the rest.
@Suite struct ImportedRecordingTests {
    let files = try! TestLibrary()

    @Test func anImportBecomesARecording() async throws {
        let imported = try files.imported()
        let saved = try await files.open().commit(imported)
        let library = files.open()
        let recording = try #require(await library.recording(saved.id))
        #expect(recording == saved)
        #expect(recording.id.rawValue == "20261225_153000")
        #expect(recording.title == "Interview")
        #expect(recording.date == TestLibrary.clock)
        #expect(recording.duration == 125.5)
        #expect(recording.importedFrom == .video)
        #expect(recording.transcription == .pending)
        #expect(recording.transcriptionRequest == imported.transcription)
        #expect(recording.audioByteCount == Int64(TestLibrary.audio.count))
        #expect(recording.gaps.isEmpty && recording.markers.isEmpty && recording.inputName == nil && recording.endReason == nil)
        #expect(try Data(contentsOf: await library.audioURL(for: saved.id)) == TestLibrary.audio)
        #expect(try Data(contentsOf: imported.audioFile) == TestLibrary.audio, "the staged file is only copied")
        #expect(try await library.recording(importedAs: imported.id) == recording)
        #expect(try await library.recording(importedAs: ImportID()) == nil)

        let row = try files.rows()[0]
        #expect(row["captureInfo"] == nil)
        #expect(row["importInfo"] == .object(JSONObject([
            ("id", .string("import-1")), ("source", .string("video")), ("audioBytes", .int(TestLibrary.audio.count)),
            ("audioSha256", .string(try DurableFile.sha256(of: imported.audioFile))),
        ])))
        #expect(try files.text("meeting_20261225_153000.md").contains("Transcription pending"))
        #expect(await library.attention() == LibraryAttention())
    }

    @Test func aCaptureHasNoImportInIt() async throws {
        let library = files.open()
        let id = try await library.commit(files.capture())
        #expect(try await library.recording(id)?.importedFrom == nil)
        #expect(try files.rows()[0]["importInfo"] == nil)
    }

    @Test func audioOnly() async throws {
        let recording = try await files.open().commit(files.imported(audioOnly: true))
        #expect(recording.audioOnly)
        #expect(recording.transcriptionRequest == TranscriptionRequest(engine: .parakeetV3, language: "de"))
        #expect(TranscriptMarkdown.note(in: try files.text("meeting_\(recording.id).md")) == .audioOnly)
    }

    static let family = "👨‍👩‍👧"

    @Test(arguments: [
        ("  A\ttitle\n of\u{7} two  lines ", "A title of two lines"), ("گفتگوی اول", "گفتگوی اول"),
        ("", nil), (" \n\t", nil), ("\u{200B}\u{200E}", nil), ("\u{0}\u{1B}", nil),
        (String(repeating: "x", count: 201), String(repeating: "x", count: 200)),
        (String(repeating: family, count: 300), String(repeating: family, count: 200)),
        (String(repeating: "x", count: 199) + " y", String(repeating: "x", count: 199)),
    ] as [(String, String?)])
    func titles(_ title: String, _ expected: String?) async throws {
        let library = files.open()
        let recording = try await library.commit(files.imported(title: title))
        #expect(recording.title == expected ?? "Recording 2026-12-25 15:30")
        // It passes as one typed by hand.
        try await library.rename(recording.id, to: recording.title)
        #expect(try await library.recording(recording.id)?.title == recording.title)
    }

    @Test func aSecondCommitAddsNothing() async throws {
        let library = files.open(), imported = try files.imported()
        let first = try await library.commit(imported)
        try await library.rename(first.id, to: "Kept")
        #expect(try await library.commit(imported).title == "Kept")
        #expect(try await files.open().commit(imported).id == first.id)
        #expect(try files.rows().count == 1)
        #expect(try files.names().count == 3)

        try FileManager.default.removeItem(at: files[audioName])
        #expect(try await library.commit(imported).id == first.id)
        #expect(try Data(contentsOf: await library.audioURL(for: first.id)) == TestLibrary.audio, "missing audio comes back")
    }

    /// The same text as a capture's session ID stands for something else.
    @Test func importsAndCapturesDoNotMix() async throws {
        let library = files.open()
        let captured = try await library.commit(files.capture("same"))
        let imported = try await library.commit(files.imported("same"))
        #expect(imported.id != captured)
        #expect(try await library.recordings().count == 2)
        #expect(try await library.recordingID(forCapture: CaptureSessionID(rawValue: "same")) == .saved(captured))
        #expect(try await library.recording(importedAs: ImportID(rawValue: "same"))?.id == imported.id)
    }

    /// The staged file is still there, as after a crash. The copy never becomes a recording,
    /// and goes at the next launch when the list can be trusted, else when the importer asks.
    @Test(arguments: [LibraryStep.commitStarted, .audioCopied, .audioInPlace, .noteWritten, .metadataSaved], [true, false])
    func aSaveCutOffIsNeverImported(_ step: LibraryStep, otherRecordingsExist: Bool) async throws {
        if otherRecordingsExist { _ = try await files.open().commit(files.capture("earlier", at: TestLibrary.clock - 3_600)) }
        let others = otherRecordingsExist ? 1 : 0
        let imported = try files.imported()
        files.failures.cut(at: step)
        await #expect(throws: PowerCut.self) { try await files.open().commit(imported) }
        files.failures.cut(at: nil)

        let isSaved = step == .metadataSaved
        for _ in 0..<2 {
            let library = files.open()
            #expect(try await library.start().imported.isEmpty)
            #expect(try await library.recordings().count == others + (isSaved ? 1 : 0))
            #expect(try await (library.recording(importedAs: imported.id) != nil) == isSaved)
        }
        if !isSaved, otherRecordingsExist { #expect(!files.exists(audioName)) }

        let library = files.open()
        try await library.forgetUnfinishedImport(imported.id)
        #expect(files.exists(audioName) == isSaved)
        #expect(try files.hidden().isEmpty)
        #expect(try files.names { $0.hasPrefix("meeting_") && $0.hasSuffix(".opus") }.count == others + (isSaved ? 1 : 0))
        #expect(await library.attention() == LibraryAttention())
    }

    /// The list may have named it, and nobody can tell now.
    @Test func whileTheListIsDamagedTheAudioStays() async throws {
        let imported = try files.imported()
        files.failures.cut(at: .metadataSaved)
        await #expect(throws: PowerCut.self) { try await files.open().commit(imported) }
        files.failures.cut(at: nil)
        try Data("{ not a list".utf8).write(to: files["meetings.json"])
        let library = files.open()
        try await library.start()
        await #expect(throws: LibraryError.self) { try await library.forgetUnfinishedImport(imported.id) }
        #expect(try Data(contentsOf: files[audioName]) == TestLibrary.audio)
    }

    @Test(arguments: ["meetings.json", "meeting_20261225_153000.md", ".\(audioName).copying"])
    func aRefusedWriteLeavesNothing(_ name: String) async throws {
        let library = files.open(), imported = try files.imported()
        try await library.start()
        files.failures.refuse { $0 == name }
        await #expect(throws: LibraryError.self) { try await library.commit(imported) }
        files.failures.refuse { _ in false }
        try await library.forgetUnfinishedImport(imported.id)
        #expect(try await library.recordings().isEmpty)
        #expect(try files.names { $0.contains("meeting_") }.isEmpty)
        #expect(try files.hidden().isEmpty)
    }

    @Test func deletedAndRestored() async throws {
        let library = files.open(), imported = try files.imported()
        let recording = try await library.commit(imported)
        try await library.delete(recording.id)
        for again in [library, files.open()] {
            await #expect(throws: LibraryError.self) { try await again.commit(imported) }
            try await again.forgetUnfinishedImport(imported.id)
            #expect(try await again.recordings().isEmpty)
        }
        let deleted = try #require(await library.recentlyDeleted().first)
        #expect(deleted.recording == recording)
        #expect(try await files.open().restore(deleted.id) == recording.id)
        #expect(try await files.open().recording(importedAs: imported.id) == recording)
        #expect(try Data(contentsOf: files[audioName]) == TestLibrary.audio)
    }

    @Test func deletedForGood() async throws {
        let library = files.open(), imported = try files.imported()
        let recording = try await library.commit(imported)
        try await library.delete(recording.id)
        try await library.deleteAllRecentlyDeleted()
        await #expect(throws: LibraryError.self) { try await library.commit(imported) }
        #expect(try await library.recordings().isEmpty)
        #expect(try files.names { $0.contains("meeting_") }.isEmpty)
    }

    /// The rest of the app treats it as any other recording.
    @Test func transcribedSearchedAndExported() async throws {
        let library = files.open()
        let id = try await library.commit(files.imported()).id
        try await library.markTranscriptionFailed(id, code: "X", message: "no")
        try await library.markTranscriptionPending(id, request: TranscriptionRequest(engine: .parakeetV3, language: nil))
        #expect(try await library.recording(id)?.transcription == .pending)
        try await library.saveTranscript(transcript([(0, 5, "The quarterly roadmap")]), for: id)
        #expect(try await library.recording(id)?.transcription == .completed)
        #expect(try await library.search("roadmap").hits.map(\.recordingID) == [id])
        #expect(try await library.search("Interview").hits.map(\.recordingID) == [id])
        let export = try await library.exportTranscript(id, as: .markdown)
        #expect(try String(contentsOf: export, encoding: .utf8).contains("quarterly roadmap"))
        #expect(export.lastPathComponent.contains("Interview"))
        #expect(try await files.open().recording(id)?.importedFrom == .video)
        #expect(try files.rows()[0]["importInfo"]?.objectValue?["id"] == .string("import-1"))
    }

    /// What the waiting copy of a shared file may be removed for.
    @Test func onlyAWholeRecordingCountsAsSaved() async throws {
        let imported = try files.imported()
        let library = files.open()
        #expect(try await library.saveState(forImport: imported.id) == .notSaved)
        let saved = try await library.commit(imported)
        #expect(try await library.saveState(forImport: imported.id) == .saved(saved.id))
        // Its audio is cut off: the waiting copy is the only whole one, and can repair it.
        try Data([1]).write(to: await library.audioURL(for: saved.id))
        #expect(try await library.saveState(forImport: imported.id) == .notSaved)
        #expect(try await library.commit(imported).id == saved.id)
        #expect(try await library.saveState(forImport: imported.id) == .saved(saved.id))
        try await library.delete(saved.id)
        #expect(try await library.saveState(forImport: imported.id) == .deleted)
    }

    @Test func aDamagedListDoesNotSayThatNothingWasSaved() async throws {
        let imported = try files.imported()
        _ = try await files.open().commit(imported)
        try Data("[{".utf8).write(to: files.directories.recordings.appendingPathComponent("meetings.json"))
        let library = files.open()
        await #expect(throws: LibraryError.self) { _ = try await library.saveState(forImport: imported.id) }
    }
}
