import AVCore
@testable import AVLibrary
import Foundation
import Testing

private let phone = SummaryDevice(model: "iPhone18,2", name: "iPhone", osVersion: "27.0", appVersion: "0.1")

/// Speakers on the transcript, in the desktop's files.
@Suite struct SpeakerStoreTests {
    private let id = RecordingID("20261225_153000")
    private let desktopID = RecordingID("20260302_101500")
    private static let two = [SpeakerTurn(start: 0, end: 1.5, voice: 4), SpeakerTurn(start: 1.5, end: 8, voice: 2)]

    private static let spoken = Transcript(
        segments: [SpeakerLabellingTests.spoken("Are you coming? Yes, at nine."), SpeakerLabellingTests.spoken("خوب، see you *then*.", from: 5)],
        language: "de", duration: 65, engineRun: run
    )

    private func made(_ transcript: Transcript = spoken) async throws -> (TestLibrary, FileRecordingLibrary) {
        let files = try TestLibrary()
        let library = files.open()
        _ = try await library.commit(files.capture())
        try await library.saveTranscript(transcript, for: id)
        return (files, library)
    }

    private func found(_ library: FileRecordingLibrary, _ turns: [SpeakerTurn] = two, _ id: RecordingID? = nil, job: WorkJobID = WorkJobID()) async throws -> FoundSpeakers {
        FoundSpeakers(job: job, turns: turns, sourceHash: try #require(await library.speakerSource(for: id ?? self.id)).hash, facts: SpeakerRunFacts(
            model: SpeakerEngineName.model, modelRevision: "rev", requestedCompute: "cpuAndNeuralEngine", requestedSpeakers: nil, device: phone,
            seconds: 3.25, completedAt: TestLibrary.clock
        ))
    }

    private func speakerFiles(_ files: TestLibrary) throws -> [String] { try files.names { $0.hasSuffix(".speakers.json") } }

    private func lines(_ library: FileRecordingLibrary, _ id: RecordingID? = nil) async throws -> [String] {
        try #require(await library.transcript(for: id ?? self.id)).segments.map { "\($0.speaker ?? "-"): \($0.text)" }
    }

    @Test func thePhrasesAreTheSameAfterTheLinesWereSplit() async throws {
        let (_, library) = try await made()
        let before = try #require(await library.speakerSource(for: id)).phrases
        #expect(before.first == 0..<2.95 && before.count == 2)
        try await library.saveSpeakers(found(library), for: id, replacing: nil)
        #expect(try await library.speakerSource(for: id)?.phrases == before)
    }

    // MARK: Saving

    @Test func labelsAreSavedAndReadAgain() async throws {
        let (files, library) = try await made()
        #expect(try await library.speakers(for: id)?.speakers.isEmpty == true)
        #expect(try await library.speakers(for: id)?.result == nil)
        let before = try files.text(files.file("transcriptPath"))
        try await library.saveSpeakers(found(library), for: id, replacing: nil)

        let reopened = files.open()
        #expect(try await lines(reopened) == [
            "Speaker 1: Are you coming?", "Speaker 2: Yes, at nine.", "Speaker 2: خوب، see you *then*.",
        ])
        let speakers = try #require(await reopened.speakers(for: id))
        #expect(speakers.speakers.map(\.label) == ["Speaker 1", "Speaker 2"] && speakers.speakers.allSatisfy { $0.name == nil && $0.canBeNamed })
        #expect(speakers.lines == ["Speaker 1", "Speaker 2", "Speaker 2"])
        #expect(speakers.result == .init(model: SpeakerEngineName.model, speakerCount: 2, completedAt: TestLibrary.clock))
        #expect(speakers.speakers[1].sample?.lowerBound == 5)

        // The run that made the words still counts, and what stands above them is as it was.
        let transcript = try #require(await reopened.transcript(for: id))
        #expect(transcript.engineRun == run && transcript.language == "de" && transcript.duration == 65)
        let after = try files.text(files.file("transcriptPath"))
        #expect(after.components(separatedBy: "## Transcript")[0] == before.components(separatedBy: "## Transcript")[0])
        #expect(after.contains("**[00:00 - 00:01]** **Speaker 1:**\nAre you coming?\n\n**[00:01 - 00:02]** **Speaker 2:**\nYes, at nine.\n"))
        // Nothing asks about it before a new transcript.
        #expect(try await reopened.transcriptHandwork(for: id)?.isEmpty == true)
        #expect(try files.notes().isEmpty && files.transcriptFiles().count == 2 && speakerFiles(files).count == 1)
    }

    /// The fields of the desktop's `build_diarization_result` and `ai.diarization`.
    @Test func theFilesAreTheDesktops() async throws {
        let (files, library) = try await made()
        try await library.saveSpeakers(found(library), for: id, replacing: nil)
        let stored = try #require(files.rows()[0]["ai"]?.objectValue?["diarization"]?.objectValue)
        #expect(stored.keys == ["status", "model", "completedAt", "speakerCount", "speakerNames", "segmentsPath", "error"])
        let data = try Data(contentsOf: files[try #require(RecordMapping.fileName(stored, "segmentsPath"))])
        let json = try #require(JSONValue.parse(data).value.objectValue)
        #expect(json["sourceTranscriptHash"]?.stringValue == TextRules.transcriptHash(try files.text(files.file("transcriptPath"))))
        #expect(json["speakerSegments"]?.arrayValue?.first?.objectValue?["speaker"] == .string("Speaker 1"))
        #expect(json["segments"]?.arrayValue?.map { $0.objectValue?["text"]?.stringValue } == ["Are you coming?", "Yes, at nine.", "خوب، see you *then*."])
        #expect(json["mobile"]?.objectValue?["device"]?.objectValue?["model"] == .string("iPhone18,2"))
        // Nothing of a voice but its times.
        #expect(json.keys == ["status", "model", "completedAt", "audioPath", "speakerCount", "annotationSource", "device", "speakerSegments",
                              "segments", "sourceTranscriptHash", "mobile"])
        #expect(!String(decoding: data, as: UTF8.self).lowercased().contains("embedding"))
    }

    @Test func subtitlesAndTextCarryTheNames() async throws {
        let (_, library) = try await made()
        try await library.saveSpeakers(found(library), for: id, replacing: nil)
        let hash = try #require(await library.speakers(for: id)).hash
        try await library.nameSpeaker("Speaker 2", "سارا Sara", transcriptHash: hash, for: id)
        for format in TranscriptExportFormat.allCases {
            let text = try String(contentsOf: await library.exportTranscript(id, as: format), encoding: .utf8)
            #expect(text.contains("سارا Sara") && text.contains("Speaker 1") && !text.contains("Speaker 2"), "\(format)")
        }
        #expect(try await library.search("nine").hits.count == 1)
    }

    @Test func oneSpeakerLeavesTheTranscriptAsItIs() async throws {
        let (files, library) = try await made()
        let before = try files.transcriptFiles()
        try await library.saveSpeakers(found(library, [SpeakerTurn(start: 0, end: 9, voice: 1)]), for: id, replacing: nil)
        #expect(try files.transcriptFiles() == before && speakerFiles(files).count == 1)
        let speakers = try #require(await library.speakers(for: id))
        #expect(speakers.speakers.isEmpty && speakers.result?.speakerCount == 1)
        try await library.saveSpeakers(found(library, []), for: id, replacing: nil)
        #expect(try await library.speakers(for: id)?.result?.speakerCount == 0)
        #expect(try speakerFiles(files).count == 1)
    }

    /// Again with other turns, then taken off: the lines are what they were at first.
    @Test func findingAgainStartsFromTheWholeLines() async throws {
        let (files, library) = try await made()
        let first = try files.text(files.file("transcriptPath"))
        let segments = try await library.transcript(for: id)?.segments
        try await library.saveSpeakers(found(library), for: id, replacing: nil)
        try await library.saveSpeakers(found(library, [SpeakerTurn(start: 0, end: 4, voice: 0), SpeakerTurn(start: 4.9, end: 9, voice: 1)]), for: id, replacing: nil)
        #expect(try await lines(library) == ["Speaker 1: Are you coming? Yes, at nine.", "Speaker 2: خوب، see you *then*."])
        try await library.removeSpeakers(from: id, stamp: #require(library.speakers(for: id)).handwork.stamp)
        #expect(try files.text(files.file("transcriptPath")) == first)
        #expect(try await library.transcript(for: id)?.segments == segments)
        #expect(try speakerFiles(files).isEmpty && files.transcriptFiles().count == 2)
        #expect(try files.rows()[0]["ai"] == nil)
    }

    @Test func aSummaryIsOutOfDateAfterwards() async throws {
        let (_, library) = try await made()
        try await library.saveSummary(FinishedSummary(
            job: WorkJobID(), text: SummaryText(overview: "They meet.", sections: []), source: #require(library.summarySource(for: id)), language: "en",
            languageIsUnsure: false, model: "m", device: phone, madeAt: TestLibrary.clock, missing: [], facts: SummaryRunFacts()
        ), for: id, replacing: nil)
        #expect(try await library.summaries(for: id).map(\.isOutdated) == [false])
        try await library.saveSpeakers(found(library), for: id, replacing: nil)
        #expect(try await library.summaries(for: id).map(\.isOutdated) == [true])
    }

    // MARK: Bound to the transcript

    @Test func aTranscriptThatChangedMeanwhileIsNotTouched() async throws {
        let (files, library) = try await made()
        let late = try await found(library)
        try await library.saveTranscript(transcript([(0, 5, "Other words.")]), for: id)
        let before = try files.names()
        await #expect(throws: SpeakerSaveError.transcriptChanged) { try await library.saveSpeakers(late, for: self.id, replacing: nil) }
        #expect(try files.names() == before)
        try await library.markTranscriptionPending(id, request: TranscriptionRequest(engine: .appleSpeech))
        await #expect(throws: SpeakerSaveError.transcriptChanged) { try await library.speakerSource(for: self.id) }
    }

    @Test func aDeletedRecordingGetsNothingAndRestoringBringsAllBack() async throws {
        let (files, library) = try await made()
        try await library.saveSpeakers(found(library), for: id, replacing: nil)
        let hash = try #require(await library.speakers(for: id)).hash
        try await library.nameSpeaker("Speaker 1", "Sara", transcriptHash: hash, for: id)
        let before = try await library.speakers(for: id), late = try await found(library), names = try files.names()
        try await library.delete(id)
        #expect(try speakerFiles(files).isEmpty)
        await #expect(throws: LibraryError.notFound(id)) { try await library.saveSpeakers(late, for: self.id, replacing: nil) }
        let entry = try #require(await library.recentlyDeleted().first)
        #expect(entry.byteCount > Int64(TestLibrary.audio.count))
        try await library.restore(entry.id)
        #expect(try await library.speakers(for: id) == before)
        #expect(try files.names() == names)
    }

    // MARK: The hash alone

    @Test func theHashAloneIsThatOfTheSourceAndReadsNoTimings() async throws {
        let (_, library) = try await made()
        for labelled in [false, true] {
            if labelled { try await library.saveSpeakers(found(library), for: id, replacing: nil) }
            let whole = try #require(await library.speakerSource(for: id)).hash
            await library.releaseCaches()
            #expect(try await library.speakerSourceHash(for: id) == whole)
            // The timing file is only read into this.
            #expect(await library.lastRead == nil)
        }
    }

    @Test func theHashAloneIsRefusedAsTheSourceIs() async throws {
        let (files, library) = try await made()
        let audio = try files.file("audioPath"), name = try files.file("transcriptPath")
        let unknown = RecordingID("nobody")
        await #expect(throws: LibraryError.notFound(unknown)) { try await library.speakerSource(for: unknown) }
        await #expect(throws: LibraryError.notFound(unknown)) { try await library.speakerSourceHash(for: unknown) }

        let silent = try await library.commit(files.capture("silent", at: TestLibrary.clock + 60))
        #expect(try await library.speakerSource(for: silent) == nil)
        #expect(try await library.speakerSourceHash(for: silent) == nil)

        try FileManager.default.removeItem(at: files[audio])
        await #expect(throws: LibraryError.audioMissing(id)) { try await library.speakerSource(for: self.id) }
        await #expect(throws: LibraryError.audioMissing(id)) { try await library.speakerSourceHash(for: self.id) }

        // Said before the missing audio.
        try files.write(files.text(name) + "\nRemember the milk.\n", to: name)
        await #expect(throws: SpeakerSaveError.notLabelable) { try await library.speakerSource(for: self.id) }
        await #expect(throws: SpeakerSaveError.notLabelable) { try await library.speakerSourceHash(for: self.id) }

        try await library.markTranscriptionPending(id, request: TranscriptionRequest(engine: .appleSpeech))
        await #expect(throws: SpeakerSaveError.transcriptChanged) { try await library.speakerSource(for: self.id) }
        await #expect(throws: SpeakerSaveError.transcriptChanged) { try await library.speakerSourceHash(for: self.id) }
    }

    // MARK: Names

    @Test func namesAreCleanedKeptAndTakenAway() async throws {
        let (_, library) = try await made()
        try await library.saveSpeakers(found(library), for: id, replacing: nil)
        let hash = try #require(await library.speakers(for: id)).hash
        func names() async throws -> [String?] { try #require(await library.speakers(for: id)).speakers.map(\.name) }
        try await library.nameSpeaker("Speaker 1", "  Sa*ra\n--> \u{202E}", transcriptHash: hash, for: id)
        try await library.nameSpeaker("Speaker 2", "Sara", transcriptHash: hash, for: id)
        #expect(try await names() == ["Sara", "Sara"])
        try await library.nameSpeaker("Speaker 2", String(repeating: "س", count: 80), transcriptHash: hash, for: id)
        #expect(try await names()[1]?.unicodeScalars.count == 64)
        try await library.nameSpeaker("Speaker 1", " ", transcriptHash: hash, for: id)
        #expect(try await names()[0] == nil)
        await #expect(throws: SpeakerSaveError.noSuchSpeaker) { try await library.nameSpeaker("Speaker 3", "X", transcriptHash: hash, for: self.id) }
        await #expect(throws: SpeakerSaveError.transcriptChanged) { try await library.nameSpeaker("Speaker 1", "X", transcriptHash: "sha256:0", for: self.id) }
    }

    @Test(arguments: ReplacedTranscriptChoice.allCases) func namesAreNeverLostUnasked(_ choice: ReplacedTranscriptChoice) async throws {
        let (files, library) = try await made()
        try await library.saveSpeakers(found(library), for: id, replacing: nil)
        let hash = try #require(await library.speakers(for: id)).hash
        try await library.nameSpeaker("Speaker 1", "Sara", transcriptHash: hash, for: id)
        let again = try await found(library), stamp = try #require(await library.speakers(for: id)).handwork.stamp
        await #expect(throws: LibraryError.replacementNotAnswered(id)) { try await library.saveSpeakers(again, for: self.id, replacing: nil) }
        // Named once more after the answer.
        try await library.nameSpeaker("Speaker 2", "Robin", transcriptHash: hash, for: id)
        await #expect(throws: LibraryError.replacementNotAnswered(id)) {
            try await library.saveSpeakers(again, for: self.id, replacing: ReplacementAnswer(choice: choice, stamp: stamp))
        }
        let current = try #require(await library.speakers(for: id)).handwork.stamp
        try await library.saveSpeakers(again, for: id, replacing: ReplacementAnswer(choice: choice, stamp: current))
        // The same voices, and still nobody's name is guessed.
        #expect(try await library.speakers(for: id)?.speakers.map(\.name) == [nil, nil])
        let versions = try await library.transcriptVersions(for: id)
        #expect(versions.map(\.speakerNames) == (choice == .keepAlongside ? [["Sara", "Robin"]] : []))
        #expect(try speakerFiles(files).count == (choice == .keepAlongside ? 2 : 1))
        guard let version = versions.first else { return }
        #expect(try await library.transcript(for: id, version: version.id).segments.map(\.speaker) == ["Sara", "Robin", "Robin"])
        try await library.deleteTranscriptVersion(version.id, for: id)
        #expect(try speakerFiles(files).count == 1 && files.transcriptFiles().count == 2)
        #expect(try await library.speakers(for: id)?.speakers.count == 2)
    }

    @Test func removingNeedsTheStateTheUserSaw() async throws {
        let (_, library) = try await made()
        try await library.saveSpeakers(found(library), for: id, replacing: nil)
        let seen = try #require(await library.speakers(for: id))
        try await library.nameSpeaker("Speaker 1", "Sara", transcriptHash: seen.hash, for: id)
        await #expect(throws: SpeakerSaveError.transcriptChanged) { try await library.removeSpeakers(from: self.id, stamp: seen.handwork.stamp) }
    }

    @Test func aNewTranscriptTakesTheSpeakersFileWithIt() async throws {
        let (files, library) = try await made()
        try await library.saveSpeakers(found(library), for: id, replacing: nil)
        try await library.saveTranscript(transcript([(0, 5, "New.")]), for: id)
        #expect(try speakerFiles(files).isEmpty)
        #expect(try await library.speakers(for: id)?.result == nil)
    }

    // MARK: Words changed by hand

    @Test func wordsChangedByHandStayAndAreStillKnownAsSuch() async throws {
        let (files, library) = try await made()
        let name = try files.file("transcriptPath")
        try files.write(files.text(name).replacingOccurrences(of: "at nine", with: "at ten"), to: name)
        #expect(try await library.transcriptHandwork(for: id)?.textEdited == true)
        try await library.saveSpeakers(
            found(library, [SpeakerTurn(start: 0, end: 4, voice: 0), SpeakerTurn(start: 5, end: 9, voice: 1)]), for: id, replacing: nil
        )
        #expect(try await lines(library) == ["Speaker 1: Are you coming? Yes, at ten.", "Speaker 2: خوب، see you *then*."])
        #expect(try await library.transcriptHandwork(for: id)?.textEdited == true)
    }

    @Test(arguments: ["\n## My notes\n\nRemember the milk.\n", "\nRemember the milk.\n"])
    func whatIsNoSpokenLineIsNeverLost(_ note: String) async throws {
        let (files, library) = try await made()
        let name = try files.file("transcriptPath")
        try files.write(files.text(name) + note, to: name)
        await #expect(throws: SpeakerSaveError.notLabelable) { try await library.speakerSource(for: self.id) }
    }

    @Test func theTimingFileKeepsWhatThisAppDoesNotKnow() async throws {
        let (files, library) = try await made()
        let name = try files.file("captionsPath")
        try files.write(files.text(name).replacing("{", with: "{\"future\": 42, ", maxReplacements: 1), to: name)
        try await library.saveSpeakers(found(library), for: id, replacing: nil)
        let after = try files.text(files.file("captionsPath"))
        #expect(after.contains("\"future\":42") || after.contains("\"future\": 42"))
        #expect(try await library.transcript(for: id)?.segments.count == 3)
    }

    /// 4.9997 s is shown as 00:04, also once it was in a file that counts in milliseconds.
    @Test func timesStayTheSameSecond() async throws {
        let line = TranscriptSegment(
            start: 0.9996, end: 4.9997, text: "Are you coming?",
            words: [WordTiming(start: 0.9996, end: 2, text: "Are you"), WordTiming(start: 2, end: 4.9997, text: "coming?")]
        )
        let (files, library) = try await made(Transcript(segments: [line], language: "en", duration: 65, engineRun: run))
        let before = try files.text(files.file("transcriptPath"))
        #expect(before.contains("[00:00 - 00:04]"))
        try await library.saveSpeakers(found(library, [SpeakerTurn(start: 0, end: 5, voice: 0)]), for: id, replacing: nil)
        #expect(try files.text(files.file("transcriptPath")) == before)
        // Split, and put together again.
        let turns = [SpeakerTurn(start: 0, end: 2, voice: 0), SpeakerTurn(start: 2, end: 5, voice: 1)]
        for _ in 1...3 {
            try await library.saveSpeakers(found(library, turns), for: id, replacing: nil)
            #expect(try await library.speakers(for: id)?.speakers.count == 2)
            try await library.removeSpeakers(from: id, stamp: #require(await library.speakers(for: id)).handwork.stamp)
            #expect(try files.text(files.file("transcriptPath")) == before)
        }
    }

    // MARK: From the desktop

    @Test func aLineOfNobodyDoesNotStandInTheWay() async throws {
        let files = try desktop()
        let name = try files.file("transcriptPath")
        try files.write(files.text(name) + "\n**[00:12 - 00:14]** **Unknown:**\nWho was that?\n", to: name)
        let library = files.open()
        // The desktop's timings have no time for each word.
        #expect(try #require(await library.speakerSource(for: desktopID)).phrases.isEmpty)
        try await library.removeSpeakers(from: desktopID, stamp: #require(await library.speakers(for: desktopID)).handwork.stamp)
        #expect(try await lines(library, desktopID).last == "-: Who was that?")
        #expect(try await library.speakers(for: desktopID)?.speakers.isEmpty == true)
    }

    private func desktop(cues: String? = nil) throws -> TestLibrary {
        let files = try TestLibrary()
        try files.seedDesktop()
        if let cues {
            try files.write("""
                {"schemaVersion": 1, "sourceTranscriptHash": "\(TextRules.transcriptHash(desktopTranscript))", "engine": "whisper",
                 "timingPrecision": "word", "future": [1.50], "cues": [\(cues)]}
                """, to: "meeting_20260302_101500.captions.json")
        }
        return files
    }

    @Test func aDesktopResultShowsAndCanBeNamed() async throws {
        let files = try desktop()
        let library = files.open()
        let speakers = try #require(await library.speakers(for: desktopID))
        #expect(speakers.speakers.map(\.label) == ["Speaker 1", "Speaker 2"] && speakers.speakers[0].name == "Zoë <host>")
        #expect(speakers.result?.speakerCount == 2 && !SpeakerEngineName.isOwn(speakers.result?.model ?? ""))
        let before = try files.rows()[0]
        try await library.nameSpeaker("Speaker 2", "Robin", transcriptHash: speakers.hash, for: desktopID)
        #expect(try await lines(library, desktopID).map { $0.prefix(5) } == ["Zoë <", "Robin"])
        var after = try files.rows()[0]
        after["ai"] = before["ai"]
        #expect(after == before)
    }

    @Test func aDesktopTranscriptKeepsWhatThisAppDoesNotKnow() async throws {
        let files = try desktop(cues: """
            {"startMs": 100, "endMs": 2500, "text": "We agreed to ship the", "speaker": "Speaker 1", "x": 1},
            {"startMs": 2500, "endMs": 5000, "text": "quarterly roadmap on Friday.", "speaker": "Speaker 1"},
            {"startMs": 6000, "endMs": 11000, "text": "Then the onboarding checklist moves to next sprint.", "speaker": "Speaker 2"}
            """)
        let library = files.open()
        let stamp = try #require(await library.speakers(for: desktopID)).handwork.stamp
        try await library.saveSpeakers(
            found(library, [SpeakerTurn(start: 0, end: 2.5, voice: 0), SpeakerTurn(start: 2.5, end: 11, voice: 1)], desktopID), for: desktopID,
            replacing: ReplacementAnswer(choice: .replace, stamp: stamp)
        )
        #expect(try await lines(library, desktopID) == [
            "Speaker 1: We agreed to ship the", "Speaker 2: quarterly roadmap on Friday.",
            "Speaker 2: Then the onboarding checklist moves to next sprint.",
        ])
        let row = try files.rows()[0]
        #expect(row["futureField"] != nil && row["speakerNames"] != nil && row["ai"]?.objectValue?["summary"] != nil)
        #expect(row["mobileTranscriptionRun"] == nil && row["transcriptionEngine"] == .string("whisper"))
        let captions = try files.text(files.file("captionsPath"))
        #expect(captions.contains("\"future\"") && captions.contains("1.50") && captions.contains("\"x\"") && captions.contains("\"whisper\""))
        #expect(try await library.exportTranscript(desktopID, as: .srt).lastPathComponent.hasSuffix(".srt"))
        #expect(try await library.transcriptHandwork(for: desktopID)?.isEmpty == true)
        #expect(try await library.transcript(for: desktopID)?.engineRun.engineLabel == "Diarization-guided Parakeet v3")
    }

    // MARK: The job that found them

    /// The app ended between the save and the removal of the job: a second save changes nothing.
    @Test func theResultNamesItsJob() async throws {
        let (files, library) = try await made()
        let job = WorkJobID(), result = try await found(library, job: job)
        #expect(try await library.speakersAreSaved(by: job, for: id) == false)
        try await library.saveSpeakers(result, for: id, replacing: nil)
        try await library.nameSpeaker("Speaker 1", "Zoë", transcriptHash: try #require(await library.speakers(for: id)).hash, for: id)
        let before = try files.names(), reopened = files.open()
        // Though the labels have changed the hash of the transcript, and there is a name now.
        #expect(try await reopened.speakersAreSaved(by: job, for: id))
        #expect(try await reopened.speakersAreSaved(by: WorkJobID(), for: id) == false)
        try await reopened.saveSpeakers(result, for: id, replacing: nil)
        #expect(try files.names() == before)
        #expect(try await reopened.speakers(for: id)?.speakers.first?.name == "Zoë")
        // A new transcript has no speakers, whoever found those of the one before.
        try await reopened.saveTranscript(Self.spoken, for: id, replacing: ReplacementAnswer(choice: .replace, stamp: try #require(await reopened.speakers(for: id)).handwork.stamp))
        #expect(try await reopened.speakersAreSaved(by: job, for: id) == false)
    }

    // MARK: All or nothing

    @Test(arguments: [LibraryStep.transcriptFilesNoted, .transcriptWritten, .metadataSaved, .transcriptFilesDropped])
    func aCrashLeavesOneWholeResult(at step: LibraryStep) async throws {
        let (files, library) = try await made()
        let result = try await found(library)
        files.failures.cut(at: step)
        await #expect(throws: PowerCut.self) { try await library.saveSpeakers(result, for: self.id, replacing: nil) }
        files.failures.cut(at: nil)
        let reopened = files.open()
        let saved = step == .metadataSaved || step == .transcriptFilesDropped
        #expect(try await reopened.speakers(for: id)?.speakers.count == (saved ? 2 : 0))
        #expect(try await reopened.transcript(for: id)?.engineRun == run)
        #expect(try speakerFiles(files).count == (saved ? 1 : 0) && files.transcriptFiles().count == 2 && files.notes().isEmpty)
    }

    @Test(arguments: [".md", ".captions.json", ".speakers.json", "meetings.json"])
    func aFullDiskChangesNothing(refusing suffix: String) async throws {
        let (files, library) = try await made()
        let before = try files.names(), result = try await found(library)
        files.failures.refuse { $0.hasSuffix(suffix) }
        await #expect(throws: LibraryError.self) { try await library.saveSpeakers(result, for: self.id, replacing: nil) }
        files.failures.refuse { _ in false }
        #expect(try files.names() == before)
        #expect(try await library.speakers(for: id)?.speakers.isEmpty == true)
    }
}
