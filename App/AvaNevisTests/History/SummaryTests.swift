import AVCore
import AVModels
import Foundation
import Testing
@testable import AvaNevis

private func Request(writer: SummaryWriter = .apple, format: SummaryFormat? = nil, replaces: String? = nil) -> SummaryRequest {
    SummaryRequest(writer: writer, format: format, replaces: replaces.map(SummaryID.init(rawValue:)))
}

private actor SummariesDouble: SummaryLibrary, SummaryService {
    var kept: [RecordingSummary] = []
    var state = SummaryAvailability.ready
    /// Writers that do not know the recording's language.
    var withoutTheLanguage: Set<SummaryWriter> = []
    var job: SummaryJobState?
    var failure: (any Error)?
    private(set) var calls: [String] = []
    private(set) var started: [SummaryRequest] = []
    private var request: SummaryRequest?
    /// As it comes back from disk after a restart.
    func set(request: SummaryRequest?) { self.request = request }
    func request(for id: RecordingID) -> SummaryRequest? { request }
    private var listener: AsyncStream<SummaryJobUpdate>.Continuation?

    func set(kept: [RecordingSummary]) { self.kept = kept }
    func set(state: SummaryAvailability) { self.state = state }
    func set(withoutTheLanguage: Set<SummaryWriter>) { self.withoutTheLanguage = withoutTheLanguage }
    func set(failure: (any Error)?) { self.failure = failure }
    func send(_ state: SummaryJobState?, for id: RecordingID) {
        job = state
        listener?.yield(SummaryJobUpdate(recordingID: id, state: state))
    }
    var isFollowed: Bool { listener != nil }

    func summaries(for id: RecordingID) throws -> [RecordingSummary] {
        if let failure { throw failure }
        return kept
    }
    func summarySource(for id: RecordingID) -> SummarySource? { nil }
    func saveSummary(_ summary: FinishedSummary, for id: RecordingID, replacing replaced: SummaryID?) {}
    func summaryIsSaved(by job: WorkJobID, for id: RecordingID) -> Bool { false }
    func deleteSummary(_ summary: SummaryID, for id: RecordingID) throws {
        calls.append("delete \(summary.rawValue)")
        if let failure { throw failure }
        kept.removeAll { $0.id == summary }
    }
    func exportSummary(_ summary: SummaryID, for id: RecordingID) throws -> URL {
        if let failure { throw failure }
        return URL(filePath: "/\(summary.rawValue).md")
    }
    func plainSummary(_ summary: SummaryID, for id: RecordingID) throws -> String {
        if let failure { throw failure }
        return "Words of \(summary.rawValue)"
    }
    func availability(for id: RecordingID, with writer: SummaryWriter) -> SummaryAvailability {
        withoutTheLanguage.contains(writer) ? .unsupportedLanguage("fa") : state
    }
    func start(_ id: RecordingID, _ request: SummaryRequest) {
        calls.append("start")
        started.append(request)
    }
    func cancel(_ id: RecordingID) { calls.append("cancel") }
    func jobState(for id: RecordingID) -> SummaryJobState? { job }
    func jobStates() -> [RecordingID: SummaryJobState] { job.map { [RecordingID("job"): $0] } ?? [:] }
    func jobUpdates() -> AsyncStream<SummaryJobUpdate> {
        let (stream, continuation) = AsyncStream.makeStream(of: SummaryJobUpdate.self)
        listener = continuation
        return stream
    }
}

@MainActor @Suite struct RecordingSummaryModelTests {
    private let id = RecordingID("1")
    private let double = SummariesDouble()
    private let library = LibraryDouble([sample("1")])
    private let preferences = AppPreferences(defaults: UserDefaults(suiteName: "summary-\(UUID().uuidString)")!)
    private let spoken = RecordBench.Spoken()
    private let model: RecordingSummaryModel
    private let services: AppServices

    init() {
        services = AppServices(
            recorder: RecorderDouble(), library: library, transcription: TranscriptionDouble(), models: UnusedModels(),
            audioDecoder: NoAudioDecoder(), directories: .temporary(), summaries: double, summaryService: double
        )
        model = RecordingSummaryModel(id: id, services: services) { [spoken] in spoken.texts.append($0) }
    }

    private func summary(_ name: String, own: Bool, format: SummaryFormat? = nil, writer: SummaryWriter? = nil) -> RecordingSummary {
        RecordingSummary(
            id: SummaryID(name), text: SummaryText(overview: "Secret words of \(name)", sections: []), model: "Model",
            device: own ? SummaryDevice(model: "iPhone18,2", name: "iPhone", osVersion: "", appVersion: "") : nil, madeAt: nil,
            isOutdated: false, missing: [], languageIsUnsure: false, format: format, writer: writer
        )
    }

    private func tag(_ tag: String?) async throws {
        try await library.setTag(tag, for: id)
        await model.load()
    }

    private func started(_ count: Int) async -> [SummaryRequest] {
        #expect(await eventually { await double.started.count == count })
        return await double.started
    }

    /// The job that was asked for last fails.
    private func fail(_ failure: SummaryFailure = .refused) async {
        await double.send(.failed(failure), for: id)
        #expect(await eventually { model.failure == failure })
    }

    private func following(_ body: () async throws -> Void) async throws {
        let running = Task { await model.run() }
        defer { running.cancel() }
        #expect(await eventually { model.availability != nil })
        try await body()
    }

    @Test func aFinishedOneIsShown() async throws {
        await double.set(kept: [summary("computer", own: false)])
        try await following {
            #expect(model.shown?.id == SummaryID("computer"))
            await double.send(.running(piece: 2, of: 3), for: id)
            #expect(await eventually { model.isWorking })
            // Of another recording.
            await double.send(.failed(.busy), for: RecordingID("2"))
            await double.set(kept: [summary("own", own: true), summary("computer", own: false)])
            await double.send(.completed, for: id)
            #expect(await eventually { model.shown?.id == SummaryID("own") && !model.isWorking })
            // The person's choice stays.
            model.shown = summary("computer", own: false)
            #expect(model.shown?.id == SummaryID("computer"))
        }
        #expect(!spoken.texts.contains("Summary cancelled"))
        #expect(!spoken.texts.isEmpty && spoken.texts.allSatisfy { !$0.contains("Secret") })
    }

    @Test func aCancelIsSaidWhenItHappened() async throws {
        try await following {
            await double.send(.running(piece: 1, of: 2), for: id)
            #expect(await eventually { model.isWorking })
            model.cancel()
            #expect(await eventually { await double.calls == ["cancel"] })
            #expect(spoken.texts.isEmpty)
            await double.send(nil, for: id)
            #expect(await eventually { spoken.texts == ["Summary cancelled"] })
        }
    }

    @Test func whatIsAskedFirst() async throws {
        model.askToMake()
        #expect(model.question == nil)
        #expect(await eventually { await double.calls == ["start"] })
        await double.set(kept: [summary("computer", own: false)])
        await model.load()
        model.askToMake()
        #expect(model.question == .makeBeside)
        await double.set(kept: [summary("computer", own: false), summary("own", own: true)])
        await model.load()
        model.askToMake()
        #expect(model.question == .makeAgain)
        #expect(await double.calls == ["start"])
    }

    @Test func failuresAreSaidInWords() async throws {
        try await following {
            await double.set(state: .turnedOff)
            await double.send(.failed(.unavailable(.turnedOff)), for: id)
            #expect(await eventually { model.failure != nil && model.availability == .turnedOff })
        }
        let all: [SummaryFailure] = [.noTranscript, .unavailable(.notReady), .refused, .busy, .transcriptChanged, .unusable, .storage("Full.")]
        #expect(Set(all.map(SummaryWording.failure)).count == all.count)
        let reasons: [SummaryAvailability] = [.deviceNotEligible, .turnedOff, .notReady, .unsupportedLanguage("fa"), .tooLittleSpeech]
        #expect(Set(reasons.compactMap(SummaryWording.unavailable)).count == reasons.count)
        #expect(SummaryWording.unavailable(.ready) == nil)
        #expect(SummaryWording.unavailable(.unsupportedLanguage("fa"))?.contains("Persian") == true)
    }

    @Test func deletingAndSharing() async throws {
        let own = summary("own", own: true)
        await double.set(kept: [own])
        await model.load()
        await model.share(own)
        #expect(model.shared?.lastPathComponent == "own.md")
        await model.delete(own)
        #expect(model.summaries.isEmpty && model.question == nil)

        await double.set(kept: [own])
        await double.set(failure: LibraryError.writeFailed("Full."))
        await model.delete(own)
        #expect(model.question == .problem(title: "The summary was not deleted", message: "Full."))
        #expect(model.problem == "Full.")
    }

    @Test func copyingASummary() async {
        let clipboard = Clipboard()
        model.copier = clipboard.copier
        await model.copy(summary("own", own: true))
        #expect(clipboard.texts == ["Words of own"] && clipboard.spoken == ["Summary copied"] && model.copies == 1)

        clipboard.isLocked = true
        await model.copy(summary("own", own: true))
        #expect(clipboard.texts.count == 1 && clipboard.spoken.count == 1 && model.copies == 1)

        await double.set(failure: LibraryError.writeFailed("Full."))
        await model.copy(summary("own", own: true))
        #expect(model.question == .problem(title: "The summary was not copied", message: "Full."))
    }

    @Test func listsOfTheDesktopHaveNames() {
        #expect(SummaryWording.section("action_items") == "Action items")
        #expect(SummaryWording.section(SummarySection.outcomes) == "Outcomes and takeaways")
        #expect(SummaryWording.madeOn(summary("a", own: false), thisModel: "x") == "Made on your computer")
        #expect(SummaryWording.madeOn(summary("a", own: true), thisModel: "iPhone18,2") == "Made on this \(HistoryText.device)")
        #expect(SummaryWording.madeOn(summary("a", own: true), thisModel: "iPhone17,1") == "Made on another iPhone")
    }

    @Test func aPlainTapFollowsTheTagAndAChosenFormatIsForOneSummary() async throws {
        try await tag("meeting")
        try await following {
            model.askToMake()
            _ = await started(1)
            await fail()
            model.askToMake(as: .interview)
            #expect(await started(2) == [Request(), Request(format: .interview)])
        }
        #expect(await library.calls == ["tag 1 meeting"])
        #expect(model.tag == "meeting")
    }

    @Test func aTagChangedWhileThePageIsOpenIsFollowed() async throws {
        try await following {
            #expect(model.nextFormat == .other)
            try await library.setTag("lecture", for: id)
            #expect(await eventually { model.nextFormat == .lecture })
        }
    }

    @Test func anotherFormatIsNamedInTheQuestion() async throws {
        let own = summary("own", own: true, format: .meeting)
        await double.set(kept: [summary("computer", own: false, format: .call), own])
        try await tag("meeting")
        model.askToMake()
        #expect(model.question == .makeAgain)
        #expect(model.otherFormat == nil)
        model.askToMake(as: .interview)
        // About the one made here, also while the computer's is shown.
        #expect(model.question == .makeInFormat(.interview, replacing: .meeting))
        try await tag("interview")
        #expect(model.otherFormat == .interview)
        model.askToMake()
        #expect(model.question == .makeInFormat(.interview, replacing: .meeting))

        // One that does not say its format.
        await double.set(kept: [summary("own", own: true)])
        await model.load()
        #expect(model.otherFormat == nil)
        model.askToMake()
        #expect(model.question == .makeAgain)

        await double.set(kept: [summary("computer", own: false, format: .call)])
        await model.load()
        #expect(model.otherFormat == nil)
        model.askToMake(as: .interview)
        #expect(model.question == .makeBeside)
        #expect(await double.calls.isEmpty)
        model.make()
        #expect(await started(1) == [Request(format: .interview)])
    }

    @Test func aCancelledQuestionLeavesNoFormatBehind() async throws {
        await double.set(kept: [summary("own", own: true, format: .other)])
        await model.load()
        model.askToMake(as: .music)
        // Cancel only closes the question.
        model.question = nil
        model.askToMake()
        model.make()
        #expect(await started(1) == [Request(replaces: "own")])
    }

    /// The person agreed to that one and that format, whatever happens before the work begins.
    @Test func whatTheQuestionNamesIsAskedFor() async throws {
        await double.set(kept: [summary("new", own: true, format: .meeting), summary("old", own: true, format: .meeting), summary("computer", own: false)])
        try await tag("lecture")
        model.shown = summary("old", own: true)
        model.askToMake()
        #expect(model.question == .makeInFormat(.lecture, replacing: .meeting))
        model.make()
        #expect(await started(1) == [Request(format: .lecture, replaces: "old")])
    }

    @Test func oneBesideTheComputersReplacesNothing() async throws {
        await double.set(kept: [summary("computer", own: false, format: .meeting)])
        try await tag("lecture")
        model.askToMake()
        model.make()
        #expect(await started(1) == [Request()])
    }

    /// The app was closed since. The job on disk says who was asked and what for.
    @Test func afterARestartTheSameIsAskedAgain() async throws {
        model.preferences = preferences
        let asked = Request(writer: .downloaded(gemma), format: .video, replaces: "own")
        await double.set(request: asked)
        await double.send(.failed(.unusable), for: id)
        try await following {
            #expect(model.failure == .unusable && model.asked == .downloaded(gemma) && model.askedFormat == .video)
            model.tryAgain()
            #expect(await started(1) == [asked])
        }
    }

    @Test func everyReasonToWaitHasItsWords() {
        let reasons: [SummaryWaitReason] = [
            .deviceBusy, .recording, .appNotActive, .deviceTooHot, .transcript, .speakers, .needsSetup, .lowMemory, .paused,
        ]
        #expect(Set(reasons.map(SummaryWording.waiting)).count == reasons.count)
    }

    @Test func aQuestionFollowsATagThatChangesUnderIt() async throws {
        await double.set(kept: [summary("own", own: true, format: .meeting)])
        try await tag("meeting")
        model.askToMake()
        #expect(model.question == .makeAgain)
        try await tag("lecture")
        #expect(model.question == .makeInFormat(.lecture, replacing: .meeting))
        // One that was picked does not depend on the tag.
        model.askToMake(as: .interview)
        try await tag("call")
        #expect(model.question == .makeInFormat(.interview, replacing: .meeting))
        // And no question comes back by itself.
        model.question = nil
        try await tag("music")
        #expect(model.question == nil)
        #expect(await double.calls.isEmpty)
    }

    @Test func tryAgainAsksForTheSameFormat() async throws {
        model.preferences = preferences
        try await following {
            model.askToMake(as: .podcast)
            _ = await started(1)
            // Too early for an answer of the service. It would not take this one.
            model.askToMake(as: .music)
            #expect(model.askedFormat == .podcast)
            await fail()
            model.tryAgain()
            #expect(await started(2) == [Request(format: .podcast), Request(format: .podcast)])
            #expect(model.question == nil)
            await fail()
            // A plain tap stays plain, and so follows the tag.
            model.askToMake()
            _ = await started(3)
            await fail()
            model.tryAgain()
            #expect(await started(4).suffix(2) == [Request(), Request()])
        }
    }

    @Test func anotherModelKeepsTheFormatAlsoAfterThePageWasLeft() async throws {
        model.preferences = preferences
        let gemma = SummaryWriter.downloaded(ModelCatalogue.summaryGemma)
        try await following {
            model.askToMake(as: .video)
            _ = await started(1)
            await fail()
            model.askToMake(instead: gemma)
            _ = await started(2)
            await fail()
        }
        let reopened = RecordingSummaryModel(id: id, services: services) { _ in }
        reopened.preferences = preferences
        #expect(reopened.askedFormat == .video && reopened.asked == gemma)
        reopened.tryAgain()
        #expect(await started(3) == [Request(format: .video), Request(writer: gemma, format: .video), Request(writer: gemma, format: .video)])
    }

    private let gemma = ModelCatalogue.summaryGemma

    /// A page with these downloaded models installed.
    private func page(installed: [ModelID] = [ModelCatalogue.summaryGemma], fit: SummaryModelFit = .fits) async -> RecordingSummaryModel {
        let store = ScriptedModelStore(separate: Dictionary(uniqueKeysWithValues: installed.map { ($0, ModelSetupState.ready) }))
        let services = AppServices(
            recorder: RecorderDouble(), library: library, transcription: TranscriptionDouble(), models: store,
            audioDecoder: NoAudioDecoder(), directories: .temporary(), summaries: double, summaryService: double
        )
        let page = RecordingSummaryModel(id: id, services: services, fit: fit) { _ in }
        page.preferences = preferences
        await page.refreshModels()
        await page.load()
        return page
    }

    @Test func onlyApplesModelInFourFormatsOftenGetsDetailsWrong() {
        let weak: [SummaryFormat] = [.appointment, .lecture, .podcast, .music]
        for format in SummaryFormat.allCases {
            #expect((SummaryWording.oftenWrong(.apple, format) != nil) == weak.contains(format))
            #expect(SummaryWording.oftenWrong(.downloaded(gemma), format) == nil)
            #expect(SummaryWording.oftenWrong(nil, format) == nil)
        }
        #expect(SummaryWording.oftenWrong(.apple, nil) == nil)
        for format in SummaryFormat.allCases {
            let caution = SummaryWording.caution(.downloaded(gemma), format)
            #expect(caution.contains("Made by AI") && caution.contains("Details may be wrong"))
            #expect(caution.contains("doctor") == (format == .appointment))
            #expect(SummaryWording.caution(.apple, format).contains("doctor") == (format == .appointment))
        }
        #expect(Set(weak.compactMap { SummaryWording.oftenWrong(.apple, $0) }).count == 4)
        #expect(SummaryWording.oftenWrong(.apple, .lecture) == "Apple Intelligence often gets details wrong in lecture summaries. Check the recording.")
    }

    @Test func beforeOneIsMadeTheSettingAndTheTagCount() async throws {
        try await library.setTag("lecture", for: id)
        let page = await page()
        #expect(page.offerBeforeMaking == .models([gemma]))
        preferences.summaryWriter = .downloaded(gemma)
        #expect(page.offerBeforeMaking == nil)
        preferences.summaryWriter = .apple
        try await library.setTag("meeting", for: id)
        await page.load()
        #expect(page.offerBeforeMaking == nil)
        try await library.setTag("music", for: id)
        #expect(await self.page(installed: []).offerBeforeMaking == .settings)
    }

    @Test func aFinishedOneIsJudgedByItsOwnWriter() async {
        let page = await page()
        preferences.summaryWriter = .apple
        #expect(page.offer(under: summary("g", own: true, format: .lecture, writer: .downloaded(gemma))) == nil)
        preferences.summaryWriter = .downloaded(gemma)
        #expect(page.offer(under: summary("a", own: true, format: .lecture, writer: .apple)) == .models([gemma]))
        #expect(page.offer(under: summary("a", own: true, format: .meeting, writer: .apple)) == nil)
        // The computer's, and one whose writer is not known.
        #expect(page.offer(under: summary("d", own: false, format: .lecture)) == nil)
        #expect(page.offer(under: summary("u", own: true, format: .lecture)) == nil)
    }

    @Test func nothingIsOfferedWhereNoDownloadedModelFits() async throws {
        try await library.setTag("podcast", for: id)
        for fit in [SummaryModelFit.tooLittleMemory, .unknown] {
            let page = await page(fit: fit)
            #expect(page.offerBeforeMaking == nil)
            #expect(page.offer(under: summary("a", own: true, format: .podcast, writer: .apple)) == nil)
        }
    }

    @Test func theOfferKeepsTheFormat() async throws {
        let own = summary("own", own: true, format: .lecture, writer: .apple)
        await double.set(kept: [own])
        try await library.setTag("meeting", for: id)
        let page = await page()
        page.askToMake(with: gemma, under: own)
        #expect(page.question == .makeAgain)
        page.make()
        #expect(await started(1) == [Request(writer: .downloaded(gemma), format: .lecture, replaces: "own")])
    }

    @Test func beforeOneIsMadeTheOfferFollowsTheTag() async throws {
        try await library.setTag("lecture", for: id)
        let page = await page()
        page.askToMake(with: gemma, under: nil)
        #expect(await started(1) == [Request(writer: .downloaded(gemma))])
    }

    @Test func theOfferUnderASummaryIsNotMadeTwice() async throws {
        let own = summary("own", own: true, format: .music, writer: .apple)
        await double.set(kept: [own])
        let page = await page()
        let running = Task { await page.run() }
        defer { running.cancel() }
        #expect(await eventually { page.availability != nil })
        await double.send(.running(piece: 1, of: 2), for: id)
        #expect(await eventually { page.isWorking })
        #expect(page.offer(under: own) == nil)
        // The card of the refusal offers the same.
        await double.send(.failed(.refused), for: id)
        #expect(await eventually { page.failure == .refused })
        #expect(page.offer(under: own) == nil)
        // One that offers something else does not.
        await double.send(.failed(.busy), for: id)
        #expect(await eventually { page.failure == .busy })
        #expect(page.offer(under: own) == .models([gemma]))
    }

    @Test func aModelWithoutTheLanguageIsNotOffered() async {
        await double.set(withoutTheLanguage: [.downloaded(gemma)])
        let page = await page()
        #expect(page.offer(under: summary("a", own: true, format: .lecture, writer: .apple)) == .settings)
    }

    @Test func theQuestionBeforeReplacingSaysItForTheModelThatWillWrite() async throws {
        await double.set(kept: [summary("own", own: true, format: .meeting, writer: .apple)])
        let page = await page()
        let warning = try #require(SummaryWording.oftenWrong(.apple, .music))
        page.askToMake(as: .music)
        #expect(page.replacingMessage(.meeting).hasSuffix(warning))
        page.askToMake(as: .interview)
        #expect(!page.replacingMessage(.meeting).contains("often"))
        page.askToMake(with: .downloaded(gemma), as: .music)
        #expect(!page.replacingMessage(nil).contains("often"))
    }

    @Test func aQuestionGoesWhenItsSummaryIsNoLongerTheCurrentOne() async throws {
        await double.set(kept: [summary("old", own: true)])
        await model.load()
        model.askToMake()
        // Nothing new: it stays.
        await model.load()
        #expect(model.question == .makeAgain)
        // Another window has made a new one.
        await double.set(kept: [summary("new", own: true)])
        await model.load()
        #expect(model.question == nil)
        // An answer that was already on its way makes nothing.
        model.make()
        #expect(!model.isWorking)

        await double.set(kept: [summary("computer", own: false)])
        await model.load()
        model.askToMake()
        #expect(model.question == .makeBeside)
        await double.set(kept: [summary("own", own: true), summary("computer", own: false)])
        await model.load()
        #expect(model.question == nil)

        model.askToMake()
        await double.set(kept: [summary("computer", own: false)])
        await model.load()
        #expect(model.question == nil)
        model.askToMake()
        await double.set(kept: [])
        await model.load()
        #expect(model.question == nil)
        #expect(await double.calls.isEmpty)
    }

    @Test func formatsHaveTheDesktopsNamesAndGeneral() {
        #expect(SummaryFormat.allCases.map(SummaryWording.formatName) == [
            "Meeting", "Appointment", "Phone / Support Call", "Interview", "Lecture / Study", "Podcast", "Video",
            "Voice Note", "Brainstorm", "Music", "General",
        ])
        #expect(SummaryWording.formatMark(.meeting, tag: "meeting") == "Recording tag")
        #expect(SummaryWording.formatMark(.other, tag: "other") == "Recording tag")
        #expect(SummaryWording.formatMark(.other, tag: nil) == "Default")
        #expect(SummaryWording.formatMark(.other, tag: "made-up") == "Default")
        #expect(SummaryWording.formatMark(.meeting, tag: nil) == nil)
        #expect(SummaryWording.formatMark(.other, tag: "meeting") == nil)
    }

    @Test func everyPartHasAHeading() {
        let words = [
            "topics": "Topics", "decisions": "Decisions", "action_items": "Action items", "risks": "Risks",
            "open_questions": "Open questions", "key_findings": "Key findings", "advice_and_guidance": "Advice and guidance",
            "next_steps": "Next steps", "instructions_or_prep": "Prep and instructions",
            "questions_to_follow_up": "Questions to follow up", "call_details": "Call details",
            "outcomes_and_commitments": "Outcomes and commitments", "unresolved_issues": "Unresolved issues",
            "background_and_themes": "Background and themes", "key_qa": "Key questions and answers",
            "notable_quotes": "Notable quotes", "signals_and_highlights": "Signals and highlights",
            "follow_up_questions": "Follow-up questions", "core_concepts": "Core concepts",
            "examples_and_cases": "Examples and cases", "key_takeaways": "Key takeaways", "study_questions": "Study questions",
            "chapters_and_segments": "Chapters and segments", "key_insights": "Key insights",
            "references_mentioned": "References mentioned", "sections": "Sections", "demos_or_steps": "Demos and steps",
            "key_thoughts": "Key thoughts", "ideas": "Ideas", "reminders_and_todos": "Reminders and to-dos",
            "problem_or_goal": "Problem or goal", "ideas_explored": "Ideas explored", "standout_concepts": "Standout concepts",
            "tradeoffs_and_concerns": "Trade-offs and concerns", "next_experiments": "Next experiments",
            "musical_ideas": "Musical ideas", "lyrics_and_themes": "Lyrics and themes",
            "mix_and_arrangement": "Mix and arrangement", "next_takes": "Next takes", "key_points": "Key points",
            "outcomes_and_takeaways": "Outcomes and takeaways",
        ]
        let keys = Set(SummaryFormat.allCases.flatMap(\.parts).map(\.key))
        #expect(keys == Set(words.keys))
        for key in keys { #expect(SummaryWording.section(key) == words[key]) }
    }
}
