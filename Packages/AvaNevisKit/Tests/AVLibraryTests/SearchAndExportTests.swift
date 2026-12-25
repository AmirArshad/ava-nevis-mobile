import AVCore
@testable import AVLibrary
import Foundation
import Testing

@Suite struct SearchTests {
    private func seeded() async throws -> (TestLibrary, FileRecordingLibrary, RecordingID) {
        let files = try TestLibrary()
        let library = files.open()
        let id = try await library.commit(files.capture())
        try await library.rename(id, to: "Café résumé")
        try await library.saveTranscript(transcript([
            (0, 2, "The Übergang was naïve."), (2.5, 4, "می‌خواهم كتاب را ببينم"), (5, 6, "今日は会議です"), (7, 8, "50% of \"it\" at 9"),
        ]), for: id)
        return (files, library, id)
    }

    @Test(arguments: [
        ("CAFE", nil as Double?), ("resume cafe", nil), ("ubergang NAIVE", 0.0), ("bergan", 0.0), ("کتاب", 2.5), ("ميخواهم", 2.5),
        ("ببینم", 2.5), ("ها", nil), ("会議", 5.0), ("議", 5.0), ("50%", 7.0), ("\"it\"", 7.0), ("۵۰", 7.0),
    ])
    func words(_ query: String, _ position: Double?) async throws {
        let (_, library, id) = try await seeded()
        let hits = try await library.search(query)
        if query == "ها" {
            #expect(hits.isEmpty)
        } else {
            #expect(hits.map(\.recordingID) == [id])
            #expect(hits.map(\.position) == [position])
        }
    }

    @Test func noWordsNoHits() async throws {
        let (_, library, _) = try await seeded()
        for query in ["", "  ", "cafe missing", "ubergang ببینم", "' OR 1=1 --", "NEAR(", "*"] {
            #expect(try await library.search(query).isEmpty, "\(query)")
        }
    }

    @Test func changesShowAtOnce() async throws {
        let (files, library, id) = try await seeded()
        #expect(try await library.search("Übergang").count == 1)
        try await library.saveTranscript(transcript([(0, 2, "Something else.")]), for: id)
        #expect(try await library.search("Übergang").isEmpty)
        #expect(try await library.search("something").count == 1)
        try await library.rename(id, to: "Other name")
        #expect(try await library.search("café").isEmpty)
        try await library.delete(id)
        #expect(try await library.search("something").isEmpty)
        // Its words are not left in the index file either.
        let index = try Data(contentsOf: files.directories.search.appendingPathComponent("library-index.sqlite"))
        #expect(index.range(of: Data("something".utf8)) == nil)
    }

    /// The Markdown has whole seconds only, so short lines often share a time.
    @Test func linesAtOneTimeAreAllFound() async throws {
        let (_, library, id) = try await seeded()
        try await library.saveTranscript(transcript([(0, 0, "budget one"), (0, 0, "budget two"), (0, 0, "budget two"), (3, 4, "budget three")]), for: id)
        let hits = try await library.search("budget")
        #expect(hits.map(\.snippet) == ["budget one", "budget two", "budget three"])
        #expect(Set(hits.map(\.id)).count == 3)
    }

    @Test func aLineWithANullCharacterIsShownWhole() async throws {
        let (_, library, id) = try await seeded()
        try await library.saveTranscript(transcript([(1, 2, "before\u{0}after")]), for: id)
        #expect(try await library.search("after").map(\.snippet) == ["before\u{0}after"])
    }

    @Test func recordingsWithHitsAreNewestFirst() async throws {
        let files = try TestLibrary()
        let library = files.open()
        var ids: [RecordingID] = []
        for offset in [0.0, 200, -100, 200] {
            let id = try await library.commit(files.capture("s\(ids.count)", at: TestLibrary.clock + offset))
            try await library.saveTranscript(transcript([(0, 1, ids.count == 0 ? "nothing" : "budget")]), for: id)
            ids.append(id)
        }
        let all = try await library.recordings().map(\.id)
        #expect(try await library.search("budget").map(\.recordingID) == all.filter { $0 != ids[0] })
    }

    /// The flag sits on the folder, so a folder made again has to get it again.
    @Test func aSearchFolderMadeAgainStaysOutOfTheBackup() async throws {
        let (files, library, _) = try await seeded()
        #expect(try await library.search("naive").count == 1)
        try FileManager.default.removeItem(at: files.directories.search)
        #expect(try await library.search("naive").count == 1)
        var folder = files.directories.search
        folder.removeAllCachedResourceValues()
        #expect(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    }

    @Test func aMissingOrBrokenIndexIsMadeAgain() async throws {
        let (files, library, _) = try await seeded()
        let index = files.directories.search.appendingPathComponent("library-index.sqlite")
        #expect(try await library.search("naive").count == 1)
        try FileManager.default.removeItem(at: index)
        #expect(try await library.search("naive").count == 1)
        try Data(repeating: 7, count: 9000).write(to: index)
        #expect(try await files.open().search("naive").count == 1)
        // Damage in the middle of a file that is open.
        let size = try Data(contentsOf: index).count
        let handle = try FileHandle(forWritingTo: index)
        try handle.seek(toOffset: 4096)
        try handle.write(contentsOf: Data(repeating: 0xEE, count: size - 4096))
        try handle.close()
        #expect(try await files.open().search("naive").count == 1)
    }

    @Test func withoutAnIndexTheFilesAreRead() async throws {
        let (files, _, _) = try await seeded()
        let folder = files.directories.search
        try FileManager.default.removeItem(at: folder)
        let library = files.open()
        try await library.start()
        try FileManager.default.removeItem(at: folder)
        try Data().write(to: folder)
        #expect(try await library.search("ubergang naive").map(\.position) == [0])
    }
}

@Suite struct ExportTests {
    let id = RecordingID("20260302_101500")

    private func text(_ url: URL) throws -> String { String(decoding: try Data(contentsOf: url), as: UTF8.self) }

    @Test func markdownAndPlainTextUseTheSpeakersNames() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        let library = files.open()
        let markdown = try await library.exportTranscript(id, as: .markdown)
        #expect(markdown == files.directories.exports.appendingPathComponent("Roadmap sync.md"))
        #expect(try text(markdown) == desktopTranscript.replacingOccurrences(of: "**Speaker 1:**", with: #"**Zoë \<host\>:**"#))
        #expect(try text(await library.exportTranscript(id, as: .plainText)) == """
            Audio Transcript

            File: meeting_20260302_101500.opus
            Date: 2026-03-02 10:16:00
            Duration: 0:00:11
            Language: English
            Transcribed with: Diarization-guided Parakeet v3

            Transcript

            [00:00 - 00:05] Zoë <host>:
            We agreed to ship the quarterly roadmap on Friday.

            [00:06 - 00:11] Speaker 2:
            Then the onboarding checklist moves to next sprint.

            """)
    }

    /// The case of tests/js/subtitle-export-helpers.test.js, "strips Markdown formatting and normalizes timestamps".
    @Test func plainTextRules() {
        let markdown = [
            "# Weekly Sync", "", "**Date:** 2026-11-20", "**Language:** en", "", "---", "", "## Transcript", "",
            "**[00:00 - 00:13]** **Speaker 1:** We should **ship** this today.", "**[01:02:03 - 01:02:15]** Sounds good.",
            "***", "___", "### Notes", "Follow-up with **Alex** tomorrow.",
        ].joined(separator: "\r\n")
        #expect(TranscriptExport.plainText(markdown) == [
            "Weekly Sync", "", "Date: 2026-11-20", "Language: en", "", "Transcript", "",
            "[00:00 - 00:13] Speaker 1: We should ship this today.", "[01:02:03 - 01:02:15] Sounds good.", "Notes",
            "Follow-up with Alex tomorrow.", "",
        ].joined(separator: "\n"))
    }

    @Test func subtitlesComeFromTheTimingFile() async throws {
        let files = try TestLibrary()
        let library = files.open()
        let id = try await library.commit(files.capture())
        await #expect(throws: TranscriptExportError.noTranscript) { try await library.exportTranscript(id, as: .markdown) }
        try await library.rename(id, to: "Talk")
        try await library.saveTranscript(transcript([(0, 1.25, "Hello --> there."), (1.5, 3723.045, "Bye.")], speaker: nil), for: id)
        #expect(try text(await library.exportTranscript(id, as: .srt))
            == "1\n00:00:00,000 --> 00:00:01,250\nHello -> there.\n\n2\n00:00:01,500 --> 00:01:05,000\nBye.\n")
        #expect(try text(await library.exportTranscript(id, as: .vtt))
            == "WEBVTT\n\n00:00:00.000 --> 00:00:01.250\nHello -> there.\n\n00:00:01.500 --> 00:01:05.000\nBye.\n")
    }

    /// `-->` is not allowed anywhere in the words of a cue.
    @Test(arguments: ["a ---> b", "a -----> b", "a --> b ---> c", "a --->\u{338} b"])
    func noArrowIsLeftInACue(_ words: String) throws {
        let cues = [CaptionCue(startMs: 0, endMs: 1000, text: words, speaker: "Speaker 1")]
        let names = SpeakerNames(record: JSONObject([]))
        for text in [TranscriptExport.srt(cues, names: names), TranscriptExport.vtt(cues, names: names)] {
            // By code units, as a parser reads it: a mark after the arrow does not hide it.
            let arrows = text.utf8.split(separator: 0x0A).filter { Data($0).range(of: Data("-->".utf8)) != nil }
            #expect(arrows.map { String(decoding: $0, as: UTF8.self).prefix(2) } == ["00"])
            #expect(Data(text.utf8).range(of: Data("Speaker 1: a ->".utf8)) != nil)
        }
    }

    /// The timing file names the engine that ran, and reading it back asks for no particular one.
    @Test func appleSpeechTranscriptsExportInEveryFormat() async throws {
        let files = try TestLibrary()
        let library = files.open()
        let id = try await library.commit(files.capture())
        var spoken = transcript([(0, 1.25, "Hello there.")])
        spoken.engineRun.engine = .appleSpeech
        spoken.engineRun.engineLabel = "Apple Speech"
        try await library.saveTranscript(spoken, for: id)
        let name = try #require(RecordMapping.fileName(files.rows()[0], "captionsPath"))
        #expect(try JSONValue.parse(Data(contentsOf: files[name])).value.objectValue?["engine"] == .string("apple-speech"))
        let next = files.open()
        #expect(try text(await next.exportTranscript(id, as: .srt)) == "1\n00:00:00,000 --> 00:00:01,250\nHello there.\n")
        #expect(try text(await next.exportTranscript(id, as: .vtt)) == "WEBVTT\n\n00:00:00.000 --> 00:00:01.250\nHello there.\n")
        #expect(try text(await next.exportTranscript(id, as: .markdown)).contains("**Transcribed with:** Apple Speech\n"))
        #expect(try text(await next.exportTranscript(id, as: .plainText)).contains("[00:00 - 00:01]"))
        #expect(try await next.transcript(for: id)?.engineRun.engine == .appleSpeech)
    }

    @Test func subtitlesNeedRealTimings() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        let library = files.open()
        await #expect(throws: TranscriptExportError.subtitleTimingsInvalid) { try await library.exportTranscript(id, as: .vtt) }
        try FileManager.default.removeItem(at: files["meeting_\(id).captions.json"])
        await #expect(throws: TranscriptExportError.subtitleTimingsMissing) { try await library.exportTranscript(id, as: .srt) }
        #expect(!FileManager.default.fileExists(atPath: files.directories.exports.path))
    }

    @Test func nothingIsReplaced() async throws {
        let files = try TestLibrary()
        try files.seedDesktop()
        let library = files.open()
        try await library.prepareExportsDirectory()
        try Data("mine".utf8).write(to: files.directories.exports.appendingPathComponent("roadmap SYNC.md"))
        let names = [try await library.exportTranscript(id, as: .markdown), try await library.exportTranscript(id, as: .markdown)]
        #expect(names.map(\.lastPathComponent) == ["Roadmap sync 2.md", "Roadmap sync 3.md"])
        #expect(try text(files.directories.exports.appendingPathComponent("roadmap SYNC.md")) == "mine")
    }

    @Test(arguments: [
        ("a/b\\c:d*?\"<>|e", "a b c d e"), ("../../etc", "etc"), (".hidden. ", "hidden"), ("///", "transcript"), ("Notes.md", "Notes"),
        ("CON", "file CON"), ("گفتگو ۱", "گفتگو ۱"), ("a\u{0}b\nc", "a b c"),
    ])
    func fileNames(_ title: String, _ name: String) {
        #expect(TranscriptExport.fileBaseName(title: title) == name)
    }

    @Test func longNamesFitTheFileSystem() {
        let name = TranscriptExport.fileBaseName(title: String(repeating: "会", count: 200))
        #expect(name.utf8.count <= 200 && name.allSatisfy { $0 == "会" })
    }

    @Test func theBackupChoiceIsApplied() async throws {
        let files = try TestLibrary()
        let library = files.open()
        func excluded(_ url: URL) throws -> Bool? {
            var fresh = url
            fresh.removeAllCachedResourceValues()
            return try fresh.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        }
        try await library.setIncludedInDeviceBackup(false)
        _ = try await library.commit(files.capture())
        #expect(try excluded(files.directories.recordings) == true)
        #expect(try excluded(files.directories.search) == true)
        try await library.setIncludedInDeviceBackup(true)
        #expect(try excluded(files.directories.recordings) == false)
    }
}
