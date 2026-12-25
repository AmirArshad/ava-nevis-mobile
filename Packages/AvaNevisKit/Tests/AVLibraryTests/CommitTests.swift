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
            "transcriptionStatus", "transcriptionError", "mobileTranscriptionRequest", "mobileCapture",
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
        #expect(recording.transcriptionRequest == nil)
        let row = try files.rows()[0]
        #expect(row["transcriptionStatus"] == .string("failed"))
        #expect(row["transcriptionError"] == .string("AUDIO_ONLY_NOT_TRANSCRIBED"))
        #expect(row["mobileTranscriptionRequest"] == nil && row["transcriptionRequest"] == nil)
        #expect(TranscriptMarkdown.note(in: try files.text("meeting_\(id).md")) == .audioOnly)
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
