import AVCore
@testable import AVLibrary
import Foundation
import Testing

/// From a review of "asking before a transcript with hand-made things is replaced".
@Suite struct ReplacementReviewTests {
    private static let desktopID = RecordingID("20260302_101500")
    private static let edited = desktopTranscript.replacingOccurrences(of: "on Friday", with: "on Monday")

    private static func new() -> Transcript { transcript([(0, 5, "New words.")], speaker: "Speaker 1") }

    /// A desktop recording without speaker names, and with `change` made to its row.
    private func desktop(_ change: (inout JSONObject) -> Void) throws -> TestLibrary {
        let files = try TestLibrary()
        try files.seedDesktop()
        try files.name([])
        var row = try files.rows()[0]
        change(&row)
        try LibraryContents.serialize([row]).write(to: files["meetings.json"])
        return files
    }

    // MARK: Changed text that is not seen

    /// The desktop stores the hash of every transcript in `transcriptionResult.transcriptHash`.
    /// `captionsSourceTranscriptHash` is there only when the transcript has timings.
    @Test func editedTextOfADesktopTranscriptWithoutTimings() async throws {
        let files = try desktop { row in
            var result = row["transcriptionResult"]!.objectValue!
            result["transcriptHash"] = .string(TextRules.transcriptHash(desktopTranscript))
            row["transcriptionResult"] = .object(result)
            row["captionsPath"] = nil
        }
        try files.write(Self.edited, to: "meeting_\(Self.desktopID).md")
        let library = files.open()
        #expect(try await library.transcriptHandwork(for: Self.desktopID)?.textEdited == true)
        await #expect(throws: LibraryError.replacementNotAnswered(Self.desktopID)) { try await library.saveTranscript(Self.new(), for: Self.desktopID) }
        #expect(try files.names { $0.hasSuffix(".md") }.contains("meeting_\(Self.desktopID).md"))
    }

    /// The record says no hash and the timing file does. The export already tells the user that the
    /// text was changed, and to transcribe again.
    @Test func editedTextThatOnlyTheTimingFileShows() async throws {
        let files = try desktop { $0["captionsPath"] = nil }
        try files.write("""
            {"schemaVersion": 1, "sourceTranscriptHash": "\(TextRules.transcriptHash(desktopTranscript))",
             "engine": "faster-whisper", "timingPrecision": "segment", "cues": [{"startMs": 120, "endMs": 5500, "text": "We agreed."}]}
            """, to: "meeting_\(Self.desktopID).captions.json")
        try files.write(Self.edited, to: "meeting_\(Self.desktopID).md")
        let library = files.open()
        await #expect(throws: TranscriptExportError.subtitleTimingsStale) { try await library.exportTranscript(Self.desktopID, as: .srt) }
        #expect(try await library.transcriptHandwork(for: Self.desktopID)?.textEdited == true)
    }

    // MARK: What held

    static let steps: [LibraryStep] = [.transcriptFilesNoted, .transcriptWritten, .metadataSaved, .transcriptFilesDropped]

    /// Two recordings share the transcript, and the first one's timing file is the unnumbered one it
    /// does not name. No crash of a change to one takes a file from the other.
    @Test(arguments: steps, [ReplacedTranscriptChoice.keepAlongside, .replace])
    func aCrashNeverTakesAFileOfAnotherRecording(_ step: LibraryStep, _ choice: ReplacedTranscriptChoice) async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        var row = try files.rows()[0]
        row["captionsPath"] = nil
        var other = row
        other["id"] = .string("other")
        other["audioPath"] = .string("/x/other.opus")
        other["captionsPath"] = .string("/x/meeting_\(Self.desktopID).captions.json")
        try TestLibrary.audio.write(to: files["other.opus"])
        try LibraryContents.serialize([row, other]).write(to: files["meetings.json"])
        let shared = ["meeting_\(Self.desktopID).md", "meeting_\(Self.desktopID).captions.json"]

        files.failures.cut(at: step)
        await #expect(throws: PowerCut.self) { try await files.open().save(Self.new(), for: Self.desktopID, choosing: choice) }
        files.failures.cut(at: nil)
        let next = files.open()
        #expect(try await next.start().problems.isEmpty)
        for name in shared { #expect(files.exists(name), "\(name)") }
        #expect(try await next.transcript(for: RecordingID("other"))?.segments.first?.speaker == "Zoë <host>")
        for version in try await next.transcriptVersions(for: Self.desktopID) {
            try await next.deleteTranscriptVersion(version.id, for: Self.desktopID)
        }
        for name in shared { #expect(files.exists(name), "\(name)") }
        #expect(try files.notes().isEmpty)
    }

    /// The unnumbered timing file that a kept version does not name moves and is renamed with it.
    @Test(arguments: [false, true]) func theUnsaidTimingFileGoesThroughRecentlyDeleted(underANewID: Bool) async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        let id = Self.desktopID
        var row = try files.rows()[0]
        row["captionsPath"] = nil
        try LibraryContents.serialize([row]).write(to: files["meetings.json"])
        try files.write("""
            {"schemaVersion": 1, "sourceTranscriptHash": "\(TextRules.transcriptHash(desktopTranscript))",
             "engine": "faster-whisper", "timingPrecision": "segment",
             "cues": [{"startMs": 120, "endMs": 5500, "speaker": "Speaker 1", "text": "We agreed."}]}
            """, to: "meeting_\(id).captions.json")
        let library = files.open()
        try await library.save(Self.new(), for: id, choosing: .keepAlongside)
        try await library.delete(id)
        if underANewID {
            try Data("another".utf8).write(to: files["meeting_\(id).opus"])
            let taken = JSONObject([("id", .string(id.rawValue)), ("title", .string("Newer")), ("audioPath", .string("/x/meeting_\(id).opus"))])
            try LibraryContents.serialize([taken]).write(to: files["meetings.json"])
        }
        let next = files.open()
        let restored = try await next.restore(try #require(await next.recentlyDeleted().first).id)
        #expect((restored == id) != underANewID)
        let version = try #require(await next.transcriptVersions(for: restored).first)
        let segments = try await next.transcript(for: restored, version: version.id).segments
        #expect(segments.first?.start == 0.12 && segments.first?.speaker == "Zoë <host>")
        // A start and a further change leave it alone.
        try await files.open().saveTranscript(Self.new(), for: restored)
        #expect(try await files.open().transcript(for: restored, version: version.id).segments == segments)
    }
}
