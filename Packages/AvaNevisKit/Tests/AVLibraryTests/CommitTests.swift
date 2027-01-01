import AVCore
@testable import AVLibrary
import Foundation
import Testing

@Suite struct CommitTests {
    @Test func aCaptureBecomesARecording() async throws {
        let files = try TestLibrary()
        let capture = try files.capture()
        let id = try await files.open().commit(capture)
        #expect(id.rawValue == "20261225_153000")

        // Read by a new instance: everything came from the disk.
        let library = files.open()
        let recording = try #require(await library.recording(id))
        #expect(recording.title == "Recording 2026-12-25 15:30")
        #expect(recording.date == TestLibrary.clock)
        #expect(recording.duration == 125.5)
        #expect(recording.transcription == .pending)
        #expect(recording.transcriptionRequest == capture.transcription)
        #expect(recording.endReason == .interruptionNotResumed)
        #expect(recording.gaps == capture.gaps)
        #expect(recording.markers == capture.markers)
        #expect(recording.inputName == "iPhone Microphone")
        #expect(recording.engineRun == nil)
        #expect(!recording.audioOnly)
        #expect(recording.audioByteCount == Int64(TestLibrary.audio.count))
        #expect(try Data(contentsOf: await library.audioURL(for: id)) == TestLibrary.audio)
        #expect(try Data(contentsOf: capture.audioFile) == TestLibrary.audio)
        #expect(try await library.transcript(for: id) == nil)

        let row = try files.rows()[0]
        #expect(row.keys == [
            "id", "title", "date", "duration", "durationSeconds", "audioPath", "transcriptPath", "language", "model",
            "transcriptionStatus", "transcriptionError", "mobileTranscriptionRequest", "captureInfo",
        ])
        #expect(row["date"] == .string("2026-12-25T15:30:00"))
        #expect(row["duration"] == .string("2:05"))
        #expect(try files.names() == ["meeting_20261225_153000.md", "meeting_20261225_153000.opus", "meetings.json"])
        // The text of buildTranscriptionPlaceholderMarkdown (src/main-process/transcription-placeholder.js).
        #expect(try files.text("meeting_20261225_153000.md") == """
            # Recording Awaiting Transcription

            **File:** meeting_20261225_153000.opus
            **Date:** 2026-12-25 15:30:00
            **Duration:** 2:05
            **Status:** Transcription pending

            The recording was saved successfully, but a transcript is not available yet.
            Use Retry transcription in AvaNevis History to generate a transcript.

            """)
    }

    @Test func audioOnlyIsStoredAsOnDesktop() async throws {
        let files = try TestLibrary()
        let library = files.open()
        let id = try await library.commit(files.capture(audioOnly: true))
        let recording = try #require(await library.recording(id))
        #expect(recording.audioOnly)
        #expect(recording.transcription == .failed(code: "AUDIO_ONLY_NOT_TRANSCRIBED", message: nil))
        // The language stays with it, for when it is transcribed after all.
        #expect(recording.transcriptionRequest == TranscriptionRequest(engine: .parakeetV3, language: "de"))
        let row = try files.rows()[0]
        #expect(row["transcriptionStatus"] == .string("failed"))
        #expect(row["transcriptionError"] == .string("AUDIO_ONLY_NOT_TRANSCRIBED"))
        #expect(row["mobileTranscriptionRequest"] != nil && row["transcriptionRequest"] == nil)
        #expect(TranscriptMarkdown.note(in: try files.text("meeting_\(id).md")) == .audioOnly)
    }

    /// Once released, a library on somebody's phone has these names for ever.
    @Test func theNamesThatTheDesktopCanShareStay() {
        typealias Key = RecordMapping.Key
        #expect([Key.capture, Key.imported, Key.versions, Key.keptSummaries]
            == ["captureInfo", "importInfo", "transcriptVersions", "keptSummaries"])
    }

    @Test func aSecondCommitAddsNothing() async throws {
        let files = try TestLibrary()
        let library = files.open()
        let capture = try files.capture()
        let id = try await library.commit(capture)
        try await library.rename(id, to: "Kept")
        #expect(try await library.commit(capture) == id)
        #expect(try await files.open().commit(capture) == id)
        #expect(try files.rows().count == 1)
        #expect(try await library.recording(id)?.title == "Kept")
        #expect(try files.names().count == 3)
    }

    @Test func aSecondCommitBringsBackMissingAudio() async throws {
        let files = try TestLibrary()
        let library = files.open()
        let capture = try files.capture()
        let id = try await library.commit(capture)
        try FileManager.default.removeItem(at: files["meeting_\(id).opus"])
        await #expect(throws: LibraryError.audioMissing(id)) { try await library.audioURL(for: id) }
        #expect(try await library.commit(capture) == id)
        #expect(try Data(contentsOf: await library.audioURL(for: id)) == TestLibrary.audio)
    }

    @Test(arguments: [LibraryStep.commitStarted, .audioCopied, .audioInPlace, .noteWritten, .metadataSaved], [true, false])
    func aCrashNeverLosesOrDoublesARecording(_ step: LibraryStep, otherRecordingsExist: Bool) async throws {
        let files = try TestLibrary()
        if otherRecordingsExist { _ = try await files.open().commit(files.capture("earlier", at: TestLibrary.clock - 3600)) }
        let others = otherRecordingsExist ? 1 : 0
        let capture = try files.capture()
        files.failures.cut(at: step)
        await #expect(throws: PowerCut.self) { try await files.open().commit(capture) }
        files.failures.cut(at: nil)
        #expect(try Data(contentsOf: capture.audioFile) == TestLibrary.audio)

        // The next launch shows a copy only when its metadata was saved. The capture is offered for recovery.
        let library = files.open()
        #expect(try await library.start().imported.isEmpty)
        #expect(try await library.recordings().count == others + (step == .metadataSaved ? 1 : 0))

        let id = try await library.commit(capture)
        #expect(id.rawValue == "20261225_153000")
        #expect(try await library.commit(capture) == id)
        #expect(try await library.recordings().count == others + 1)
        #expect(try Data(contentsOf: await library.audioURL(for: id)) == TestLibrary.audio)
        #expect(try files.names { $0.hasSuffix(".opus") }.count == others + 1)
        #expect(try files.hidden().isEmpty)
    }

    /// The first attempt left half a file under the final name.
    @Test func anIncompleteOrphanIsReplaced() async throws {
        let files = try TestLibrary()
        let capture = try files.capture()
        files.failures.cut(at: .audioInPlace)
        await #expect(throws: PowerCut.self) { try await files.open().commit(capture) }
        files.failures.cut(at: nil)
        try files.write("half", to: "meeting_20261225_153000.opus")
        let library = files.open()
        let id = try await library.commit(capture)
        #expect(try Data(contentsOf: await library.audioURL(for: id)) == TestLibrary.audio)
    }

    /// As many bytes as before, one of them another one.
    static func damage(_ url: URL) throws {
        var data = try Data(contentsOf: url)
        data[data.count / 2] ^= 1
        try data.write(to: url)
    }

    /// The recorder removes the capture on the answer "saved", so the size is not enough.
    @Test func savedAudioWithOtherBytesIsNotSaved() async throws {
        let files = try TestLibrary()
        let capture = try files.capture()
        let id = try await files.open().commit(capture)
        #expect(try files.rows()[0]["captureInfo"]?.objectValue?["audioSha256"]?.stringValue == DurableFile.sha256(of: capture.audioFile))
        let audio = files["meeting_\(id).opus"]
        try Self.damage(audio)

        let library = files.open()
        #expect(try await library.recordingID(forCapture: capture.sessionID) == .audioLost(id))
        #expect(try await library.commit(capture) == id)
        #expect(try Data(contentsOf: audio) == TestLibrary.audio)
        #expect(try await library.recordingID(forCapture: capture.sessionID) == .saved(id))
        #expect(try files.rows().count == 1)
    }

    /// Encoded again, with the same size and other bytes. Until the record says so, the
    /// capture is still needed.
    @Test func aNewEncodingOfTheSameSizeIsNotedBeforeItCounts() async throws {
        let files = try TestLibrary()
        let capture = try files.capture()
        let library = files.open()
        let id = try await library.commit(capture)
        try Self.damage(files["meeting_\(id).opus"])
        try Data(TestLibrary.audio.reversed()).write(to: capture.audioFile)

        files.failures.refuse { $0 == "meetings.json" }
        await #expect(throws: LibraryError.self) { try await library.commit(capture) }
        files.failures.refuse { _ in false }
        #expect(try await files.open().recordingID(forCapture: capture.sessionID) == .audioLost(id))

        let next = files.open()
        #expect(try await next.commit(capture) == id)
        #expect(try await next.recordingID(forCapture: capture.sessionID) == .saved(id))
        #expect(try Data(contentsOf: files["meeting_\(id).opus"]) == Data(TestLibrary.audio.reversed()))
    }

    /// The audio cannot be read, for a reason that does not pass by waiting. The capture has a
    /// whole copy and may be recovered.
    @Test func savedAudioThatStaysUnreadableIsReplaced() async throws {
        let files = try TestLibrary()
        let capture = try files.capture()
        let library = files.open()
        let id = try await library.commit(capture)
        let audio = files["meeting_\(id).opus"]
        chmod(audio.path, 0)
        #expect(try await library.recordingID(forCapture: capture.sessionID) == .audioLost(id))
        #expect(try await library.commit(capture) == id)
        #expect(try Data(contentsOf: audio) == TestLibrary.audio)
        #expect(try await library.recordingID(forCapture: capture.sessionID) == .saved(id))
    }

    /// Before the first unlock nothing can be read, the list neither. Not known is neither
    /// "saved" nor "lost": the capture stays, and is not offered.
    @Test func aLockedLibraryGivesNoAnswerAboutTheAudio() async throws {
        let files = try TestLibrary()
        let capture = try files.capture()
        let library = files.open()
        let id = try await library.commit(capture)
        let closed = [files["meeting_\(id).opus"], files["meetings.json"]]
        for file in closed { chmod(file.path, 0) }
        defer { for file in closed { chmod(file.path, 0o644) } }
        await #expect(throws: LibraryError.self) { try await library.recordingID(forCapture: capture.sessionID) }
        for file in closed { chmod(file.path, 0o644) }
        #expect(try await library.recordingID(forCapture: capture.sessionID) == .saved(id))
        #expect(try Data(contentsOf: files["meeting_\(id).opus"]) == TestLibrary.audio)
    }

    /// What a removal that was cut short left of the capture does not take the place of damaged
    /// audio of the full length. Saying "saved" would cost what is left. When the audio is cut off
    /// too, it does.
    @Test(arguments: [true, false]) func aShorterRestDoesNotReplaceTheWholeLength(_ hasFullLength: Bool) async throws {
        let files = try TestLibrary()
        var capture = try files.capture()
        let library = files.open()
        let id = try await library.commit(capture)
        let audio = files["meeting_\(id).opus"]
        if hasFullLength { try Self.damage(audio) } else { #expect(truncate(audio.path, 100) == 0) }
        let before = try Data(contentsOf: audio)
        let rest = Data(TestLibrary.audio.prefix(200))
        try rest.write(to: capture.audioFile)
        capture.duration /= 3
        if hasFullLength {
            await #expect(throws: LibraryError.self) { try await library.commit(capture) }
            #expect(try await library.recordingID(forCapture: capture.sessionID) == .audioLost(id))
        } else {
            #expect(try await library.commit(capture) == id)
        }
        #expect(try Data(contentsOf: audio) == (hasFullLength ? before : rest))
    }

    /// The file changed after the encoder wrote it. Nothing of it reaches the library.
    @Test func aFileThatIsNotTheEncodersIsRefused() async throws {
        let files = try TestLibrary()
        var capture = try files.capture()
        capture.audioSHA256 = try DurableFile.sha256(of: capture.audioFile)
        try Self.damage(capture.audioFile)
        let library = files.open()
        await #expect(throws: LibraryError.self) { try await library.commit(capture) }
        #expect(try await library.recordings().isEmpty)
        #expect(try files.names { $0.hasSuffix(".opus") || $0.hasSuffix(".copying") }.isEmpty)

        try TestLibrary.audio.write(to: capture.audioFile)
        #expect(try await library.commit(capture).rawValue == "20261225_153000")
    }

    /// From before the digest was noted.
    @Test func withoutADigestTheSizeDecides() async throws {
        let files = try TestLibrary()
        let capture = try files.capture()
        let id = try await files.open().commit(capture)
        var row = try files.rows()[0]
        var info = try #require(row["captureInfo"]?.objectValue)
        info["audioSha256"] = nil
        row["captureInfo"] = .object(info)
        try JSONValue.array([.object(row)]).serialized().write(to: files["meetings.json"])
        #expect(try await files.open().recordingID(forCapture: capture.sessionID) == .saved(id))
        #expect(truncate(files["meeting_\(id).opus"].path, 100) == 0)
        #expect(try await files.open().recordingID(forCapture: capture.sessionID) == .audioLost(id))
    }

    @Test func theLibraryTellsWhatBecameOfACapture() async throws {
        let files = try TestLibrary()
        var library = files.open()
        let capture = try files.capture()
        let session = capture.sessionID
        #expect(try await library.recordingID(forCapture: session) == .notSaved)
        let id = try await library.commit(capture)
        #expect(try await library.recordingID(forCapture: session) == .saved(id))
        // Nothing to forget: the recording stays.
        try await library.forgetUnfinishedCommit(of: session)
        #expect(try Data(contentsOf: await library.audioURL(for: id)) == TestLibrary.audio)

        try await library.delete(id)
        for _ in 0..<2 {
            #expect(try await library.recordingID(forCapture: session) == .deleted)
            await #expect(throws: LibraryError.self) { try await library.commit(capture) }
            #expect(try await library.recordings().isEmpty)
            library = files.open()
        }
        // The capture is gone, so there is nothing left to remember.
        try FileManager.default.removeItem(at: capture.audioFile.deletingLastPathComponent())
        #expect(try await files.open().recordingID(forCapture: session) == .notSaved)
        #expect(try files.names() == ["meetings.json"])
    }

    /// The note about a deletion is written first. If the deletion then does not
    /// happen, the note must not cost the recording anything.
    @Test(arguments: [true, false]) func aDeleteThatDidNotHappenIsNotRemembered(crash: Bool) async throws {
        let files = try TestLibrary()
        let library = files.open()
        let capture = try files.capture()
        let id = try await library.commit(capture)
        if crash { files.failures.cut(at: .filesSetAside) } else { files.failures.refuse { $0 == "meetings.json" } }
        await #expect(throws: (any Error).self) { try await library.delete(id) }
        files.failures.cut(at: nil)
        files.failures.refuse { _ in false }
        #expect(try await files.open().recordingID(forCapture: capture.sessionID) == .saved(id))
        #expect(try files.hidden().isEmpty)
    }

    /// A crash right after the deletion became real.
    @Test func aDeleteCutShortIsRemembered() async throws {
        let files = try TestLibrary()
        let capture = try files.capture()
        let id = try await files.open().commit(capture)
        files.failures.cut(at: .metadataSaved)
        await #expect(throws: PowerCut.self) { try await files.open().delete(id) }
        files.failures.cut(at: nil)
        #expect(try await files.open().recordingID(forCapture: capture.sessionID) == .deleted)
    }

    private static let note = ".deleted-captures.json"

    /// Keeping an unsaved recording from the user is worse than offering a deleted one
    /// again. The note itself is kept aside.
    @Test(arguments: ["no access", "a folder", "a link", "not a list"])
    func aNoteThatStaysUnreadableIsSetAside(_ kind: String) async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        switch kind {
        case "no access":
            try files.write("[\"old\"]", to: Self.note)
            chmod(files[Self.note].path, 0)
        case "a folder": try FileManager.default.createDirectory(at: files[Self.note], withIntermediateDirectories: true)
        case "a link":
            // The recording would count as deleted if the link were followed.
            let target = files.base.appendingPathComponent("elsewhere.json")
            try Data("[\"session-1\"]".utf8).write(to: target)
            try FileManager.default.createSymbolicLink(at: files[Self.note], withDestinationURL: target)
        default: try files.write("{\"schemaVersion\": 2}", to: Self.note)
        }
        let id = try await files.open().commit(files.capture())
        #expect(try await files.open().recordings().contains { $0.id == id })
        #expect(!files.exists(Self.note))
        #expect(try files.names { $0.hasPrefix(".deleted-captures.unreadable.") }.count == 1)
    }

    /// As before the first unlock: nothing in the folder can be read. That passes, and
    /// a note set aside then would bring deleted recordings back.
    @Test func whileNothingCanBeReadTheNoteStays() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        let library = files.open()
        let capture = try files.capture()
        let id = try await library.commit(capture)
        try await library.delete(id)
        func setMode(_ mode: mode_t) { for name in [Self.note, "meetings.json"] { chmod(files[name].path, mode) } }
        setMode(0)
        defer { setMode(0o644) }
        await #expect(throws: (any Error).self) { try await library.recordingID(forCapture: capture.sessionID) }
        await #expect(throws: LibraryError.self) { try await library.commit(files.capture("new")) }
        setMode(0o644)
        #expect(try await library.recordingID(forCapture: capture.sessionID) == .deleted)
        _ = try await library.commit(files.capture("new"))
    }

    /// Names in the note are looked up as folders and must not lead out of the captures folder.
    @Test func aNoteCannotPointOutsideTheCaptures() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        _ = try files.capture("kept")
        try FileManager.default.createDirectory(at: files.directories.root.appendingPathComponent("x.capture"), withIntermediateDirectories: true)
        try files.write("[\"../x\", \"\", \"kept\"]", to: Self.note)
        try await files.open().start()
        #expect(try JSONDecoder().decode([String].self, from: Data(contentsOf: files[Self.note])) == ["kept"])
    }

    @Test func aGapOfUnknownLengthIsKept() async throws {
        let files = try TestLibrary()
        var capture = try files.capture()
        capture.gaps = [CaptureGap(position: 4, duration: 0, reason: .unknown), CaptureGap(position: 5, duration: 2, reason: .storageStall)]
        let id = try await files.open().commit(capture)
        #expect(try await files.open().recording(id)?.gaps == capture.gaps)
    }

    @Test func aDiscardedCaptureDoesNotComeBackThroughItsCopy() async throws {
        let files = try TestLibrary()
        _ = try await files.open().commit(files.capture("other", at: TestLibrary.clock - 60))
        let capture = try files.capture()
        files.failures.cut(at: .noteWritten)
        await #expect(throws: PowerCut.self) { try await files.open().commit(capture) }
        files.failures.cut(at: nil)
        try FileManager.default.removeItem(at: capture.audioFile.deletingLastPathComponent())
        let library = files.open()
        #expect(try await library.recordings().count == 1)
        #expect(!files.exists("meeting_20261225_153000.opus"))
        #expect(try files.hidden().isEmpty)
    }

    @Test(arguments: ["meetings.json", "meeting_20261225_153000.md", ".meeting_20261225_153000.opus.copying"])
    func aRefusedWriteSaysSoAndCanBeRepeated(_ name: String) async throws {
        let files = try TestLibrary()
        let library = files.open()
        try await library.start()
        let capture = try files.capture()
        files.failures.refuse { $0 == name }
        await #expect(throws: LibraryError.self) { try await library.commit(capture) }
        #expect(try await library.recordings().isEmpty)
        #expect(try Data(contentsOf: capture.audioFile) == TestLibrary.audio)
        files.failures.refuse { _ in false }
        _ = try await library.commit(capture)
        #expect(try await library.recordings().count == 1)
        #expect(try files.hidden().isEmpty)
    }

    @Test func missingOrEmptyAudioIsRefused() async throws {
        let files = try TestLibrary()
        let library = files.open()
        let capture = try files.capture()
        try Data().write(to: capture.audioFile)
        await #expect(throws: LibraryError.self) { try await library.commit(capture) }
        try FileManager.default.removeItem(at: capture.audioFile)
        await #expect(throws: LibraryError.self) { try await library.commit(capture) }
        #expect(try files.names().isEmpty)
    }

    @Test func recordingsOfOneSecondGetNumbers() async throws {
        let files = try TestLibrary()
        // A file of this second that no recording lists also keeps its name.
        try files.write("keep", to: "meeting_20261225_153000_1.speakers.json")
        let library = files.open()
        var ids: [String] = []
        for session in ["a", "b", "c"] { ids.append(try await library.commit(files.capture(session)).rawValue) }
        #expect(ids == ["20261225_153000", "20261225_153000_2", "20261225_153000_3"])
        #expect(try files.text("meeting_20261225_153000_1.speakers.json") == "keep")
    }
}
