import AVCore
@testable import AVLibrary
import Foundation
import Testing

@Suite struct TranscriptTests {
    let id = RecordingID("20261225_153000")

    private func library(_ files: TestLibrary) async throws -> FileRecordingLibrary {
        let library = files.open()
        _ = try await library.commit(files.capture())
        return library
    }

    private func markdownName(_ files: TestLibrary) throws -> String {
        try #require(RecordMapping.fileName(files.rows()[0], "transcriptPath"))
    }

    /// Derived by hand from `build_transcript_markdown` (backend/transcription/formatting.py):
    /// two spaces after a time without a speaker, one empty line after each
    /// segment, no line end after the last empty line.
    @Test func theMarkdownIsTheDesktopsByteForByte() async throws {
        let files = try TestLibrary()
        let library = try await library(files)
        try await library.saveTranscript(transcript([(0, 5.9, " Hello\nteam. "), (5.9, 6, "  "), (3590.2, 3661, "سلام")]), for: id)
        let expected = "# Audio Transcript\n\n**File:** meeting_20261225_153000.opus\n**Date:** 2026-12-25 15:30:00\n"
            + "**Duration:** 0:01:05\n**Language:** English\n**Transcribed with:** Parakeet v3\n\n---\n\n## Transcript\n\n"
            + "**[00:00 - 00:05]**  \nHello team.\n\n**[59:50 - 01:01:01]**  \nسلام\n"
        #expect(try files.text(markdownName(files)) == expected)
    }

    @Test func speakersAndSilence() async throws {
        let files = try TestLibrary()
        let library = try await library(files)
        try await library.saveTranscript(transcript([(0, 2, "Hi")], language: nil, speaker: "Speaker 1"), for: id)
        let text = try files.text(markdownName(files))
        #expect(text.hasSuffix("## Transcript\n\n**[00:00 - 00:02]** **Speaker 1:**\nHi\n"))
        #expect(text.contains("**Language:** Auto-detected\n"))
        #expect(try files.rows()[0]["language"] == .string("auto"))

        try await library.saveTranscript(transcript([]), for: id)
        #expect(try files.text(markdownName(files)).hasSuffix("## Transcript\n\nNo speech transcribed.\n"))
        let empty = try #require(await library.transcript(for: id))
        #expect(empty.segments.isEmpty)
        #expect(try await library.recording(id)?.transcription == .completed)
    }

    @Test func aTranscriptComesBackWithItsTimings() async throws {
        let files = try TestLibrary()
        let library = try await library(files)
        let words = [WordTiming(start: 0.12, end: 0.5, text: "Good"), WordTiming(start: 0.5, end: 1.25, text: " morning"),
                     WordTiming(start: 1.25, end: 1.3, text: ".")]
        let saved = Transcript(
            segments: [
                TranscriptSegment(start: 0.12, end: 1.3, text: "Good morning.", words: words),
                TranscriptSegment(start: 1.4, end: 9.375, text: "Second."),
            ],
            language: "de-CH", duration: 12.5, engineRun: run
        )
        try await library.saveTranscript(saved, for: id)
        #expect(try await files.open().transcript(for: id) == saved)
        #expect(try files.rows()[0]["language"] == .string("de"))
        #expect(try files.names { $0.hasPrefix("meeting_") }.count == 3)

        // Edited outside: the timings no longer belong to the text and whole seconds are used.
        let name = try markdownName(files)
        try files.write(files.text(name).replacingOccurrences(of: "Second.", with: "Changed."), to: name)
        let edited = try #require(await library.transcript(for: id))
        #expect(edited.segments == [
            TranscriptSegment(start: 0, end: 1, text: "Good morning."), TranscriptSegment(start: 1, end: 9, text: "Changed."),
        ])
        await #expect(throws: TranscriptExportError.subtitleTimingsStale) { try await library.exportTranscript(id, as: .srt) }
    }

    @Test func theSidecarHasTheDesktopsShape() async throws {
        let files = try TestLibrary()
        let library = try await library(files)
        try await library.saveTranscript(transcript([(0, 5, "One."), (4.5, 8, "Two.")]), for: id)
        let row = try files.rows()[0]
        let name = try #require(RecordMapping.fileName(row, "captionsPath"))
        #expect(try name == markdownName(files).replacingOccurrences(of: ".md", with: ".captions.json"))
        let sidecar = try #require(JSONValue.parse(Data(contentsOf: files[name])).value.objectValue)
        #expect(sidecar.keys == ["schemaVersion", "sourceTranscriptHash", "engine", "timingPrecision", "cues", "mobileSegments"])
        #expect(sidecar["engine"] == .string("parakeet") && sidecar["timingPrecision"] == .string("segment"))
        #expect(sidecar["sourceTranscriptHash"] == row["captionsSourceTranscriptHash"])
        #expect(sidecar["cues"]?.arrayValue?[0].objectValue?["endMs"] == .number("4500"))
    }

    /// The rules of `build_caption_cues` (backend/transcription/captions.py).
    @Test func cuesAreCutAtSentencesAndLimits() {
        func words(_ text: String, step: Double) -> TranscriptSegment {
            let parts = text.split(separator: " ").map(String.init)
            return TranscriptSegment(start: 0, end: Double(parts.count) * step, text: text, words: parts.enumerated().map {
                WordTiming(start: Double($0.offset) * step, end: Double($0.offset + 1) * step, text: $0.element)
            })
        }
        let (sentences, precision) = CaptionCueBuilder.cues(from: [words("This is one full sentence. And this is another one!", step: 0.5)], duration: 60)
        #expect(precision == "word")
        #expect(sentences.map(\.text) == ["This is one full sentence.", "And this is another one!"])
        let (long, _) = CaptionCueBuilder.cues(from: [words(Array(repeating: "word", count: 40).joined(separator: " "), step: 0.4)], duration: 60)
        #expect(long.allSatisfy { $0.endMs - $0.startMs <= 7000 && $0.text.count <= 84 })
        #expect(long.map(\.text).joined(separator: " ").split(separator: " ").count == 40)
        let (overlap, _) = CaptionCueBuilder.cues(from: [
            TranscriptSegment(start: 0, end: 1, text: "a"), TranscriptSegment(start: 0.05, end: 0.06, text: "b"),
        ], duration: 60)
        #expect(overlap == [CaptionCue(startMs: 0, endMs: 1000, text: "a"), CaptionCue(startMs: 1000, endMs: 1100, text: "b")])
    }

    @Test(arguments: [true, false])
    func aFailedSaveKeepsThePreviousTranscript(_ cut: Bool) async throws {
        let files = try TestLibrary()
        let library = try await library(files)
        try await library.saveTranscript(transcript([(0, 5, "First.")]), for: id)
        let before = try files.rows()
        let names = try files.names()
        if cut {
            files.failures.cut(at: .transcriptWritten)
            await #expect(throws: PowerCut.self) { try await library.saveTranscript(transcript([(0, 5, "Second.")]), for: id) }
            files.failures.cut(at: nil)
        } else {
            for refused in ["meetings.json", ".captions.json", ".md"] {
                files.failures.refuse { $0.hasSuffix(refused) }
                await #expect(throws: LibraryError.self) { try await library.saveTranscript(transcript([(0, 5, "Second.")]), for: id) }
                #expect(try files.names() == names)
            }
            files.failures.refuse { _ in false }
        }
        #expect(try files.rows() == before)
        #expect(try await files.open().transcript(for: id)?.segments.map(\.text) == ["First."])
        try await files.open().saveTranscript(transcript([(0, 5, "Third.")]), for: id)
        #expect(try await library.transcript(for: id)?.segments.map(\.text) == ["Third."])
    }

    @Test func desktopTranscriptsWithSpeakers() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        let library = files.open()
        let id = RecordingID("20260302_101500")
        // The timing file is not valid, so the Markdown gives whole seconds.
        var result = try #require(await library.transcript(for: id))
        #expect(result.segments.map(\.speaker) == ["Zoë <host>", "Speaker 2"])
        #expect(result.segments.map(\.start) == [0, 6])
        #expect(result.engineRun.engineLabel == "Diarization-guided Parakeet v3")
        #expect(result.engineRun.completedAt == DesktopNaming(timeZone: { TestLibrary.zone }).parse("2026-03-02 10:16:00"))

        try files.write("""
            {"schemaVersion": 1, "sourceTranscriptHash": "\(TextRules.transcriptHash(desktopTranscript))",
             "engine": "faster-whisper", "timingPrecision": "segment",
             "cues": [{"startMs": 120, "endMs": 5500, "speaker": "Speaker 1", "text": "We agreed."}]}
            """, to: "meeting_\(id).captions.json")
        result = try #require(await library.transcript(for: id))
        #expect(result.segments == [TranscriptSegment(start: 0.12, end: 5.5, text: "We agreed.", speaker: "Zoë <host>")])
    }

    @Test func impossibleTimesNeverCrash() async throws {
        let files = try TestLibrary()
        let library = files.open()
        var capture = try files.capture()
        capture.duration = 1e300
        _ = try await library.commit(capture)
        var endless = transcript([(1e300, 1e301, "Late.")])
        endless.duration = 1e300
        try await library.saveTranscript(endless, for: id)
        #expect(try await library.transcript(for: id)?.segments.map(\.text) == ["Late."])
        _ = try await library.exportTranscript(id, as: .srt)

        // A timing file from elsewhere, at the very end of what a number can hold.
        let name = try #require(RecordMapping.fileName(files.rows()[0], "captionsPath"))
        try files.write("""
            {"schemaVersion": 1, "sourceTranscriptHash": "\(TextRules.transcriptHash(files.text(markdownName(files))))",
             "engine": "parakeet", "timingPrecision": "segment",
             "cues": [{"startMs": \(Int.max - 1), "endMs": \(Int.max), "text": "x"}]}
            """, to: name)
        await #expect(throws: TranscriptExportError.subtitleTimingsInvalid) { try await library.exportTranscript(id, as: .srt) }
    }

    /// Shapes from the desktop's `parse_markdown_transcript` and its tests
    /// (tests/python/test_summary_pipeline.py, test_whisper_era_records.py).
    @Test func otherMarkdownShapes() {
        let spoken = ["# one", "---", "**File:** is the word I said", "No speech transcribed.", "Goodbye."]
        let written = TranscriptMarkdown.build(
            audioFileName: "No speech transcribed..opus", datedAt: "x", duration: 4000, languageLabel: "English", engineLabel: "",
            segments: spoken.enumerated().map { TranscriptSegment(start: 3590 + Double($0.offset), end: 3591, text: $0.element) }
        )
        #expect(TranscriptMarkdown.parse(written).map(\.text) == ["# one", "---", "is the word I said", "No speech transcribed.", "Goodbye."])
        #expect(TranscriptMarkdown.segments("[00:01 - 00:03] **Speaker 2:** Follow up\r\n").first
            == TranscriptSegment(start: 1, end: 3, text: "Follow up", speaker: "Speaker 2"))
        #expect(TranscriptMarkdown.segments("""
            # Meeting Transcription

            **Date:** 2026-03-02

            ## Transcript

            **[00:00] SPEAKER_00:** We agreed.

            **[00:06] SPEAKER_01:** Then we left.
            """) == [
                TranscriptSegment(start: 0, end: 6, text: "We agreed.", speaker: "SPEAKER_00"),
                TranscriptSegment(start: 6, end: 6, text: "Then we left.", speaker: "SPEAKER_01"),
            ])
        #expect(TranscriptMarkdown.segments("Only text.\nMore.").map(\.text) == ["Only text. More."])
    }

    @Test func aNoteWithSomethingAddedIsATranscript() {
        let note = TranscriptMarkdown.note(audioFileName: "a.opus", stamp: "x", duration: 1, audioOnly: false)
        #expect(TranscriptMarkdown.note(in: note) == .waiting)
        #expect(TranscriptMarkdown.note(in: note + "My own words.\n") == nil)
        #expect(TranscriptMarkdown.note(in: note + "\n**Last error:** It broke.\n") == .waiting)
    }
}
