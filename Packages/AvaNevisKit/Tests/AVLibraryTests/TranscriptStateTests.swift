import AVCore
@testable import AVLibrary
import Foundation
import Testing

private let id = RecordingID("20261225_153000")
private let request = TranscriptionRequest(engine: .appleSpeech, language: "en")

/// Whether a recording that is not completed still has an older transcript is found in the
/// file. `transcript(for:)` reads it whole, so the list has to agree with that.
@Suite struct TranscriptStateTests {
    private func note(_ audioOnly: Bool = false) -> String {
        TranscriptMarkdown.note(audioFileName: "meeting_\(id).opus", stamp: "2026-12-25 15:30:00", duration: 125.5, audioOnly: audioOnly)
    }

    private func expectAgreement(_ library: FileRecordingLibrary, hasTranscript: Bool, _ label: String) async throws {
        let recording = try #require(await library.recordings().first)
        #expect(recording.transcription != .completed, "\(label)")
        #expect((recording.engineRun != nil) == hasTranscript, "\(label)")
        #expect(try await (library.transcript(for: recording.id) != nil) == hasTranscript, "\(label)")
        #expect(try await library.recording(recording.id) == recording, "\(label)")
    }

    @Test func fromTheNoteToAFailedSecondTranscription() async throws {
        let files = try TestLibrary()
        let library = files.open()
        _ = try await library.commit(files.capture(audioOnly: true))
        try await expectAgreement(library, hasTranscript: false, "audio only")
        try await library.markTranscriptionPending(id, request: request)
        try await expectAgreement(library, hasTranscript: false, "waiting")
        try await library.markTranscriptionFailed(id, code: "ENGINE", message: "It failed.")
        try await expectAgreement(library, hasTranscript: false, "failed")

        try await library.saveTranscript(transcript([(0, 5, "The roadmap ships.")]), for: id)
        let completed = try #require(await library.recordings().first)
        #expect(completed.transcription == .completed && completed.engineRun == run)
        try await library.markTranscriptionPending(id, request: request)
        try await expectAgreement(library, hasTranscript: true, "waiting again")
        try await library.markTranscriptionFailed(id, code: "ENGINE", message: "It failed.")
        try await expectAgreement(library, hasTranscript: true, "failed again")
        var expected = completed
        expected.transcription = .failed(code: "ENGINE", message: "It failed.")
        expected.transcriptionRequest = request
        #expect(try await library.recordings() == [expected])

        // The same while it is in Recently Deleted.
        try await library.delete(id)
        #expect(try await library.recentlyDeleted().map(\.recording) == [expected])
    }

    /// Files already on disk, and the desktop's, say "AvaNevis History" whatever the app calls
    /// that page now. They are written out here, not made by `note`, so that a change of the
    /// stored words fails.
    @Test(arguments: [
        (false, "Transcription pending", "Use Retry transcription in AvaNevis History to generate a transcript.", TranscriptMarkdown.Note.waiting),
        (true, "Saved without a transcript", "You can transcribe it from AvaNevis History.", .audioOnly),
    ])
    func theStoredNotesKeepTheirWords(audioOnly: Bool, status: String, hint: String, kind: TranscriptMarkdown.Note) {
        let stored = "# Recording Awaiting Transcription\n\n**File:** meeting_20261225_153000.opus\n"
            + "**Date:** 2026-12-25 15:30:00\n**Duration:** 2:05\n**Status:** \(status)\n\n"
            + "The recording was saved successfully, but a transcript is not available yet.\n\(hint)\n"
        #expect(TranscriptMarkdown.note(in: stored) == kind)
        #expect(Array(note(audioOnly).utf8) == Array(stored.utf8))
    }

    /// The notes of the desktop's Python writer (`backend/meetings/normalization.py`), word for
    /// word. They have no duration, and only the second one names the page.
    @Test(arguments: [
        ("Transcription pending", "Use Retry transcription in AvaNevis to generate a transcript.", TranscriptMarkdown.Note.waiting),
        ("Saved without a transcript", "You can transcribe it from AvaNevis History.", .audioOnly),
    ])
    func theNotesOfTheDesktopsPythonWriter(status: String, hint: String, kind: TranscriptMarkdown.Note) {
        let stored = "# Recording Awaiting Transcription\n\n**File:** meeting_20261225_153000.opus\n"
            + "**Date:** 2026-12-25 15:30:00\n**Status:** \(status)\n\n"
            + "The recording was saved successfully, but a transcript is not available yet.\n\(hint)\n"
        #expect(TranscriptMarkdown.note(in: stored) == kind)
    }

    /// The list looks only at the beginning of a file. A note with another one would be taken
    /// for a transcript.
    @Test func everyNoteBeginsAsNotesDo() {
        for text in [note(), note(true)] {
            #expect(TranscriptMarkdown.note(in: text) != nil)
            #expect(text.utf8.starts(with: TranscriptMarkdown.noteStart))
        }
    }

    /// Whatever the file holds, however long it is.
    @Test func everyContentOfTheFile() async throws {
        let long = String(repeating: "The roadmap ships on Friday. ", count: 5_000)
        let desktopNote = "# Recording Ended Early\n\n**Date:** 2026-03-02 10:15:00\n**Duration:** 0:11\n\n"
            + "Desktop audio was lost, so the recording ended early.\nOpen History to transcribe it.\n"
        let cases: [(String, String, Bool)] = [
            ("note", note(), false), ("note of audio only", note(true), false), ("note of the desktop", desktopNote, false),
            ("note with other line ends", note().replacingOccurrences(of: "\n", with: "\r\n"), false),
            ("note with an error", note() + "\n**Last error:** It failed.\n", false),
            ("note with a very long error", note() + "\n**Last error:** \(long)\n", false),
            ("note and more", note() + "\n\(long)\n", true), ("note after a space", " " + note(), true),
            ("desktop transcript", desktopTranscript, true), ("long transcript", desktopTranscript + long, true),
            ("no header", "Hi", true), ("no header, long", long, true), ("one letter", "a", true),
            ("space first", "\n\n  " + desktopTranscript, true), ("mark first", "\u{FEFF}" + desktopTranscript, true),
            ("a title like a note", "# Recording studio\n\n" + long, true), ("part of the title", "# Recordi", true),
            ("another script", "سلام دنیا", true),
            ("empty", "", false), ("only space", " \n\t\r\n", false), ("only space, long", String(repeating: " \n\u{3000}", count: 50_000), false),
        ]
        let files = try TestLibrary()
        let library = files.open()
        _ = try await library.commit(files.capture())
        for (label, text, hasTranscript) in cases {
            try files.write(text, to: "meeting_\(id).md")
            try await expectAgreement(library, hasTranscript: hasTranscript, label)
        }
        try Data([0xFF, 0xFE, 0x00]).write(to: files["meeting_\(id).md"])
        try await expectAgreement(library, hasTranscript: true, "no text")
    }

    @Test func aFileThatCannotBeRead() async throws {
        let files = try TestLibrary()
        let library = files.open()
        _ = try await library.commit(files.capture())
        let note = files["meeting_\(id).md"]
        try files.write(desktopTranscript, to: note.lastPathComponent)
        chmod(note.path, 0)
        try await expectAgreement(library, hasTranscript: false, "closed")
        try FileManager.default.removeItem(at: note)
        try await expectAgreement(library, hasTranscript: false, "missing")
        try files.write(desktopTranscript, to: "elsewhere.md")
        try FileManager.default.createSymbolicLink(at: note, withDestinationURL: files["elsewhere.md"])
        try await expectAgreement(library, hasTranscript: false, "link")
        try FileManager.default.removeItem(at: note)
        try FileManager.default.createDirectory(at: note, withIntermediateDirectories: false)
        try await expectAgreement(library, hasTranscript: false, "folder")
    }

    @Test func aFailedDesktopRecording() async throws {
        let files = try TestLibrary()
        try files.seedDesktop([desktopRecord().replacingOccurrences(of: #""transcriptionStatus": "completed""#, with: #""transcriptionStatus": "failed""#)])
        try await expectAgreement(files.open(), hasTranscript: true, "desktop")
    }
}
