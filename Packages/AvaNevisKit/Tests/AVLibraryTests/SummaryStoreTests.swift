import AVCore
@testable import AVLibrary
import Foundation
import Testing

/// Summaries beside the transcript, in the desktop's files.
@Suite struct SummaryStoreTests {
    private let id = RecordingID("20261225_153000")
    private static let desktopID = RecordingID("20260302_101500")

    private static let text = SummaryText(overview: "  The show\nmoves. ", sections: [
        SummarySection(key: SummarySection.keyPoints, items: [
            SummaryItem(title: "New date", text: "The show moves to the 19th.", times: [3]),
            SummaryItem(title: "Late", text: "It ends later.", times: [3725]),
        ]),
        SummarySection(key: SummarySection.outcomes, items: [SummaryItem(text: "The show moves.")]),
        SummarySection(key: SummarySection.nextSteps, items: [
            SummaryItem(text: "Tell the florists.", owner: "Sara", due: "Wednesday", times: [5]), SummaryItem(text: "Call the shop."),
        ]),
        SummarySection(key: SummarySection.openQuestions, items: []),
    ])

    private func finished(_ library: FileRecordingLibrary, _ id: RecordingID? = nil, overview: String? = nil) async throws -> FinishedSummary {
        var text = Self.text
        if let overview { text.overview = overview }
        return FinishedSummary(
            job: WorkJobID(), text: text, source: try #require(await library.summarySource(for: id ?? self.id)), language: "de", languageIsUnsure: false,
            model: "Apple on-device model",
            device: SummaryDevice(model: "iPhone18,2", name: "iPhone", osVersion: "27.0", appVersion: "0.1"), madeAt: TestLibrary.clock,
            missing: [SummaryRange(start: 750, end: 845)],
            facts: SummaryRunFacts(seconds: 12.5, pieces: 3, merges: 1, splits: 1, retries: 2, contextTokens: 4096)
        )
    }

    private func made() async throws -> (TestLibrary, FileRecordingLibrary) {
        let files = try TestLibrary()
        let library = files.open()
        _ = try await library.commit(files.capture())
        try await library.saveTranscript(transcript([(0, 5, "Hello."), (5, 9, "Hi.")], language: "de", speaker: "Speaker 1"), for: id)
        return (files, library)
    }

    private func summaryFiles(_ files: TestLibrary) throws -> [String] { try files.names { $0.contains("summary") } }

    @Test func savedAndReadAgain() async throws {
        let (files, library) = try await made()
        #expect(try await library.summaries(for: id).isEmpty)
        try await library.saveSummary(finished(library), for: id, replacing: nil)

        let summary = try #require(await files.open().summaries(for: id).first)
        #expect(summary.text?.overview == "The show moves.")
        #expect(summary.text?.sections.map(\.key) == [SummarySection.keyPoints, SummarySection.outcomes, SummarySection.nextSteps])
        #expect(summary.text?.sections[0].items == Self.text.sections[0].items)
        #expect(summary.text?.sections[2].items == Self.text.sections[2].items)
        #expect(summary.device?.name == "iPhone" && !summary.isFromDesktop && !summary.isOutdated && !summary.languageIsUnsure)
        #expect(summary.missing == [SummaryRange(start: 750, end: 845)])
        #expect(summary.madeAt == TestLibrary.clock)
        #expect(try files.notes().isEmpty)
        #expect(try summaryFiles(files).count == 2)
    }

    /// The fields and the shapes of the desktop's `save_summary_outputs` and `ai.summary`.
    @Test func theFilesAreTheDesktops() async throws {
        let (files, library) = try await made()
        try await library.saveSummary(finished(library), for: id, replacing: nil)
        let row = try files.rows()[0]
        let stored = try #require(row["ai"]?.objectValue?["summary"]?.objectValue)
        #expect(stored["status"] == .string("completed") && stored["template"] == .string("other"))
        let markdown = try files.text(files.file("transcriptPath"))
        #expect(stored["sourceTranscriptHash"]?.stringValue == TextRules.transcriptHash(markdown))

        let name = try #require(RecordMapping.fileName(stored, "jsonPath"))
        let json = try #require(JSONValue.parse(Data(contentsOf: files[name])).value.objectValue)
        let summary = try #require(json["summary"]?.objectValue)
        #expect(summary.keys == ["summary", "template", "key_points", "outcomes_and_takeaways", "next_steps", "open_questions"])
        let point = summary["key_points"]?.arrayValue?.last?.objectValue
        #expect(point?["timestamps"] == .array([.string("01:02:05")]))
        let steps = summary["next_steps"]?.arrayValue?.compactMap(\.objectValue)
        #expect(steps?[0]["owner"] == .string("Sara") && steps?[1]["owner"] == .string("Unknown") && steps?[1]["due"] == .null)
        #expect(json["runStats"]?.objectValue?["durationMs"] == .int(12_500))
        let pageName = try #require(RecordMapping.fileName(stored, "markdownPath"))
        let page = try files.text(pageName)
        #expect(page.hasPrefix("# Zusammenfassung\n\nThe show moves.\n"))
        #expect(page.contains("- Tell the florists. (Verantwortlich: Sara; Fällig: Wednesday; Zeitstempel: 00:05)"))
        #expect(page.contains("Details may be wrong") && page.contains("12:30 - 14:05") && page.contains("## Nächste Schritte") && !page.contains("Offene Fragen"))
    }

    // MARK: The formats

    /// An entry in every part, with all it can have.
    private static func full(_ format: SummaryFormat) -> SummaryText {
        SummaryText(overview: "All of it.", sections: format.parts.map { part in
            func has(_ fact: SummaryFormat.Fact) -> Bool { part.facts.contains(fact) }
            return SummarySection(key: part.key, items: [
                SummaryItem(
                    title: part.detail.map { _ in "Words of \(part.key)" }, text: "More on \(part.key)", owner: has(.owner) ? "Sara" : nil,
                    due: has(.due) ? "Monday" : nil, note: part.facts.contains { $0 != .owner && $0 != .due } ? "Dana" : nil, times: [65]
                ),
                SummaryItem(text: "Nobody said more"),
            ])
        })
    }

    private func save(_ text: SummaryText, _ format: SummaryFormat, tag: String?, in files: TestLibrary, _ library: FileRecordingLibrary) async throws -> (JSONObject, String) {
        var summary = try await finished(library)
        (summary.text, summary.format, summary.tag, summary.language) = (text, format, tag, "en")
        try await library.saveSummary(summary, for: id, replacing: nil)
        let stored = try #require(files.rows()[0]["ai"]?.objectValue?["summary"]?.objectValue)
        let name = try #require(RecordMapping.fileName(stored, "jsonPath")), pageName = try #require(RecordMapping.fileName(stored, "markdownPath"))
        let json = try #require(JSONValue.parse(Data(contentsOf: files[name])).value.objectValue)
        #expect(stored["template"] == .string(format.rawValue) && stored["templateVersion"] == .string("tag-templates-v1"))
        #expect(stored["tag"] == .optional(tag))
        return (json, try files.text(pageName))
    }

    @Test(arguments: SummaryFormat.allCases) func everyFormatIsSavedAndReadAgain(_ format: SummaryFormat) async throws {
        let (files, library) = try await made()
        let text = Self.full(format)
        let (json, page) = try await save(text, format, tag: format.rawValue, in: files, library)
        let summary = try #require(json["summary"]?.objectValue)
        #expect(summary.keys == ["summary", "template"] + format.parts.map(\.key) && summary["template"] == .string(format.rawValue))
        for part in format.parts {
            let entry = try #require(summary[part.key]?.arrayValue?.first?.objectValue)
            let names = [part.text.name, part.detail?.name].compactMap(\.self) + part.facts.map(\.rawValue)
            #expect(entry.keys == names + [part.hasSeveralTimes ? "timestamps" : "timestamp"], "\(part.key)")
        }
        #expect(!page.contains("Format:"))
        let read = try #require(await files.open().summaries(for: id).first)
        #expect(read.text == text && read.format == format)
    }

    @Test func nobodyNoDayAndNoTime() async throws {
        let (files, library) = try await made()
        let (json, _) = try await save(Self.full(.call), .call, tag: nil, in: files, library)
        let step = json["summary"]?.objectValue?["next_steps"]?.arrayValue?.last?.objectValue
        #expect(step == JSONObject([("step", .string("Nobody said more")), ("owner", .string("Unknown")), ("due", .null), ("timestamp", .null)]))
        #expect(json["summary"]?.objectValue?["outcomes_and_commitments"]?.arrayValue?.last?.objectValue?["party"] == .string("Unknown"))
    }

    @Test func thePageNamesTagFormatAndFacts() async throws {
        let (files, library) = try await made()
        let quote = SummaryText(overview: "All.", sections: [SummarySection(key: "notable_quotes", items: [SummaryItem(text: "Yes.", note: "Dana", times: [4])])])
        let (json, page) = try await save(quote, .interview, tag: "podcast", in: files, library)
        #expect(json["summary"]?.objectValue?["key_qa"] == .array([]))
        #expect(page.contains("**Tag:** Podcast\n**Format:** Interview\n**Model:**") && page.contains("- Yes. (Speaker: Dana; Timestamp: 00:04)"))
        #expect(!page.contains("None captured."))
        // Without a tag the format is named, unless it is General.
        let (_, other) = try await save(quote, .interview, tag: nil, in: files, library)
        #expect(other.contains("**Format:** Interview") && !other.contains("**Tag:**"))
        // The desktop's page of a meeting says of every part that there is nothing.
        let (_, meeting) = try await save(SummaryText(overview: "All.", sections: []), .meeting, tag: "meeting", in: files, library)
        #expect(meeting.contains("## Risks\n\nNone captured.") && meeting.components(separatedBy: "None captured.").count == 6)
    }

    /// The tag is the one the summary was asked with, and the recording keeps its own.
    @Test func aSummaryWritesNoTag() async throws {
        let (files, library) = try await made()
        try await library.setTag("lecture", for: id)
        #expect(try await library.summarySource(for: id)?.tag == "lecture")
        var summary = try await finished(library)
        (summary.format, summary.tag) = (.call, "lecture")
        try await library.setTag("music", for: id)
        try await library.saveSummary(summary, for: id, replacing: nil)
        let row = try files.rows()[0]
        #expect(row["tag"] == .string("music") && row["ai"]?.objectValue?["summary"]?.objectValue?["tag"] == .string("lecture"))
    }

    @Test func whatTheNamesOfAnEntryMean() throws {
        func read(_ template: String, _ part: String, _ entry: String) throws -> (SummaryItem?, SummaryFormat?) {
            let file = #"{"summary": {"summary": "All.", \#(template)"\#(part)": [\#(entry)]}, "metadata": {}}"#
            let contents = try #require(SummaryFile.read(Data(file.utf8)))
            return (contents.text.sections.first?.items.first, contents.format)
        }
        // Here the theme is what it is about, and there it is the kind of an idea.
        let theme = #"{"summary": "Bees on roofs.", "theme": "The city", "timestamps": ["00:04", "00:09"]}"#
        for template in [#""template": "interview", "#, ""] {
            #expect(try read(template, "background_and_themes", theme).0 == SummaryItem(title: "The city", text: "Bees on roofs.", times: [4, 9]))
        }
        #expect(try read(#""template": "brainstorm", "#, "ideas_explored", #"{"idea": "A cafe", "theme": "Food"}"#).0 == SummaryItem(text: "A cafe", note: "Food"))
        // Names that the desktop takes too.
        #expect(try read("", "problem_or_goal", #"{"goal": "More visitors"}"#).0 == SummaryItem(text: "More visitors"))
        #expect(try read("", "action_items", #"{"action": "Call", "owner": "Sara"}"#).0 == SummaryItem(text: "Call", owner: "Sara"))
        #expect(try read("", "key_findings", #"{"title": "Fluid", "detail": "In the joint"}"#).0 == SummaryItem(title: "Fluid", text: "In the joint"))
        #expect(try read("", "key_findings", #"{"detail": "In the joint"}"#).0 == SummaryItem(text: "In the joint"))
        // A part and a format that a later desktop can have.
        let (item, format) = try read(#""template": "sermon", "#, "verses", #"{"verse": "One", "meaning": "Two", "speaker": "Dana"}"#)
        #expect(item == SummaryItem(title: "One", text: "Two", note: "Dana") && format == nil)
        #expect(try read("", "verses", #"{"theme": "Hope"}"#).0 == SummaryItem(text: "Hope"))
        // Also in a part that another format has: here it can have other names.
        let topic = try read(#""template": "sermon", "#, "topics", #"{"title": "Budget", "description": "Costs doubled"}"#).0
        #expect(topic == SummaryItem(title: "Budget", text: "Costs doubled"))
        #expect(try read(#""template": "music", "#, "musical_ideas", "{}").1 == .music)
    }

    @Test func theWordsOfASharedSummary() {
        for (language, words) in SummaryLabels.table {
            let groups = words.map { $0.components(separatedBy: " | ") }
            let keys = [SummaryLabels.pageKeys, SummaryLabels.fieldKeys, SummaryLabels.tagKeys, SummaryLabels.sectionKeys]
            #expect(groups.map(\.count) == keys.map(\.count) && groups.joined().allSatisfy { !$0.isEmpty }, "\(language)")
        }
        // Every part of every format has words of its own.
        #expect(Set(SummaryFormat.allCases.flatMap(\.parts).map(\.key)) == Set(SummaryLabels.sectionKeys))
        #expect(RecordingTag.all.map(\.slug) == SummaryFormat.allCases.map(\.rawValue))
        let german = SummaryLabels(language: "de", prose: "")
        #expect(german.due == "Fällig" && german.tag("meeting") != "meeting" && !german.fact(.speaker).isEmpty)
        #expect(SummaryLabels(language: "de-AT", prose: "").title == "Zusammenfassung")
        #expect(SummaryLabels(language: "xx", prose: "").section("next_steps") == "Next Steps")
        #expect(SummaryLabels(language: "en", prose: "").section("action_items") == "Action Items")
        #expect(SummaryLabels(language: "en", prose: "").section("new_part") == "New part")
        #expect(SummaryLabels(language: "zh", prose: "會議").section("key_points") == "要點")
    }

    /// The one that the page shows first.
    private func current(_ library: FileRecordingLibrary, _ id: RecordingID? = nil) async throws -> SummaryID {
        try #require(await library.summaries(for: id ?? self.id).first?.id)
    }

    /// Whoever agreed to replace one has not seen what came later.
    @Test func onlyTheOneThatSomebodyAgreedToReplaceGoes() async throws {
        let (files, library) = try await made()
        try await library.saveSummary(finished(library, overview: "First."), for: id, replacing: nil)
        let first = try await current(library)
        try await library.saveSummary(finished(library, overview: "Second."), for: id, replacing: nil)
        try await library.saveSummary(finished(library, overview: "Third."), for: id, replacing: first)
        #expect(try await files.open().summaries(for: id).map(\.text?.overview) == ["Third.", "Second."])
        #expect(try summaryFiles(files).count == 4)
        // It is gone already.
        try await library.saveSummary(finished(library, overview: "Fourth."), for: id, replacing: first)
        #expect(try await library.summaries(for: id).map(\.text?.overview) == ["Fourth.", "Third.", "Second."])
    }

    /// The app ended between saving it and removing its job.
    @Test func theSummaryOfAJobIsSavedOnce() async throws {
        let (files, library) = try await made()
        let summary = try await finished(library)
        #expect(try await !library.summaryIsSaved(by: summary.job, for: id))
        try await library.saveSummary(summary, for: id, replacing: nil)
        let before = try (files.rows(), summaryFiles(files))
        #expect(before.1.allSatisfy { $0.contains(summary.job.rawValue.uuidString.lowercased()) })
        let reopened = files.open()
        #expect(try await reopened.summaryIsSaved(by: summary.job, for: id))
        #expect(try await !reopened.summaryIsSaved(by: WorkJobID(), for: id))
        // Labels gave the transcript another hash since.
        try await reopened.saveTranscript(transcript([(0, 5, "Something else.")]), for: id)
        let changed = try files.rows()
        try await reopened.saveSummary(summary, for: id, replacing: nil)
        #expect(try files.rows() == changed && summaryFiles(files) == before.1)
    }

    @Test func aNewOneTakesThePlaceOfTheEarlier() async throws {
        let (files, library) = try await made()
        try await library.saveSummary(finished(library), for: id, replacing: nil)
        let first = try summaryFiles(files)
        try await library.saveSummary(finished(library, overview: "Second."), for: id, replacing: current(library))
        #expect(try await library.summaries(for: id).map(\.text?.overview) == ["Second."])
        #expect(try summaryFiles(files).count == 2 && Set(summaryFiles(files)).isDisjoint(with: first))
    }

    @Test func oneOfADownloadedModelNamesItAndIsReplacedTooButNotTheDesktops() async throws {
        let files = try desktop()
        let library = files.open()
        var summary = try await finished(library, Self.desktopID)
        (summary.model, summary.modelID) = ("Gemma 4 E4B", ModelID(rawValue: "gemma-4-e4b-it-gguf"))
        try await library.saveSummary(summary, for: Self.desktopID, replacing: nil)
        let stored = try files.rows()[0]["ai"]?.objectValue?["summary"]?.objectValue
        #expect(stored?["modelId"] == .string("mobile-gemma-4-e4b-it-gguf") && stored?["model"] == .string("Gemma 4 E4B"))
        try await library.saveSummary(finished(library, Self.desktopID, overview: "Second."), for: Self.desktopID, replacing: current(library, Self.desktopID))
        #expect(try await library.summaries(for: Self.desktopID).map(\.isFromDesktop) == [false, true])
        #expect(try await library.summaries(for: Self.desktopID).first?.text?.overview == "Second.")
        #expect(try summaryFiles(files).count == 4)
    }

    @Test func aSummarySaysWhoWroteItOnlyWhenThisAppMadeIt() async throws {
        let files = try desktop()
        let library = files.open()
        #expect(try await library.summaries(for: Self.desktopID).map(\.writer) == [nil])
        try await library.saveSummary(finished(library, Self.desktopID), for: Self.desktopID, replacing: nil)
        #expect(try await library.summaries(for: Self.desktopID).map(\.writer) == [.apple, nil])
        var summary = try await finished(library, Self.desktopID)
        (summary.model, summary.modelID) = ("Gemma 4 E4B", ModelID(rawValue: "gemma-4-e4b-it-gguf"))
        try await library.saveSummary(summary, for: Self.desktopID, replacing: current(library, Self.desktopID))
        #expect(try await files.open().summaries(for: Self.desktopID).map(\.writer) == [.downloaded(ModelID(rawValue: "gemma-4-e4b-it-gguf")), nil])
    }

    @Test func outdatedAfterTheTranscriptChanges() async throws {
        let (files, library) = try await made()
        let early = try await finished(library), late = try await finished(library)
        try await library.saveSummary(early, for: id, replacing: nil)
        try await library.saveTranscript(transcript([(0, 5, "Something else.")]), for: id)
        #expect(try await library.summaries(for: id).map(\.isOutdated) == [true])
        #expect(try summaryFiles(files).count == 2)
        // Made from the old transcript and finished too late.
        await #expect(throws: SummarySaveError.transcriptChanged) { try await library.saveSummary(late, for: self.id, replacing: nil) }
        #expect(try await library.summaries(for: id).count == 1 && files.notes().isEmpty)
    }

    // MARK: Beside the desktop's

    private static let desktopSummary = """
    {"summary": {"summary": "خلاصهٔ جلسه", "template": "interview", "key_qa": [{"question": "Why?", "answer_summary": "Because.", "timestamp": "00:04"}],
      "notable_quotes": [{"quote": "Yes.", "speaker": "Dana", "timestamp": null}],
      "action_items": [{"task": "Send it", "owner": "Unknown", "due": "null", "timestamp": "99:99:99"}, "x"], "later": 3},
     "metadata": {"model": "Qwen", "generatedAt": "2026-03-02T11:00:00Z"}}
    """

    private func desktop() throws -> TestLibrary {
        let files = try TestLibrary()
        try files.seedDesktop()
        try files.write(Self.desktopSummary, to: "meeting_20260302_101500.summary.json")
        try files.write("# Summary\n\nخلاصهٔ جلسه\n", to: "meeting_20260302_101500.summary.md")
        return files
    }

    /// Older desktop releases did not say which names a summary knew: then it knew none.
    @Test func aNameMakesASummaryWithoutNamesOutdated() async throws {
        let files = try desktop()
        var rows = try files.rows()
        for name in [nil, "Zoë"] {
            var ai = try #require(rows[0]["ai"]?.objectValue)
            ai["diarization"] = .object(JSONObject([("speakerNames", .object(JSONObject(name.map { [("Speaker 1", .string($0))] } ?? [])))]))
            var stored = try #require(ai["summary"]?.objectValue)
            stored["sourceTranscriptHash"] = .string(TextRules.transcriptHash(desktopTranscript))
            stored["speakerNamesHash"] = nil
            ai["summary"] = .object(stored)
            rows[0]["ai"] = .object(ai)
            try files.write(String(decoding: JSONValue.array(rows.map(JSONValue.object)).serialized(), as: UTF8.self), to: "meetings.json")
            #expect(try await files.open().summaries(for: Self.desktopID).first?.isOutdated == (name != nil))
        }
    }

    @Test func aDesktopSummaryOfAnotherFormat() async throws {
        let summary = try #require(await desktop().open().summaries(for: Self.desktopID).first)
        #expect(summary.isFromDesktop && summary.model == "Qwen" && summary.isOutdated)
        #expect(summary.text?.overview == "خلاصهٔ جلسه")
        #expect(summary.text?.sections.map(\.key) == ["key_qa", "notable_quotes", "action_items"])
        #expect(summary.format == .interview)
        #expect(summary.text?.sections[0].items == [SummaryItem(title: "Why?", text: "Because.", times: [4])])
        #expect(summary.text?.sections[1].items == [SummaryItem(text: "Yes.", note: "Dana")])
        #expect(summary.text?.sections[2].items.first?.owner == nil && summary.text?.sections[2].items.first?.due == nil)
    }

    @Test func bothAreKept() async throws {
        let files = try desktop()
        let library = files.open()
        let before = try files.rows()[0]
        // Nobody can agree to replace the desktop's, and it stays even then.
        try await library.saveSummary(finished(library, Self.desktopID), for: Self.desktopID, replacing: current(library, Self.desktopID))
        try await library.saveSummary(finished(library, Self.desktopID, overview: "Second."), for: Self.desktopID, replacing: current(library, Self.desktopID))
        #expect(try await library.summaries(for: Self.desktopID).map(\.isFromDesktop) == [false, true])
        #expect(try files.text("meeting_20260302_101500.summary.json") == Self.desktopSummary)
        #expect(try summaryFiles(files).count == 4)
        let row = try files.rows()[0]
        // Word for word, and nothing else of the record changed.
        #expect(row["mobileKeptSummaries"]?.arrayValue?.first == before["ai"]?.objectValue?["summary"])
        #expect(row["ai"]?.objectValue?["diarization"] == before["ai"]?.objectValue?["diarization"])
        for key in before.keys where key != "ai" { #expect(row[key] == before[key]) }

        // Without ours the desktop's is the current one again, and the record as it was.
        let ours = try #require(await library.summaries(for: Self.desktopID).first)
        try await library.deleteSummary(ours.id, for: Self.desktopID)
        #expect(try files.rows()[0] == before)
        #expect(try summaryFiles(files).count == 2)
    }

    @Test func deletingTheDesktopsKeepsOurs() async throws {
        let files = try desktop()
        let library = files.open()
        try await library.saveSummary(finished(library, Self.desktopID), for: Self.desktopID, replacing: nil)
        let theirs = try #require(await library.summaries(for: Self.desktopID).last)
        try await library.deleteSummary(theirs.id, for: Self.desktopID)
        #expect(try await library.summaries(for: Self.desktopID).map(\.isFromDesktop) == [false])
        #expect(try files.rows()[0]["mobileKeptSummaries"] == nil && summaryFiles(files).count == 2)
        await #expect(throws: SummarySaveError.notFound) { try await library.deleteSummary(theirs.id, for: Self.desktopID) }
    }

    @Test func unreadableAndMissingFiles() async throws {
        let files = try desktop()
        try files.write("{", to: "meeting_20260302_101500.summary.json")
        #expect(try await files.open().summaries(for: Self.desktopID).map(\.text) == [nil])
        // The Markdown can still be shared.
        let library = files.open()
        let id = try #require(await library.summaries(for: Self.desktopID).first?.id)
        #expect(try await String(contentsOf: library.exportSummary(id, for: Self.desktopID), encoding: .utf8).contains("خلاصهٔ جلسه"))
    }

    // MARK: All or nothing

    @Test(arguments: [LibraryStep.transcriptFilesNoted, .transcriptWritten, .metadataSaved, .transcriptFilesDropped])
    func aCrashLeavesOneWholeSummary(at step: LibraryStep) async throws {
        let (files, library) = try await made()
        try await library.saveSummary(finished(library), for: id, replacing: nil)
        let second = try await finished(library, overview: "Second."), first = try await current(library)
        files.failures.cut(at: step)
        await #expect(throws: PowerCut.self) { try await library.saveSummary(second, for: self.id, replacing: first) }
        files.failures.cut(at: nil)
        let reopened = files.open()
        let saved = step == .metadataSaved || step == .transcriptFilesDropped
        #expect(try await reopened.summaries(for: id).map(\.text?.overview) == [saved ? "Second." : "The show moves."])
        #expect(try summaryFiles(files).count == 2 && files.notes().isEmpty)
    }

    /// The note about the files cannot be read at one start: the next one still clears them.
    @Test func aNoteThatCannotBeReadOnceIsKept() async throws {
        let (files, library) = try await made()
        let summary = try await finished(library)
        files.failures.cut(at: .transcriptWritten)
        await #expect(throws: PowerCut.self) { try await library.saveSummary(summary, for: self.id, replacing: nil) }
        files.failures.cut(at: nil)
        let note = try #require(try files.notes().first)
        let path = files.directories.recordings.appendingPathComponent(note).path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        _ = try await files.open().summaries(for: id)
        #expect(try files.notes() == [note])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        _ = try await files.open().summaries(for: id)
        #expect(try summaryFiles(files).isEmpty && files.notes().isEmpty)
    }

    @Test(arguments: [".json", ".md", "meetings.json"])
    func aFullDiskKeepsTheEarlierOne(refusing suffix: String) async throws {
        let (files, library) = try await made()
        try await library.saveSummary(finished(library), for: id, replacing: nil)
        let before = try summaryFiles(files)
        let second = try await finished(library, overview: "Second."), first = try await current(library)
        files.failures.refuse { $0.hasSuffix(suffix) && ($0.contains("summary-") || suffix == "meetings.json") }
        await #expect(throws: LibraryError.self) { try await library.saveSummary(second, for: self.id, replacing: first) }
        files.failures.refuse { _ in false }
        #expect(try await library.summaries(for: id).map(\.text?.overview) == ["The show moves."])
        #expect(try summaryFiles(files) == before)
    }

    // MARK: With the rest of the library

    @Test func deletedAndRestoredWithTheRecording() async throws {
        let files = try desktop()
        let library = files.open()
        try await library.saveSummary(finished(library, Self.desktopID), for: Self.desktopID, replacing: nil)
        let before = try summaryFiles(files)
        try await library.delete(Self.desktopID)
        #expect(try summaryFiles(files).isEmpty)
        let entry = try #require(await library.recentlyDeleted().first)
        try await library.restore(entry.id)
        #expect(try summaryFiles(files) == before)
        #expect(try await library.summaries(for: Self.desktopID).compactMap(\.text).count == 2)
        try await library.delete(Self.desktopID)
        let again = try #require(await library.recentlyDeleted().first)
        try await library.deletePermanently(again.id)
        #expect(try summaryFiles(files).isEmpty)
    }

    @Test func theSourceHasTheNamesOfTheSpeakers() async throws {
        let (files, _) = try await made()
        try files.name([("Speaker 1", "Zoë \"Z\"")])
        let source = try #require(await files.open().summarySource(for: id))
        #expect(source.segments.map(\.speaker) == ["Zoë \"Z\"", "Zoë \"Z\""] && source.language == "de")
        // Python: hashlib.sha256(json.dumps({"Speaker 1": 'Zoë "Z"'}, sort_keys=True, ensure_ascii=False).encode()).hexdigest()
        #expect(source.speakerNamesHash == "sha256:5aa520c9d0ecb12ee041e275572a6686299f9f4cda2d7c15f395356fbe633b3c")
    }

    @Test func aSpeakerIsRenamedLater() async throws {
        let (files, library) = try await made()
        try await library.saveSummary(finished(library), for: id, replacing: nil)
        #expect(try await library.summaries(for: id).first?.isOutdated == false)
        try files.name([("Speaker 1", "Sara")])
        #expect(try await files.open().summaries(for: id).first?.isOutdated == true)
    }

    @Test func aFileFarTooLargeIsNotRead() async throws {
        let (files, library) = try await made()
        try await library.saveSummary(finished(library), for: id, replacing: nil)
        let name = try #require(summaryFiles(files).first { $0.hasSuffix(".json") })
        try files.write(files.text(name) + String(repeating: " ", count: Int(SummaryFile.largest)), to: name)
        let summary = try #require(await files.open().summaries(for: id).first)
        #expect(summary.text == nil && !summary.isFromDesktop)
    }

    @Test func shared() async throws {
        let (_, library) = try await made()
        try await library.saveSummary(finished(library), for: id, replacing: nil)
        let summary = try #require(await library.summaries(for: id).first)
        let url = try await library.exportSummary(summary.id, for: id)
        #expect(url.lastPathComponent.hasSuffix("(summary).md"))
        #expect(try String(contentsOf: url, encoding: .utf8).contains("Details may be wrong"))
        // To copy: the same words with their warning, and no Markdown.
        let copied = try await library.plainSummary(summary.id, for: id)
        #expect(copied.contains("Details may be wrong") && !copied.contains("**") && !copied.contains("# "))
        #expect(copied.contains(try #require(summary.text).overview))
        await #expect(throws: SummarySaveError.notFound) { try await library.plainSummary(SummaryID("gone"), for: id) }
    }
}
