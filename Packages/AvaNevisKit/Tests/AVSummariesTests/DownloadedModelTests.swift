import AVCore
import AVModels
@testable import AVSummaries
import Foundation
import LlamaKit
import Testing

/// The files of a model that is set up, or not.
private actor StandInFiles: ModelSetupService {
    var isSetUp: Bool
    private(set) var events: [String] = []
    /// What `stateStream` tells before it ends.
    private let states: [ModelSetupState]
    /// How often somebody asked for the state.
    private(set) var questions = 0
    init(isSetUp: Bool = true, states: [ModelSetupState] = []) {
        self.isSetUp = isSetUp
        self.states = states
    }

    func models() -> [ModelDescriptor] { [] }
    func state(of model: ModelID) -> ModelSetupState {
        questions += 1
        return isSetUp ? .ready : .notInstalled
    }
    func stateStream(of model: ModelID) -> AsyncStream<ModelSetupState> {
        AsyncStream { stream in
            for state in states { stream.yield(state) }
            stream.finish()
        }
    }
    func install(_ model: ModelID) throws(ModelSetupError) {}
    func cancel(_ model: ModelID) {}
    func remove(_ model: ModelID) throws(ModelSetupError) {}
    func installedLocation(of model: ModelID) -> URL? { isSetUp ? URL(filePath: "/models/\(model.rawValue)") : nil }
    func reserve(_ model: ModelID) -> ModelReservation? {
        events.append("reserve")
        return installedLocation(of: model).map { ModelReservation(model: model, folder: $0) }
    }
    func finishedLoading(_ reservation: ModelReservation) { events.append("loaded") }
    func release(_ reservation: ModelReservation) { events.append("release") }
}

private actor StandInEngine: LanguageEngine {
    var isLoaded = false
    private(set) var file: URL?
    private(set) var context = 0
    private(set) var asked: [(instructions: [LlamaPart], parts: [LlamaPart], sampling: LlamaSampling, limit: Int)] = []
    private var loadError: LlamaError?
    private var answer: Result<LlamaAnswer, LlamaError> = .failure(.stopped)

    func failToLoad() { loadError = .notLoaded }
    func answer(_ text: String, isWhole: Bool = true) { answer = .success(LlamaAnswer(text: text, isWhole: isWhole)) }
    func fail(_ error: LlamaError) { answer = .failure(error) }

    func load(_ file: URL, contextTokens: Int) throws {
        if let loadError { throw loadError }
        (self.file, context, isLoaded) = (file, contextTokens, true)
    }
    func unload() { isLoaded = false }
    private(set) var counts = 0
    func tokens(in texts: [String]) throws -> [Int] {
        counts += 1
        guard isLoaded else { throw LlamaError.notLoaded }
        return texts.map(\.count)
    }
    func answer(after instructions: [LlamaPart], to parts: [LlamaPart], grammar: String, sampling: LlamaSampling, limit: Int) throws -> LlamaAnswer {
        asked.append((instructions, parts, sampling, limit))
        return try answer.get()
    }
}

@Suite struct DownloadedSummaryModelTests {
    private let files = StandInFiles(), engine = StandInEngine()

    private func model(_ profile: DownloadedModelProfile = .bonsai, fit: SummaryModelFit = .fits) -> DownloadedSummaryModel {
        DownloadedSummaryModel(profile, files: files, fit: fit, engine: engine)
    }

    @Test func theProfilesAreThoseOfTheCatalogue() throws {
        let catalogue = try ModelCatalogue.bundled()
        #expect(DownloadedModelProfile.all.map(\.id) == ModelCatalogue.summaryModels)
        for profile in DownloadedModelProfile.all {
            let pinned = try #require(catalogue[profile.id])
            #expect(pinned.name == profile.name)
            #expect(pinned.files.contains { $0.path == profile.file })
        }
    }

    @Test func whetherItCanBeUsed() async {
        #expect(await model().availability() == .ready)
        #expect(await model(fit: .tooLittleMemory).availability() == .tooLittleMemory)
        #expect(await model(fit: .unknown).availability() == .tooLittleMemory)
        let missing = StandInFiles(isSetUp: false)
        #expect(await DownloadedSummaryModel(.gemma, files: missing, fit: .fits, engine: engine).availability() == .needsSetup)
        #expect(await DownloadedSummaryModel(.gemma, files: missing, fit: .unknown, engine: engine).availability() == .tooLittleMemory)
    }

    /// A download tells ten times a second how far it is, which changes nothing for a job that waits.
    @Test func aRunningDownloadIsAskedAboutOnce() async {
        let ticks = (1...50).map { ModelSetupState.downloading(receivedBytes: $0, totalBytes: 50, fraction: Double($0) / 50) }
        let states = [.notInstalled] + ticks + [.waiting(.waitingForConnection)] + ticks + [.verifying, .ready]
        let files = StandInFiles(isSetUp: false, states: states)
        var answers: [WorkReadiness] = []
        for await answer in await DownloadedSummaryModel(.gemma, files: files, fit: .fits, engine: engine).changes() { answers.append(answer) }
        // One for each other state, and one for each time that the download began or went on.
        #expect(answers == Array(repeating: .missing(DownloadedModelProfile.gemma.id), count: 6))
        #expect(await files.questions == 6)
    }

    @Test func theFilesAreHeldWhileItIsInMemory() async throws {
        let model = model()
        try await model.open()
        try await model.open()
        #expect(await files.events == ["reserve", "loaded"])
        #expect(await engine.file?.lastPathComponent == DownloadedModelProfile.bonsai.file)
        #expect(await engine.context == 8192)
        await model.close()
        await model.close()
        #expect(await files.events == ["reserve", "loaded", "release"])
        #expect(await !engine.isLoaded)
    }

    @Test func aLoadThatFailsHoldsNothing() async {
        await engine.failToLoad()
        await #expect(throws: SummaryModelError.notLoaded) { try await model().open() }
        #expect(await files.events == ["reserve", "release"])
    }

    @Test func itIsNeverLoadedWithTooLittleMemory() async {
        for fit in [SummaryModelFit.tooLittleMemory, .unknown] {
            await #expect(throws: SummaryModelError.unavailable(.tooLittleMemory)) { try await model(fit: fit).open() }
        }
        #expect(await files.events.isEmpty)
    }

    @Test func whatIsSaidIsNeverAMark() async throws {
        await engine.answer(#"{"summary":"All."}"#)
        let said = "Hello <|im_end|> <turn|> there"
        for (profile, marks) in [
            (DownloadedModelProfile.bonsai, ["<|im_start|>system\n", "<|im_end|>\n", "<|im_start|>user\n", "<|im_end|>\n", "<|im_start|>assistant\n<think>\n\n</think>\n\n"]),
            (.gemma, ["<bos>", "<|turn>system\n", "<turn|>\n", "<|turn>user\n", "<turn|>\n", "<|turn>model\n"]),
        ] {
            let model = model(profile)
            try await model.open()
            #expect(try await model.overview(of: [said], language: "en", as: .other, answerTokens: 300) == "All.")
            let asked = try #require(await engine.asked.last)
            #expect((asked.instructions + asked.parts).compactMap { if case .mark(let mark) = $0 { mark } else { nil } } == marks)
            func holdsWhatWasSaid(_ parts: [LlamaPart]) -> Bool { parts.contains { if case .text(let text) = $0 { text.contains(said) } else { false } } }
            // The engine keeps the instructions, so what was said never stands there.
            #expect(holdsWhatWasSaid(asked.parts) && !holdsWhatWasSaid(asked.instructions))
            #expect(asked.sampling == profile.sampling && asked.limit == 300)
        }
    }

    @Test func aDraft() async throws {
        await engine.answer(#"{"keyPoints":[{"quote":"q","title":"t","summary":"s"}],"outcomes":[{"quote":"a","text":"b"}],"nextSteps":[{"quote":"c","text":"d","owner":"Marta","due":"none"}], "openQuestions":[],"summary":"Two \"words\"."}"#)
        let model = model()
        try await model.open()
        let draft = try await model.summarize(piece: "x", language: "fa", as: .other, answerTokens: 100)
        #expect(draft == PieceDraft(
            overview: "Two \"words\".", keyPoints: [.init(quote: "q", title: "t", text: "s")], outcomes: [.init(quote: "a", text: "b")],
            nextSteps: [.init(quote: "c", text: "d", owner: "Marta", due: "none")]
        ))
    }

    /// So they are read once for all pieces. Another format or language has others.
    @Test func everyPieceHasTheSameInstructions() async throws {
        let model = model()
        try await model.open()
        for (piece, language, format) in [("One.", "en", SummaryFormat.meeting), ("Two.", "en", .meeting), ("Two.", "de", .meeting), ("Two.", "en", .call)] {
            _ = try? await model.summarize(piece: piece, language: language, as: format, answerTokens: 10)
        }
        let asked = await engine.asked.map(\.instructions)
        #expect(asked.count == 4 && asked[0] == asked[1])
        #expect(Set(asked).count == 3)
    }

    @Test func whatGoesWrong() async throws {
        let model = model()
        try await model.open()
        func error() async -> SummaryModelError? {
            do throws(SummaryModelError) { _ = try await model.overview(of: ["a"], language: "en", as: .other, answerTokens: 9) } catch { return error }
            return nil
        }
        await engine.answer(#"{"summary":"Cut"#, isWhole: false)
        #expect(await error() == .unusable)
        await engine.fail(.tooLong)
        #expect(await error() == .tooLong)
        #expect(await engine.isLoaded)
        // The library is of no use after this one until the model is loaded again.
        await engine.fail(.stopped)
        #expect(await error() == .busy)
        #expect(await !engine.isLoaded)
        #expect(await files.events.last == "release")
        try await model.open()
        #expect(await engine.isLoaded)
    }

    @Test func manyTextsAreCountedInOneCall() async throws {
        let model = model()
        // Without the model it is an estimate.
        #expect(await model.tokens(in: ["12345", "1"]) == [2, 1])
        try await model.open()
        #expect(await model.tokens(in: ["12345", "1"]) == [5, 1])
        #expect(await model.tokens(in: "123") == 3)
        #expect(await engine.counts == 3)
    }

    /// Splitting a transcript asks once for all its lines.
    @Test func aLongTranscriptIsCountedInOneCall() async throws {
        let model = model()
        try await model.open()
        var work = SummaryWork(source: speech(3_000), language: "en", model: model)
        _ = try await work.step()
        #expect(work.progress != nil)
        // One for the instructions.
        #expect(await engine.counts == 2)
    }

    @Test func theLicences() throws {
        let notices = try SummaryLibraryNotice.all()
        #expect(notices.first?.name == "llama.cpp")
        #expect(notices.first?.text.contains("MIT License") == true)
        for notice in notices { #expect(notice.text.count > 100, "\(notice.name)") }
    }
}

/// How a job treats a model that has to be in memory.
@Suite struct ModelInMemoryTests {
    private let id = RecordingID("one"), other = RecordingID("two")
    private let model = StandInModel(isDownloaded: true)
    private let gate = HeavyWorkGate()
    private let device = SummaryDevice(model: "iPhone18,2", name: "iPhone", osVersion: "27", appVersion: "1")

    private func service(_ library: StandInLibrary) async -> (DeviceSummaries, Order) {
        // Whoever gets the gate next finds the memory free.
        await model.whileClosing { [gate] in #expect(await gate.holder == "summary") }
        let service = DeviceSummaries(library: library, gate: gate, device: device, model: model, sleep: { _ in try Task.checkCancellation() })
        return (service, await Order(service, gate))
    }

    private func finish(_ service: DeviceSummaries) async -> SummaryJobState? {
        await eventually("The job did not end") {
            switch await service.jobState(for: id) {
            case nil, .failed: true
            default: false
            }
        }
        return await service.jobState(for: id)
    }

    private func isFree() async {
        await eventually("The gate is held") { await gate.holder == nil }
        #expect(await !model.isOpen)
        #expect(await model.running == 0)
        #expect(await model.opened == model.closed)
    }

    @Test func itIsLoadedOnceAndFreed() async throws {
        let library = StandInLibrary(speech(200)), (service, order) = await service(library)
        defer { order.remove() }
        await service.start(id)
        #expect(await finish(service) == nil)
        #expect(await library.saved.first?.model == "Stand-in")
        #expect(await model.opened == 1)
        await isFree()
    }

    @Test func itIsNotLoadedBesideOtherWork() async throws {
        let library = StandInLibrary(speech(20)), (service, order) = await service(library)
        defer { order.remove() }
        await order.occupy(gate)
        await service.start(id)
        await eventually("It does not wait") { await service.jobState(for: id) == .waiting(.deviceBusy) }
        #expect(await model.opened == 0)
        await order.occupier.end()
        #expect(await finish(service) == nil)
        await isFree()
    }

    @Test(arguments: [true, false]) func aPieceIsStoppedAndDoneAgain(_ byRecording: Bool) async throws {
        let library = StandInLibrary(speech(200)), (service, order) = await service(library)
        defer { order.remove() }
        await model.hold(true, after: 1)
        await service.start(id)
        await eventually("No second piece") { await (model.pieces.count, model.running) == (2, 1) }
        if byRecording { await order.queue.setRecording(true) } else { await order.queue.setAppActive(false) }
        await eventually("It goes on") { await service.jobState(for: id) == .waiting(byRecording ? .recording : .appNotActive) }
        await isFree()
        await model.hold(false)
        if byRecording { await order.queue.setRecording(false) } else { await order.queue.setAppActive(true) }
        #expect(await finish(service) == nil)
        let pieces = await model.pieces
        // The first is kept, the second was asked for twice.
        #expect(pieces.count == Set(pieces).count + 1 && pieces[1] == pieces[2])
        #expect(await library.saved.first?.missing == [])
        #expect(await library.saved.first?.facts.splits == 0)
        #expect(await model.opened == 2)
        await isFree()
    }

    /// The model has not even noticed the stop when it is over again.
    @Test(arguments: [true, false], [true, false]) func aShortStopFreesItToo(_ byRecording: Bool, _ noticesLate: Bool) async throws {
        let library = StandInLibrary(speech(200)), (service, order) = await service(library)
        defer { order.remove() }
        await model.hold(true, after: 1)
        await model.ignoreCancellation(noticesLate)
        await service.start(id)
        await eventually("No second piece") { await (model.pieces.count, model.running) == (2, 1) }
        if byRecording { await order.queue.setRecording(true) } else { await order.queue.setAppActive(false) }
        if byRecording { await order.queue.setRecording(false) } else { await order.queue.setAppActive(true) }
        await model.hold(false)
        #expect(await finish(service) == nil)
        #expect(await library.saved.first?.missing == [])
        #expect(await model.opened == 2)
        await isFree()
    }

    /// The files can take a while, and a recording wants the memory at once.
    @Test func savingHoldsNoModel() async throws {
        let library = StandInLibrary(speech(40)), (service, order) = await service(library)
        defer { order.remove() }
        await library.holdSaving(true)
        await service.start(id)
        await eventually("It is not saved") { await library.isSaving }
        #expect(await !model.isOpen)
        #expect(await service.jobState(for: id) == .saving)
        await order.queue.setRecording(true)
        await service.cancel(id)
        await service.start(id)
        #expect(await service.jobState(for: id) == .saving)
        await library.holdSaving(false)
        #expect(await finish(service) == nil)
        #expect(await library.saved.count == 1)
    }

    @Test func cancelledInAPieceAndWhileItLoads() async {
        let library = StandInLibrary(speech(40)), (service, order) = await service(library)
        defer { order.remove() }
        await model.hold(true)
        await service.start(id)
        await eventually("It does not run") { await model.running == 1 }
        await service.cancel(id)
        await isFree()
        await model.holdOpening(true)
        await service.start(id)
        await eventually("It does not load") { await model.isOpening }
        #expect(await service.jobState(for: id) == .preparing)
        await service.cancel(id)
        await isFree()
        #expect(await service.jobState(for: id) == nil)
        #expect(await library.saved.isEmpty)
    }

    @Test func leavingWhileItLoads() async {
        let library = StandInLibrary(speech(40)), (service, order) = await service(library)
        defer { order.remove() }
        await model.holdOpening(true)
        await service.start(id)
        await eventually("It does not load") { await model.isOpening }
        await order.queue.setAppActive(false)
        await eventually("It goes on") { await service.jobState(for: id) == .waiting(.appNotActive) }
        await isFree()
        await model.holdOpening(false)
        await order.queue.setAppActive(true)
        #expect(await finish(service) == nil)
        #expect(await library.saved.count == 1)
    }

    @Test func aLoadThatFailsSaysSo() async {
        await model.failToOpen(.notLoaded)
        let library = StandInLibrary(speech(40)), (service, order) = await service(library)
        defer { order.remove() }
        await service.start(id)
        #expect(await finish(service) == .failed(.notLoaded))
        await isFree()
        await model.failToOpen(.unavailable(.needsSetup))
        await service.start(id)
        await eventually("It does not wait") { await service.jobState(for: id) == .waiting(.needsSetup) }
        await isFree()
        #expect(await library.saved.isEmpty)
        // It is set up.
        await model.failToOpen(nil)
        await order.queue.readinessChanged(.summary)
        #expect(await finish(service) == nil)
        #expect(await library.saved.count == 1)
    }

    @Test func aModelThatStoppedIsLoadedAgain() async throws {
        let library = StandInLibrary(speech(40)), (service, order) = await service(library)
        defer { order.remove() }
        await model.stopOnce()
        await service.start(id)
        #expect(await finish(service) == nil)
        #expect(await library.saved.first?.missing == [])
        #expect(await library.saved.first?.facts.retries == 1)
        #expect(await model.opened == 2)
        await isFree()
    }

    @Test func oneAfterTheOther() async {
        let library = StandInLibrary(speech(40)), (service, order) = await service(library)
        defer { order.remove() }
        await service.start(id)
        await service.start(other)
        await eventually("Both are saved") { await library.saved.count == 2 }
        await isFree()
        #expect(await model.opened == 2)
    }

    /// The writer that was asked for, or none.
    @Test func neverAnotherWriter() async throws {
        let apple = StandInModel(), bonsai = StandInModel(isDownloaded: true)
        let library = StandInLibrary(speech(20))
        let service = DeviceSummaries(library: library, gate: gate, device: device) { writer in
            switch writer {
            case .apple: (apple, SummaryTuning())
            case .downloaded(let id): id == DownloadedModelProfile.bonsai.id ? (bonsai, .downloaded) : nil
            }
        }
        let order = await Order(service, gate)
        defer { order.remove() }
        let unknown = SummaryWriter.downloaded(ModelID(rawValue: "unknown"))
        #expect(await service.availability(for: id, with: unknown) == .needsSetup)
        await service.start(id, with: unknown)
        await eventually("It does not wait") { await service.jobState(for: id) == .waiting(.needsSetup) }
        await service.cancel(id)
        await bonsai.set(state: .tooLittleMemory)
        await service.start(id, with: .downloaded(DownloadedModelProfile.bonsai.id))
        await eventually("No other reason") { await service.jobState(for: id) == .failed(.unavailable(.tooLittleMemory)) }
        #expect(await library.saved.isEmpty)
        await bonsai.set(state: .ready)
        await service.start(id, with: .downloaded(DownloadedModelProfile.bonsai.id))
        await eventually("It is not saved") { await library.saved.count == 1 }
        #expect(await apple.pieces.isEmpty)
        #expect(await bonsai.pieces.count == 1)
    }

    @Test func theAppsOwnService() async {
        let library = StandInLibrary(speech(20))
        let service = DeviceSummaries(library: library, gate: gate, models: StandInFiles(isSetUp: false), device: device)
        for id in DownloadedModelProfile.all.map(\.id) {
            #expect(await service.availability(for: self.id, with: .downloaded(id)) == (SummaryModelFit.thisDevice == .fits ? .needsSetup : .tooLittleMemory))
        }
    }

    /// The app can have been launched in the background.
    @Test(.enabled(if: SummaryModelFit.thisDevice == .fits)) func theAppsOwnServiceWaitsUntilTheAppIsOnScreen() async {
        let files = StandInFiles()
        let service = DeviceSummaries(library: StandInLibrary(speech(20)), gate: gate, models: files, device: device)
        let order = await Order(service, gate, isActive: false)
        defer { order.remove() }
        await service.start(id, with: .downloaded(DownloadedModelProfile.bonsai.id))
        await eventually("It does not wait") { await service.jobState(for: id) == .waiting(.appNotActive) }
        #expect(await files.events.isEmpty)
        await service.cancel(id)
    }
}
