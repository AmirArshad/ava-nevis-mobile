import AVCore
@testable import AVLibrary
@testable import AVSpeakers
@testable import AVSummaries
@testable import AVTranscription
import Foundation
import FoundationModels
import Testing
@testable import AVWork

/// The real order, all three real services and the real library together. Only the models and the
/// sound are made up.
@Suite(.timeLimit(.minutes(3))) struct AllThreeInTheOrderTests {
    /// Finds two speakers.
    private actor Finder: SpeakerEngine {
        nonisolated let model = SpeakerEngineName.model, requestedCompute = "none"
        private let meter: ModelMeter
        private(set) var runs = 0
        var isHeld = false
        var error: (any Error)?
        var beforeLoad: (@Sendable () async -> Void)?
        init(_ meter: ModelMeter) { self.meter = meter }
        func set(_ change: @Sendable (isolated Finder) -> Void) { change(self) }
        func revision() -> String { "1" }
        func readiness() -> WorkReadiness { .ready }
        func changes() -> AsyncStream<WorkReadiness> { AsyncStream { $0.finish() } }
        func turns(
            in audio: URL, speakers: Int?, phrases: [Range<TimeInterval>], progress: @escaping @Sendable (Double) -> Void
        ) async throws -> [SpeakerTurn] {
            runs += 1
            meter.open(.speakers)
            defer { meter.close(.speakers) }
            repeat { try await Task.sleep(for: .microseconds(200)) } while isHeld
            if let error { throw error }
            return [SpeakerTurn(start: 0, end: 20, voice: 0), SpeakerTurn(start: 20, end: 80, voice: 1)]
        }
    }

    /// A downloaded model. Every line of a transcript is a piece of its own for it.
    private actor Writer: SummaryModel {
        nonisolated let name = "Writer", id: ModelID? = DownloadedModelProfile.gemma.id, stopsOffScreen = true
        private let meter: ModelMeter
        private(set) var isOpen = false
        private(set) var pieces: [String] = []
        /// The calls after this many do not come to their end until let go.
        var free = Int.max
        var isMissing = false
        var error: SummaryModelError?, loadError: SummaryModelError?
        private(set) var loads = 0
        /// Something that happens in the last question before the model loads.
        var whenAsked: (@Sendable () async -> Void)?
        private let states = Broadcaster<WorkReadiness>()
        init(_ meter: ModelMeter) { self.meter = meter }
        func set(_ change: @Sendable (isolated Writer) -> Void) { change(self) }
        func become(missing: Bool) {
            isMissing = missing
            states.send(missing ? .missing(id) : .ready)
        }
        func availability() -> SummaryAvailability { isMissing ? .needsSetup : .ready }
        func changes() -> AsyncStream<WorkReadiness> { states.stream(initial: isMissing ? .missing(id) : .ready) }
        func supports(language: String) async -> Bool {
            await whenAsked?()
            return true
        }
        func open() throws(SummaryModelError) {
            guard !isOpen else { return }
            loads += 1
            if let loadError { throw loadError }
            isOpen = true
            meter.open(.summary)
        }
        func close() {
            guard isOpen else { return }
            isOpen = false
            meter.close(.summary)
        }
        func contextTokens() -> Int { 4096 }
        func pieceOverhead(language: String, as format: SummaryFormat) -> Int { 100 }
        func tokens(in text: String) -> Int { 1500 }
        func summarize(piece: String, language: String, as format: SummaryFormat, answerTokens: Int) async throws(SummaryModelError) -> PieceDraft {
            pieces.append(piece)
            let call = pieces.count
            repeat {
                do { try await Task.sleep(for: .microseconds(200)) } catch { throw .unusable }
            } while call > free
            if let error { throw error }
            return PieceDraft(overview: "They talk about the garden.")
        }
        func overview(of overviews: [String], language: String, as format: SummaryFormat, answerTokens: Int) -> String { "The garden." }
    }

    /// One start of the app on a folder.
    private final class App: @unchecked Sendable {
        let directories: AppDirectories
        let library: FileRecordingLibrary
        let gate: HeavyWorkGate, meter = ModelMeter(), clock = HandClock(), rest = HandClock()
        let engine: TranscriptionInTheOrderTests.Engine
        let finder: Finder, writer: Writer
        let queue: WorkQueue
        let system: FakeScheduler
        let transcription: TranscriptionQueue
        let speakers: DeviceSpeakers
        let summaries: DeviceSummaries
        private let lock = NSLock()
        private var hot = false, full = false
        /// Where the queue hears of the heat.
        let heatNotices = NotificationCenter()
        /// A change is told, as the system tells it.
        var isHot: Bool {
            get { lock.withLock { hot } }
            set {
                lock.withLock { hot = newValue }
                heatNotices.post(name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
            }
        }
        var isFull: Bool { get { lock.withLock { full } } set { lock.withLock { full = newValue } } }

        init(
            _ root: URL, isAutomatic: Bool = true, rules: OffScreenRules = OffScreenRules(), onWrite: (@Sendable () -> Void)? = nil,
            prepare: (@Sendable (App) async -> Void)? = nil
        ) async throws {
            gate = HeavyWorkGate { [rest] in try await rest.sleep($0) }
            directories = AppDirectories(root: root, exports: root.appendingPathComponent("Exports"))
            for folder in [directories.captures, directories.recordings] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            let library = FileRecordingLibrary(directories: directories)
            _ = try await library.start()
            self.library = library
            let engine = TranscriptionInTheOrderTests.Engine(meter), finder = Finder(meter), writer = Writer(meter)
            (self.engine, self.finder, self.writer) = (engine, finder, writer)
            await engine.set { $0.said = "This is what they say about the garden and the people who work in it every day, number " }
            transcription = TranscriptionQueue(
                library: library, decoder: TranscriptionInTheOrderTests.Sound(), gate: gate, directories: directories,
                environment: RunEnvironment(deviceModel: "", deviceName: "", osVersion: "", appVersion: ""),
                registrations: [.init(id: .parakeetV3) { engine }]
            )
            system = FakeScheduler(meter)
            system.state.withLock { $0.offersGraphics = true }
            let device = SummaryDevice(model: "iPhone18,2", name: "iPhone", osVersion: "27", appVersion: "1")
            speakers = DeviceSpeakers(library: library, gate: gate, engines: [DownloadedEngine.communityOne: finder], device: device)
            var tuning = SummaryTuning()
            tuning.paragraphSeconds = 1
            summaries = DeviceSummaries(library: library, gate: gate, device: device, sleep: { _ in }) { [tuning] _ in (writer, tuning) }
            let box = Box()
            queue = WorkQueue(
                gate: gate,
                store: WorkStore(
                    root: directories.workQueue,
                    writeFile: { data, url in
                        if box.app?.isFull == true { throw POSIXError(.ENOSPC) }
                        onWrite?()
                        try data.write(to: url, options: .atomic)
                        onWrite?()
                    },
                    removeFile: { url in
                        onWrite?()
                        unlink(url.path)
                        onWrite?()
                    }
                ),
                scheduler: system, rules: rules,
                recording: { id in
                    guard let recording = try? await library.recording(id) else { return .gone }
                    return recording.transcription == .completed ? .withTranscript : .withoutTranscript
                },
                isTooHot: { box.app?.isHot == true }, heatNotices: heatNotices,
                sleep: { [clock] in try await clock.sleep($0) }
            )
            box.app = self
            await prepare?(self)
            await queue.connect(transcription, for: .transcription)
            await queue.connect(speakers, for: .speakers)
            await queue.connect(summaries, for: .summary)
            await transcription.follow(queue)
            await speakers.follow(queue)
            await summaries.follow(queue)
            await speakers.setModel(DownloadedEngine.communityOne)
            await speakers.setAutomatic(isAutomatic)
            await queue.setAppActive(true)
            await queue.start()
            await transcription.resumePending()
        }

        private final class Box: @unchecked Sendable { weak var app: App? }

        func record(_ name: String) async throws -> RecordingID {
            let audio = directories.captures.appendingPathComponent("\(name).opus")
            try Data("audio".utf8).write(to: audio)
            return try await library.commit(FinishedCapture(
                sessionID: CaptureSessionID(rawValue: name), audioFile: audio, startedAt: Date(timeIntervalSince1970: 1_000), duration: 80,
                audioOnly: false, endReason: .stopped, gaps: [], markers: [], input: nil,
                transcription: TranscriptionRequest(engine: .parakeetV3, language: "en")
            ))
        }

        /// With a transcript, and nothing left to do.
        func transcribed(_ name: String) async throws -> RecordingID {
            let id = try await record(name)
            await transcription.resumePending()
            try await isDone()
            return id
        }

        func summarise(_ id: RecordingID, as format: SummaryFormat? = nil, replacing: SummaryID? = nil) async {
            await summaries.start(id, SummaryRequest(writer: .downloaded(DownloadedModelProfile.gemma.id), format: format, replaces: replacing))
        }

        func job(_ kind: WorkKind, _ id: RecordingID) async -> WorkJob? { await queue.snapshot().jobs.first { $0.kind == kind && $0.recordingID == id } }
        var orderFiles: [URL] {
            ((try? FileManager.default.contentsOfDirectory(at: directories.workQueue, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "json" }
        }
        func isFreed() async throws { try await eventually("nothing is loaded") { await gate.holder == nil && meter.isEmpty } }
        func isDone() async throws {
            try await eventually("all is done", { "\(await queue.snapshot().jobs.map { "\($0.kind) \($0.recordingID.rawValue) \($0.state)" })" }) {
                let holder = await gate.holder
                return await queue.snapshot().jobs.isEmpty && holder == nil && meter.isEmpty
            }
        }

        /// One transcript, its speakers and one summary of exactly that.
        func hasEverythingOnce(_ id: RecordingID, _ comment: Comment = "") async throws {
            #expect(try await library.recording(id)?.transcription == .completed, comment)
            #expect(try await library.transcriptVersions(for: id).isEmpty, comment)
            #expect(try await library.speakers(for: id)?.result?.speakerCount == 2, comment)
            #expect(try await library.summaries(for: id).map(\.isOutdated) == [false], comment)
            #expect(orderFiles.isEmpty, comment)
            #expect(meter.highest <= 1, comment)
        }
    }

    private func folder() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("three-\(UUID().uuidString)") }

    // MARK: One recording, one direction

    enum Moment: CaseIterable { case before, with, during }

    @Test(arguments: Moment.allCases) func aSummaryWaitsForTheTranscriptAndItsSpeakers(_ moment: Moment) async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root)
        let id = try await app.record("a")
        switch moment {
        case .before:
            await app.queue.setAppActive(false)
            await app.summarise(id)
            await app.transcription.resumePending()
            await app.queue.setAppActive(true)
        case .with:
            await app.transcription.resumePending()
            await app.summarise(id)
        case .during:
            await app.engine.set { $0.isHeld = true }
            await app.transcription.resumePending()
            try await eventually("a window runs") { await app.engine.windows.count == 1 }
            await app.summarise(id)
            #expect(await app.summaries.jobState(for: id) == .waiting(.transcript))
            await app.engine.set { $0.isHeld = false }
        }
        try await app.isDone()
        try await app.hasEverythingOnce(id)
        #expect(await app.finder.runs == 1)
        #expect(app.meter.events == [WorkKind.transcription, .speakers, .summary].flatMap { ["load \($0)", "close \($0)"] })
        #expect(await app.writer.pieces.allSatisfy { $0.contains("Speaker") })
    }

    /// The running summary is held at its next piece, and what it had is of no use any more.
    @Test func aNewTranscriptLetsTheSummaryBeginAnew() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root, isAutomatic: false)
        let id = try await app.transcribed("a")
        await app.writer.set { $0.free = 1 }
        await app.summarise(id)
        try await eventually("the second piece runs") { await app.writer.pieces.count == 2 }
        await app.engine.set { $0.said = "Now they speak of something else, which is the roof of the house and its tiles, number " }
        try await app.transcription.enqueue(id, request: TranscriptionRequest(engine: .parakeetV3, language: "en"))
        await app.writer.set { $0.free = .max }
        try await app.isDone()
        #expect(try await app.library.summaries(for: id).map(\.isOutdated) == [false])
        #expect(await app.writer.pieces.dropFirst(2).allSatisfy { $0.contains("roof") })
        #expect(app.meter.highest == 1)
    }

    /// Nobody goes on with the new transcript. The summary does with the old one. Speakers wait: the
    /// person's answer about the old transcript counts for exactly the text that it has now.
    @Test(arguments: [false, true]) func aPausedNewTranscriptIsWaitedForBySpeakersOnly(_ goesOn: Bool) async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root, isAutomatic: false)
        let id = try await app.transcribed("a")
        await app.queue.setAppActive(false)
        try await app.transcription.enqueue(id, request: TranscriptionRequest(engine: .parakeetV3, language: "en"))
        let transcription = try #require(await app.job(.transcription, id)?.id)
        try await app.queue.pause(transcription)
        await app.speakers.start(id, SpeakerRequest())
        await app.summarise(id)
        await app.queue.setAppActive(true)
        try await eventually("the summary is made") { await app.job(.summary, id) == nil }
        try await app.isFreed()
        #expect(await app.speakers.jobState(for: id) == .waiting(.transcript))
        #expect(await app.finder.runs == 0)
        if goesOn { try await app.queue.resume(transcription) } else { try await app.queue.cancel(transcription) }
        try await app.isDone()
        #expect(try await app.library.speakers(for: id)?.result?.speakerCount == 2)
        #expect(await app.finder.runs == 1)
        #expect(await app.engine.windows.count == (goesOn ? 6 : 3))
    }

    @Test func withoutATranscriptInTheEndItFailsWithThatReason() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root)
        await app.engine.set { $0.fails = true }
        let id = try await app.record("a")
        await app.transcription.resumePending()
        await app.summarise(id)
        try await eventually("it fails") { await app.summaries.jobState(for: id) == .failed(.noTranscript) }
        #expect(await app.writer.pieces.isEmpty)
    }

    /// Its own speakers stand at the end after an interruption, and it waits for them all the same.
    @Test func aSummaryWaitsForSpeakersThatWereSentToTheBack() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root, isAutomatic: false)
        let first = try await app.transcribed("a"), second = try await app.transcribed("b")
        await app.finder.set { $0.isHeld = true }
        await app.speakers.start(first, SpeakerRequest())
        try await eventually("speakers run") { await app.finder.runs == 1 }
        await app.summarise(first)
        await app.summarise(second)
        await app.queue.setRecording(true)
        try await app.isFreed()
        await app.finder.set { $0.isHeld = false }
        await app.queue.setRecording(false)
        try await app.isDone()
        let loads = app.meter.events.filter { $0.hasPrefix("load") }.suffix(4)
        #expect(loads == ["load speakers", "load summary", "load speakers", "load summary"])
        #expect(try await app.library.summaries(for: first).map(\.isOutdated) == [false])
    }

    // MARK: After the app is left

    /// What the three real services need for it: their engines, and nothing that stops them.
    @Test func allThreeGoOnWithTheSystemsLeave() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root, rules: .allProved)
        let id = try await app.record("a")
        await app.engine.set { $0.isHeld = true }
        try await app.transcription.enqueue(id, request: TranscriptionRequest(engine: .parakeetV3, language: "en"))
        await app.summarise(id)
        try await eventually("both may go on") {
            let jobs = await app.queue.snapshot().jobs
            return jobs.count == 2 && jobs.allSatisfy(\.runsAfterLeaving)
        }
        await app.queue.setAppActive(false)
        await app.engine.set { $0.isHeld = false }
        try await app.isDone()
        try await app.hasEverythingOnce(id)
        let run = try #require(app.system.runs.last)
        try await eventually("the task is completed") { !run.completions.isEmpty }
        #expect(run.completions == [true] && run.needsGraphics)
        #expect(await app.finder.runs == 1)
    }

    private enum Trouble { case takenAway, damaged }

    /// Taken away by the system: that says nothing about the recording, and it is tried again on
    /// screen. Damaged files or answers without sense are as bad there.
    @Test(arguments: WorkKind.allCases, [true, false]) func anEngineThatFailsOffScreen(_ kind: WorkKind, isTakenAway: Bool) async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root, isAutomatic: false, rules: .allProved)
        let id = kind == .transcription ? try await app.record("a") : try await app.transcribed("a")
        await app.engine.set { $0.isHeld = true }
        await app.finder.set { $0.isHeld = true }
        await app.writer.set { $0.free = 0 }
        switch kind {
        case .transcription: try await app.transcription.enqueue(id, request: TranscriptionRequest(engine: .parakeetV3, language: "en"))
        case .speakers: await app.speakers.start(id, SpeakerRequest())
        case .summary: await app.summarise(id)
        }
        try await eventually("it runs and may go on") {
            let job = await app.job(kind, id)
            return job?.runsAfterLeaving == true && !app.meter.isEmpty
        }
        await app.queue.setAppActive(false)
        await fail(app, isTakenAway ? .takenAway : .damaged)
        await app.engine.set { $0.isHeld = false }
        await app.finder.set { $0.isHeld = false }
        await app.writer.set { $0.free = .max }
        guard isTakenAway else {
            return try await eventually("it fails", { "\(String(describing: await app.job(kind, id)?.state))" }) {
                if case .failed? = await app.job(kind, id)?.state { true } else { false }
            }
        }
        try await eventually("it waits", { "\(String(describing: await app.job(kind, id)?.state))" }) {
            await app.job(kind, id)?.state == .waiting(.endedBySystem)
        }
        try await app.isFreed()
        let run = try #require(app.system.runs.last)
        try await eventually("the task is completed") { !run.completions.isEmpty }
        #expect(run.completions == [false])
        await fail(app, nil)
        await app.queue.setAppActive(true)
        try await app.isDone()
        switch kind {
        case .transcription: #expect(try await app.library.recording(id)?.transcription == .completed)
        case .speakers: #expect(try await app.library.speakers(for: id)?.result?.speakerCount == 2)
        case .summary: #expect(try await app.library.summaries(for: id).count == 1)
        }
    }

    /// The files are damaged, and the error does not say so. Tried once off screen, and then on screen,
    /// where it fails.
    @Test(arguments: WorkKind.allCases) func whatCannotBeToldApartIsDecidedOnScreen(_ kind: WorkKind) async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root, isAutomatic: false, rules: .allProved)
        let first = try await app.transcribed("a"), id = kind == .transcription ? try await app.record("b") : first
        // It begins off screen, behind something else.
        let other = try await app.transcribed("c")
        let before = await app.engine.loads
        await app.finder.set { $0.isHeld = true }
        if kind != .speakers { await app.speakers.start(other, SpeakerRequest()) }
        switch kind {
        case .transcription: try await app.transcription.enqueue(id, request: TranscriptionRequest(engine: .parakeetV3, language: "en"))
        case .speakers: await app.speakers.start(id, SpeakerRequest())
        case .summary: await app.summarise(id)
        }
        try await eventually("it may go on") { await app.job(kind, id)?.runsAfterLeaving == true }
        await app.queue.setAppActive(false)
        await app.engine.set { $0.loadError = EngineFailure.stopped("vocabulary") }
        await app.writer.set { $0.loadError = .notLoaded }
        if kind == .speakers { await fail(app, .takenAway) }
        await app.finder.set { $0.isHeld = false }
        try await eventually("it waits") { await app.job(kind, id)?.state == .waiting(.endedBySystem) }
        func tries() async -> Int {
            switch kind {
            case .transcription: await app.engine.loads - before
            case .speakers: await app.finder.runs
            case .summary: await app.writer.loads
            }
        }
        #expect(await tries() == 1)
        await app.queue.setAppActive(true)
        try await eventually("it fails") { if case .failed? = await app.job(kind, id)?.state { true } else { false } }
        #expect(await tries() == 2)
    }

    /// Everything that the system can have caused, as Apple's model or this app calls it.
    private static let ofTheSystem: [SummaryModelError] = [
        AppleSummaryModel.reason(NSError(domain: "x", code: 1)),
        AppleSummaryModel.reason(LanguageModelSession.GenerationError.decodingFailure(.init(debugDescription: ""))),
        AppleSummaryModel.reason(LanguageModelSession.GenerationError.assetsUnavailable(.init(debugDescription: ""))),
        .busy, .notLoaded,
    ]

    /// Off screen it is a pause: no failure, nothing left out of the summary, and nobody is told to set
    /// up a model.
    @Test(arguments: ofTheSystem) func anErrorOfTheSystemOffScreenLeavesNothingOut(_ error: SummaryModelError) async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root, isAutomatic: false, rules: .allProved)
        let id = try await app.transcribed("a")
        await app.writer.set { $0.free = 1 }
        await app.summarise(id)
        try await eventually("the second piece runs and may go on") {
            let isPromised = await app.job(.summary, id)?.runsAfterLeaving == true
            return await app.writer.pieces.count == 2 && isPromised
        }
        await app.queue.setAppActive(false)
        await app.writer.set { ($0.error, $0.free) = (error, .max) }
        try await eventually("it waits", { "\(String(describing: await app.job(.summary, id)?.state))" }) {
            await app.job(.summary, id)?.state == .waiting(.endedBySystem)
        }
        await app.writer.set { $0.error = nil }
        await app.queue.setAppActive(true)
        try await app.isDone()
        let summaries = try await app.library.summaries(for: id)
        #expect(summaries.count == 1 && summaries.first?.missing.isEmpty == true)
        // The second piece was asked for again, whole, and nothing else was.
        let pieces = await app.writer.pieces
        #expect(pieces.count == Set(pieces).count + 1 && pieces[1] == pieces[2])
    }

    /// The order file says who asked. What a person asked for stays theirs.
    @Test func theOriginOfATranscription() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root, isAutomatic: false)
        await app.engine.set { $0.isHeld = true }
        let early = try await app.record("a"), asked = try await app.record("b")
        _ = try await app.transcription.enqueuePending(early, request: nil, origin: .automatic)
        #expect(await app.job(.transcription, early)?.origin == .automatic)
        for origin in [WorkOrigin.person, .automatic] {
            _ = try await app.transcription.enqueuePending(asked, request: nil, origin: origin)
            #expect(await app.job(.transcription, asked)?.origin == .person)
        }
        _ = try await app.transcription.enqueuePending(early, request: nil, origin: .person)
        #expect(await app.job(.transcription, early)?.origin == .person)
        await app.engine.set { $0.isHeld = false }
        try await app.isDone()
    }

    private func fail(_ app: App, _ trouble: Trouble?) async {
        let system: any Error = NSError(domain: "com.apple.CoreML", code: 0)
        await app.engine.set { $0.error = trouble.map { $0 == .damaged ? EngineFailure.windowFailed("no") as any Error : system } }
        await app.finder.set { $0.error = trouble.map { $0 == .damaged ? SpeakerEngineError.damagedParameters as any Error : system } }
        await app.writer.set { $0.error = trouble.map { $0 == .damaged ? .unusable : .busy } }
    }

    /// A recording that ended by itself is handed over by the app, and nobody did anything.
    @Test(arguments: [true, false]) func onlyWhatThePersonDidAsksForTimeAfterLeaving(byPerson: Bool) async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root, isAutomatic: false, rules: .allProved)
        let id = try await app.record("a")
        await app.engine.set { $0.isHeld = true }
        for _ in 0..<2 { _ = try await app.transcription.enqueuePending(id, request: nil, origin: byPerson ? .person : .automatic) }
        try await eventually("it runs") { await app.engine.windows.count == 1 }
        if byPerson { try await eventually("it is asked for") { app.system.runs.count == 1 } } else {
            for _ in 0..<50 { await Task.yield() }
            #expect(app.system.runs.isEmpty)
        }
        await app.engine.set { $0.isHeld = false }
        try await app.isDone()
    }

    // MARK: Memory

    /// Each stops where it may. Then no kind loads for a while, whoever is next.
    @Test(arguments: WorkKind.allCases) func aWarningIsFollowedByARestInWhichNoKindLoads(_ kind: WorkKind) async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root, isAutomatic: false)
        let first = try await app.transcribed("a"), second = try await app.transcribed("b"), third = try await app.record("c")
        let loads = app.meter.events.count { $0.hasPrefix("load") }
        await app.engine.set { $0.isHeld = true }
        await app.finder.set { $0.isHeld = true }
        await app.writer.set { $0.free = 0 }
        let start: [WorkKind: () async -> Void] = [
            .transcription: { await app.transcription.resumePending() },
            .speakers: { await app.speakers.start(first, SpeakerRequest()) },
            .summary: { await app.summarise(second) },
        ]
        await start[kind]?()
        try await eventually("it works") { !app.meter.isEmpty }
        for other in WorkKind.allCases where other != kind { await start[other]?() }

        await app.queue.memoryWarning()
        await app.engine.set { $0.isHeld = false }
        await app.finder.set { $0.isHeld = false }
        await app.writer.set { $0.free = .max }
        try await eventually("the device rests") { app.rest.sleepers == [.seconds(10)] }
        #expect(app.meter.isEmpty)
        // More warnings and wishes change nothing about it.
        await app.queue.memoryWarning()
        let jobs = await app.queue.snapshot().jobs
        #expect(jobs.count >= 2 && jobs.allSatisfy { $0.state == .waiting(.lowMemory) })
        for job in jobs { try await app.queue.doNext(job.id) }
        for _ in 0..<200 { await Task.yield() }
        #expect(app.meter.events.count { $0.hasPrefix("load") } == loads + 1)
        #expect(app.rest.sleepers == [.seconds(10)])

        app.rest.pass()
        try await app.isDone()
        #expect(app.meter.highest == 1)
        #expect(try await app.library.recording(third)?.transcription == .completed)
        #expect(try await app.library.speakers(for: first)?.result?.speakerCount == 2)
        #expect(try await app.library.summaries(for: second).count == 1)
    }

    // MARK: What goes first

    /// Nothing else is admitted, the model goes at once, and then it goes on.
    @Test(arguments: [WorkKind.speakers, .summary]) func aRecordingStopsItAtOnce(_ kind: WorkKind) async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root, isAutomatic: false)
        let id = try await app.transcribed("a"), other = try await app.transcribed("b")
        await app.finder.set { $0.isHeld = true }
        await app.writer.set { $0.free = 1 }
        if kind == .speakers { await app.speakers.start(id, SpeakerRequest()) } else { await app.summarise(id) }
        try await eventually("it runs") { await kind == .speakers ? app.finder.runs == 1 : app.writer.pieces.count == 2 }
        if kind == .speakers { await app.summarise(other) } else { await app.speakers.start(other, SpeakerRequest()) }
        await app.queue.setRecording(true)
        // It is still held: only the interruption can end it.
        try await app.isFreed()
        #expect(app.meter.events.filter { $0.hasPrefix("load") }.count == 3)
        #expect(await app.queue.snapshot().jobs.allSatisfy { $0.state == .waiting(.recording) })
        await app.finder.set { $0.isHeld = false }
        await app.writer.set { $0.free = .max }
        await app.queue.setRecording(false)
        try await app.isDone()
        #expect(app.meter.highest == 1)
        // The first piece is kept.
        let pieces = await app.writer.pieces
        if kind == .summary { #expect(pieces.count(where: { $0 == pieces[0] }) == 1) }
    }

    /// The recording begins while the job makes itself ready.
    @Test func aRecordingDuringThePreparationsLoadsNothing() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root, isAutomatic: false)
        let id = try await app.transcribed("a")
        await app.writer.set { $0.whenAsked = { await app.queue.setRecording(true) } }
        await app.summarise(id)
        try await eventually("it waits") { await app.summaries.jobState(for: id) == .waiting(.recording) }
        try await app.isFreed()
        #expect(!app.meter.events.contains("load summary"))
        await app.writer.set { $0.whenAsked = nil }
        await app.queue.setRecording(false)
        try await app.isDone()
        #expect(try await app.library.summaries(for: id).count == 1)
    }

    // MARK: On disk

    @Test func theOrderFileSaysWhatWasAskedFor() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root, isAutomatic: false)
        let id = try await app.transcribed("a")
        try await app.library.setTag("lecture", for: id)
        await app.queue.setAppActive(false)
        await app.summarise(id, replacing: SummaryID("old"))
        func request() throws -> [String: Any] {
            let url = try #require(app.orderFiles.first)
            let file = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            #expect(file["version"] as? Int == 1 && file["kind"] as? String == "summary" && file["origin"] as? String == "person")
            #expect(file["recording"] as? String == id.rawValue)
            return try #require(file["request"] as? [String: Any])
        }
        #expect(app.orderFiles.count == 1)
        var asked = try request()
        #expect(asked["writer"] as? String == DownloadedModelProfile.gemma.id.rawValue && asked["replaces"] as? String == "old" && asked["format"] == nil)
        // Asked again: nothing changes.
        await app.summarise(id, as: .music)
        #expect(app.orderFiles.count == 1)
        // It follows the tag until the work begins, and no longer.
        try await app.library.setTag("meeting", for: id)
        await app.writer.set { $0.free = 0 }
        await app.queue.setAppActive(true)
        try await eventually("it runs") { await app.writer.pieces.count == 1 }
        asked = try request()
        #expect(asked["format"] as? String == "meeting")
        #expect(await app.summaries.request(for: id) == SummaryRequest(writer: .downloaded(DownloadedModelProfile.gemma.id), format: .meeting, replaces: SummaryID("old")))
        try await app.library.setTag("call", for: id)
        await app.writer.set { $0.free = .max }
        try await app.isDone()
        let saved = try #require(await app.library.summaries(for: id).first)
        #expect(saved.format == .meeting)
    }

    @Test func aFullDiskRunsNothingAndSaysSo() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root, isAutomatic: false)
        let id = try await app.transcribed("a")
        app.isFull = true
        await app.summarise(id)
        await app.speakers.start(id, SpeakerRequest())
        #expect(await app.summaries.jobState(for: id) == .failed(.storage("It could not be started. Check your free storage.")))
        #expect(await app.speakers.jobState(for: id) == .failed(.storage("It could not be started. Check your free storage.")))
        #expect(await app.gate.holder == nil)
        #expect(app.orderFiles.isEmpty)
        app.isFull = false
        #expect(await app.writer.pieces.isEmpty)
        await app.summarise(id)
        try await eventually("it is made") { try await app.library.summaries(for: id).count == 1 }
        #expect(await app.finder.runs == 0)
    }

    /// Another one was made while this one waited.
    @Test func onlyTheSummaryThatWasAgreedToIsReplaced() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        var app = try await App(root, isAutomatic: false)
        let id = try await app.transcribed("a")
        await app.summarise(id)
        try await app.isDone()
        let old = try #require(await app.library.summaries(for: id).first?.id)
        await app.queue.setAppActive(false)
        await app.summarise(id, replacing: old)
        var other = FinishedSummary(
            job: WorkJobID(), text: SummaryText(overview: "Another.", sections: []), source: try #require(await app.library.summarySource(for: id)),
            language: "en", languageIsUnsure: false, model: "", device: SummaryDevice(model: "", name: "", osVersion: "", appVersion: ""),
            madeAt: Date(timeIntervalSince1970: 0), missing: [], facts: SummaryRunFacts()
        )
        other.format = .music
        try await app.library.saveSummary(other, for: id, replacing: nil)
        // The agreement is on disk too.
        app = try await App(root, isAutomatic: false)
        try await app.isDone()
        let left = try await app.library.summaries(for: id)
        #expect(left.count == 2 && !left.contains { $0.id == old } && left[1].text?.overview == "Another.")
    }

    @Test func aMissingModelIsWaitedForAlsoOverARestart() async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        var app = try await App(root, isAutomatic: false)
        let id = try await app.transcribed("a")
        await app.writer.become(missing: true)
        await app.summarise(id)
        try await eventually("it waits") { await app.summaries.jobState(for: id) == .waiting(.needsSetup) }
        app = try await App(root, isAutomatic: false, prepare: { await $0.writer.become(missing: true) })
        try await eventually("it waits") { await app.summaries.jobState(for: id) == .waiting(.needsSetup) }
        // Nobody else is held up.
        let other = try await app.record("b")
        await app.transcription.resumePending()
        try await eventually("the other has a transcript") { try await app.library.recording(other)?.transcription == .completed }
        #expect(await app.writer.pieces.isEmpty)
        await app.writer.become(missing: false)
        try await app.isDone()
        #expect(try await app.library.summaries(for: id).count == 1)
    }

    @Test(arguments: [WorkKind.speakers, .summary]) func aDeletedRecordingLeavesNothing(_ kind: WorkKind) async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root, isAutomatic: false)
        let id = try await app.transcribed("a")
        await app.finder.set { $0.isHeld = true }
        await app.writer.set { $0.free = 1 }
        if kind == .speakers { await app.speakers.start(id, SpeakerRequest()) }
        await app.summarise(id)
        try await eventually("it runs") { await kind == .speakers ? app.finder.runs == 1 : app.writer.pieces.count == 2 }
        let endings = await app.queue.endings()
        let failures = Task { () -> Int in
            var count = 0
            for await ending in endings { if case .failed = ending.result { count += 1 } }
            return count
        }
        try await app.library.delete(id)
        await app.queue.recordingWasDeleted(id)
        try await app.isDone()
        #expect(app.orderFiles.isEmpty)
        try await eventually("They are still shown") {
            let (summaries, speakers) = (await app.summaries.jobStates(), await app.speakers.jobStates())
            return summaries.isEmpty && speakers.isEmpty
        }
        failures.cancel()
        #expect(await failures.value == 0)
    }

    /// The app ends while the model works on a piece, again and again. `free` pieces are finished each time.
    @Test(arguments: [0, 1]) func anAppThatEndsInTheMiddleOfASummary(free: Int) async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        var app = try await App(root, isAutomatic: false)
        let id = try await app.transcribed("a")
        await app.queue.setAppActive(false)
        await app.summarise(id)
        var folders: [URL] = [root]
        defer { for folder in folders { try? FileManager.default.removeItem(at: folder) } }
        func restart(_ prepare: @escaping @Sendable (App) async -> Void = { _ in }) async throws {
            // The one before stays where it is, as if the system had ended it there.
            let next = folder()
            try FileManager.default.copyItem(at: folders.last!, to: next)
            folders.append(next)
            app = try await App(next, isAutomatic: false, prepare: prepare)
        }
        var finished: [String] = []
        for _ in 0..<(free == 0 ? 5 : 2) {
            try await restart { await $0.writer.set { $0.free = free } }
            try await eventually("a piece runs that does not end") { await app.writer.pieces.count == free + 1 }
            finished += await app.writer.pieces.prefix(free)
        }
        try await restart()
        if free == 0 {
            try await eventually("it is given up") { if case .failed? = await app.summaries.jobState(for: id) { true } else { false } }
            #expect(await app.writer.pieces.isEmpty)
            guard case .failed(let failure)? = await app.job(.summary, id)?.state else { return }
            #expect(failure.code == "REPEATEDLY_INTERRUPTED")
        } else {
            // Each start got on by a piece, and none was made twice.
            try await app.isDone()
            finished += await app.writer.pieces
            #expect(finished.count == Set(finished).count && finished.count == 3)
            #expect(try await app.library.summaries(for: id).count == 1)
            #expect(app.orderFiles.isEmpty)
        }
    }

    // MARK: Any moment, any order

    /// The app ends before or after any write or removal of the order. Every time there is one
    /// transcript with its speakers and one summary in the end, and what is saved is not made again.
    @Test func aKillAtAnyMoment() async throws {
        let root = folder(), copies = folder()
        defer { for folder in [root, copies] { try? FileManager.default.removeItem(at: folder) } }
        try FileManager.default.createDirectory(at: copies, withIntermediateDirectories: true)
        let count = Count()
        let app = try await App(root, onWrite: {
            // A file can go while it is copied, as it could at a kill.
            try? FileManager.default.copyItem(at: root, to: copies.appendingPathComponent("\(count.next())"))
        })
        let id = try await app.record("a")
        await app.transcription.resumePending()
        await app.summarise(id)
        try await app.isDone()
        try await app.hasEverythingOnce(id)

        // A few side by side: each is a start of the whole app.
        let last = count.value
        let had = try await withThrowingTaskGroup(of: (speakers: Int, summary: Int).self) { group in
            for lane in 1...4 {
                group.addTask {
                    var had = (speakers: 0, summary: 0)
                    for number in stride(from: lane, through: last, by: 4) {
                        let saved = try await goesOn(copies.appendingPathComponent("\(number)"), id, "\(number)")
                        if saved.speakers, !saved.summary { had.speakers += 1 }
                        if saved.summary { had.summary += 1 }
                    }
                    return had
                }
            }
            return try await group.reduce(into: (speakers: 0, summary: 0)) { $0 = ($0.speakers + $1.speakers, $0.summary + $1.summary) }
        }
        // The moments between saving a result and removing its job were among them.
        #expect(had.speakers > 0 && had.summary > 1)
    }

    /// Starts the app on what a kill has left, and says what was saved by then.
    private func goesOn(_ copy: URL, _ id: RecordingID, _ comment: Comment) async throws -> (speakers: Bool, summary: Bool) {
        let directories = AppDirectories(root: copy, exports: copy), before = FileRecordingLibrary(directories: directories)
        _ = try await before.start()
        let hadTranscript = try await before.recording(id)?.transcription == .completed
        let hadSpeakers = try await before.speakers(for: id)?.result != nil
        let hadSummary = try await !before.summaries(for: id).isEmpty
        let orders = (try? FileManager.default.contentsOfDirectory(at: directories.workQueue, includingPropertiesForKeys: nil)) ?? []
        let wasAsked = orders.contains { (try? String(contentsOf: $0, encoding: .utf8))?.contains("\"summary\"") == true }
        let next = try await App(copy)
        // Before its job was on disk, nobody was told that there is one.
        if !wasAsked, !hadSummary { await next.summarise(id) }
        try await next.isDone()
        try await next.hasEverythingOnce(id, comment)
        if hadTranscript { #expect(await next.engine.windows.isEmpty, comment) }
        if hadSpeakers { #expect(await next.finder.runs == 0, comment) }
        if hadSummary { #expect(await next.writer.pieces.isEmpty, comment) }
        return (hadSpeakers, hadSummary)
    }

    private final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var number = 0
        var value: Int { lock.withLock { number } }
        func next() -> Int { lock.withLock { number += 1; return number } }
    }

    @Test(arguments: UInt64(0)..<6) func anyCommandsInAnyOrder(_ seed: UInt64) async throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try await App(root)
        var dice = RandomCommandTests.Dice(state: seed)
        var recordings: [RecordingID] = []
        for name in ["a", "b", "c"] { recordings.append(try await app.record(name)) }
        await app.transcription.resumePending()
        for id in recordings { await app.summarise(id) }
        for _ in 0..<80 {
            let job = await app.queue.snapshot().jobs.randomElement(using: &dice)?.id
            let isOn = Bool.random(using: &dice)
            switch Int.random(in: 0..<10, using: &dice) {
            case 0: if let job { try? await app.queue.doNext(job) }
            case 1: if let job { try? await app.queue.pause(job) }
            case 2: if let job { try? await app.queue.resume(job) }
            case 3: await app.queue.setRecording(isOn)
            case 4: await app.queue.setAppActive(isOn)
            case 5: await app.queue.memoryWarning()
            case 6:
                app.isHot = isOn
                app.clock.pass()
                app.rest.pass()
            case 7: await app.summarise(recordings.randomElement(using: &dice)!)
            default: try await Task.sleep(for: .microseconds(Int.random(in: 0...2_000, using: &dice)))
            }
        }
        app.isHot = false
        await app.queue.setRecording(false)
        await app.queue.setAppActive(true)
        let time = Task { while !Task.isCancelled { app.clock.pass(); app.rest.pass(); try? await Task.sleep(for: .milliseconds(1)) } }
        defer { time.cancel() }
        for job in await app.queue.snapshot().jobs { try? await app.queue.resume(job.id) }
        try await app.isDone()
        #expect(app.meter.highest == 1)
        #expect(app.orderFiles.isEmpty)
        for id in recordings {
            #expect(try await app.library.recording(id)?.transcription == .completed)
            #expect(try await app.library.transcriptVersions(for: id).isEmpty)
            // Paused speakers let the summary go first, so it can be of the text without them. Asked
            // for again after it was done, there is one beside it.
            #expect(try await app.library.speakers(for: id)?.result?.speakerCount == 2)
            #expect(try await !app.library.summaries(for: id).isEmpty)
        }
    }
}
