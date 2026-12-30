import AVCore
import Foundation
import Testing
@testable import AvaNevis

private actor SummariesDouble: SummaryLibrary, SummaryService {
    var kept: [RecordingSummary] = []
    var state = SummaryAvailability.ready
    var job: SummaryJobState?
    var failure: (any Error)?
    private(set) var calls: [String] = []
    private var listener: AsyncStream<SummaryJobUpdate>.Continuation?

    func set(kept: [RecordingSummary]) { self.kept = kept }
    func set(state: SummaryAvailability) { self.state = state }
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
    func saveSummary(_ summary: FinishedSummary, for id: RecordingID) {}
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
    func availability(for id: RecordingID, with writer: SummaryWriter) -> SummaryAvailability { state }
    func start(_ id: RecordingID, with writer: SummaryWriter, as format: SummaryFormat?) { calls.append("start") }
    func cancel(_ id: RecordingID) { calls.append("cancel") }
    func setAppActive(_ active: Bool) {}
    func setRecording(_ isRecording: Bool) {}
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
    private let spoken = RecordBench.Spoken()
    private let model: RecordingSummaryModel

    init() {
        let services = AppServices(
            recorder: RecorderDouble(), library: LibraryDouble([sample("1")]), transcription: TranscriptionDouble(), models: UnusedModels(),
            audioDecoder: NoAudioDecoder(), directories: .temporary(), summaries: double, summaryService: double
        )
        model = RecordingSummaryModel(id: id, services: services) { [spoken] in spoken.texts.append($0) }
    }

    private func summary(_ name: String, own: Bool) -> RecordingSummary {
        RecordingSummary(
            id: SummaryID(name), text: SummaryText(overview: "Secret words of \(name)", sections: []), model: "Model",
            device: own ? SummaryDevice(model: "iPhone18,2", name: "iPhone", osVersion: "", appVersion: "") : nil, madeAt: nil,
            isOutdated: false, missing: [], languageIsUnsure: false
        )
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
        let all: [SummaryFailure] = [.unavailable(.notReady), .refused, .busy, .transcriptChanged, .unusable, .storage("Full.")]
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
}
