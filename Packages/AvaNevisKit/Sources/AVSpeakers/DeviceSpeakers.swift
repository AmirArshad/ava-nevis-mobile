import AVCore
import Foundation

/// Finds speakers on this device, one recording at a time.
///
/// `WorkQueue` keeps the jobs on disk, says when each has its turn and holds the device for it, so
/// this never runs beside a transcription or a summary. When a recording starts, the device gets
/// too hot or the app is left without the system's leave to go on it stops at once, frees its memory and begins again later:
/// the engine cannot go on in the middle.
public actor DeviceSpeakers: SpeakerService, WorkPerformer {
    /// The job that has the device.
    private struct Turn {
        var job: WorkTicket
        /// The call into the engine.
        var step: Task<[SpeakerTurn], any Error>?
        /// Interrupted or cancelled.
        var isStopped = false
    }

    private struct Choice: Equatable { var model: ModelID? }

    private let library: any SpeakerLibrary
    private let gate: HeavyWorkGate
    private let engines: [ModelID: any SpeakerEngine]
    /// `nil` until the app has said which.
    private var choice: Choice?
    /// `nil` until the app has said it.
    private var startsByItself: Bool?
    private let device: SummaryDevice
    private let now: @Sendable () -> Date
    private let mirror = WorkMirror<SpeakerJobState, SpeakerJobUpdate>(
        .speakers, completed: .completed, words: { SpeakerJobState($0, runs: $1) }, update: { SpeakerJobUpdate(recordingID: $0, state: $1) }
    )

    private weak var desk: (any WorkDesk)?
    private var turn: Turn?
    /// The models whose setup jobs have waited for.
    private var observers: [ModelID: Task<Void, Never>] = [:]

    public init(
        library: any SpeakerLibrary, gate: HeavyWorkGate, models: any ModelSetupService, decoder: any AudioFileDecoding, device: SummaryDevice
    ) {
        self.init(library: library, gate: gate, engines: [
            DownloadedEngine.communityOne: DownloadedEngine.communityOne(setup: models, decoder: decoder),
            DownloadedEngine.nemotron: DownloadedEngine.nemotron(setup: models, decoder: decoder),
        ], device: device)
    }

    init(
        library: any SpeakerLibrary, gate: HeavyWorkGate, engines: [ModelID: any SpeakerEngine], device: SummaryDevice,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.library = library
        self.gate = gate
        self.engines = engines
        self.device = device
        self.now = now
    }

    deinit { for observer in observers.values { observer.cancel() } }

    /// Before the order starts. Without one nothing can be asked for.
    public func follow(_ desk: any WorkDesk) async {
        self.desk = desk
        await mirror.follow(desk)
    }

    // MARK: - SpeakerService

    public func availability() async -> SpeakerAvailability {
        while true {
            let asked = choice
            let answer = await engine?.readiness()
            // Another one can have been chosen meanwhile, and this is no answer about that.
            if asked == choice { return answer == .ready ? .ready : .needsSetup }
        }
    }

    public func start(_ id: RecordingID, _ request: SpeakerRequest) async {
        await mirror.start(id, WorkRequest(
            speakers: request.speakers, replacement: request.replacement, afterSetup: request.isAfterSetup ? true : nil,
            setupOf: request.setupOf
        ))
        // It waited already, and the person has chosen another model for it since.
        guard let setup = request.setupOf, let job = await desk?.job(.speakers, for: id), var kept = await desk?.request(of: job),
              kept.afterSetup == true, kept.setupOf != setup else { return }
        kept.setupOf = setup
        try? await desk?.setRequest(kept, of: job)
    }

    public func setAutomatic(_ isOn: Bool) async {
        guard isOn != startsByItself else { return }
        startsByItself = isOn
        await desk?.readinessChanged(.speakers)
    }

    public func setModel(_ model: ModelID?) async {
        guard choice != Choice(model: model) else { return }
        choice = Choice(model: model)
        await desk?.readinessChanged(.speakers)
    }

    public func engine(of job: WorkTicket) -> WorkEngine? { choice?.model.flatMap(Self.workEngine) }

    private static func workEngine(_ model: ModelID) -> WorkEngine? {
        switch model {
        case DownloadedEngine.communityOne: .communityOne
        case DownloadedEngine.nemotron: .nemotron
        default: nil
        }
    }

    private var engine: (any SpeakerEngine)? { choice?.model.flatMap { engines[$0] } }

    public func cancel(_ id: RecordingID) async { await mirror.cancel(id) }

    public func dropAfterSetup(of models: [ModelID]) async {
        for id in await mirror.states.keys {
            guard let request = await mirror.request(for: id), request.afterSetup == true,
                  case .waiting? = await mirror.state(for: id) else { continue }
            if let setup = request.setupOf {
                guard models.contains(setup) else { continue }
            } else {
                // An older file does not say which. One that could run now waits for no download.
                guard case .missing = await modelReadiness() else { continue }
            }
            await mirror.cancel(id)
        }
    }

    public func jobState(for id: RecordingID) async -> SpeakerJobState? { await mirror.state(for: id) }
    public func jobStates() async -> [RecordingID: SpeakerJobState] { await mirror.states }
    public func jobUpdates() async -> AsyncStream<SpeakerJobUpdate> { await mirror.changes() }

    // MARK: - WorkPerformer

    public func readiness(of job: WorkTicket) async -> WorkReadiness {
        // What cannot be read now shows when its turn comes. Saving the same job again changes nothing.
        if (try? await library.speakersAreSaved(by: job.id, for: job.recordingID)) == true { return .saved }
        if job.origin == .automatic {
            guard startsByItself != false, await isUnknown(job.recordingID) else { return .notWanted }
            if startsByItself == nil { return .checking }
        }
        if job.request.afterSetup == true, await !isUnknown(job.recordingID) { return .notWanted }
        return await modelReadiness()
    }

    private func modelReadiness() async -> WorkReadiness {
        while let asked = choice {
            guard let engine, let model = asked.model else { return .missing(asked.model) }
            let answer = await engine.readiness()
            guard asked == choice else { continue }
            if answer != .ready { observe(engine, model) }
            return answer
        }
        return .checking
    }

    /// Nobody has looked for speakers in the transcript, and it says nothing about them. Also when
    /// it cannot be read now: that is no reason to drop anything.
    private func isUnknown(_ id: RecordingID) async -> Bool {
        do {
            guard let found = try await library.speakers(for: id) else { return false }
            return found.speakers.isEmpty && found.result == nil && !found.lines.isEmpty
        } catch LibraryError.notFound { return false } catch { return true }
    }

    public func isWantedUnasked(for id: RecordingID) async -> Bool {
        guard startsByItself != false, await isUnknown(id) else { return false }
        if case .missing = await modelReadiness() { return false }
        return startsByItself != false
    }

    public func followsUnasked() async -> WorkFollowing {
        guard let startsByItself else { return .unknown }
        guard startsByItself else { return .nothing }
        if case .missing = await modelReadiness() { return .nothing }
        return choice?.model.flatMap(Self.workEngine).map(WorkFollowing.engine) ?? .unknown
    }

    /// Asks the order to look again each time the model can have become ready.
    private func observe(_ engine: any SpeakerEngine, _ model: ModelID) {
        guard observers[model] == nil else { return }
        observers[model] = Task { [weak self] in
            var last: WorkReadiness?
            for await answer in await engine.changes() where answer != last {
                last = answer
                guard let self else { return }
                await self.desk?.readinessChanged(.speakers)
            }
        }
    }

    public func interrupt(_ id: WorkJobID, for reason: WorkInterruption) { stop(id) }

    public func discard(_ job: WorkTicket) -> Bool {
        stop(job.id)
        return true
    }

    private func stop(_ id: WorkJobID) {
        guard turn?.job.id == id else { return }
        turn?.isStopped = true
        turn?.step?.cancel()
    }

    public func perform(_ job: WorkTicket, _ lease: HeavyWorkGate.Lease) async -> WorkTurn {
        turn = Turn(job: job)
        let end = await find(job, lease)
        turn = nil
        if end == .done { await mirror.isDone(job) }
        // The engine has let go of its model, however it ended.
        return WorkTurn(end)
    }

    /// Asked after every wait and right before the engine is called.
    private func mayGoOn(_ lease: HeavyWorkGate.Lease) async -> Bool { await gate.mayGoOn(lease) && turn?.isStopped == false }

    private func find(_ job: WorkTicket, _ lease: HeavyWorkGate.Lease) async -> WorkTurn.End {
        // Asked again: while it waited, everything can have changed.
        let answer = await readiness(of: job)
        guard answer == .ready else { return .notReady(answer) }
        guard let desk, let engine, let model = choice?.model else { return .notReady(.checking) }
        let source: SpeakerSource
        do {
            guard let found = try await library.speakerSource(for: job.recordingID) else { return failed(.noTranscript, job) }
            source = found
        } catch SpeakerSaveError.transcriptChanged { return isToBeReplaced } catch { return failed(error, job) }
        guard await mayGoOn(lease), await desk.willLoad(job.id, with: Self.workEngine(model)), await mayGoOn(lease) else { return .gaveWay(losesProgress: false) }

        let watch = AwakeStopwatch()
        let turns: [SpeakerTurn]
        do { turns = try await step(engine, source, job, desk) } catch {
            if turn?.isStopped != false { return .gaveWay(losesProgress: true) }
            guard error as? SpeakerEngineError == .notInstalled else {
                if SpeakerEngineError.canComeFromLeaving(error), await desk.isFailureOfLeaving(job.id) { return .gaveWay(losesProgress: true) }
                return failed(.engine(ErrorReason.text(error)), job, technical: ErrorReason.technical(error))
            }
            observe(engine, model)
            return .notReady(.missing(model))
        }
        let found = FoundSpeakers(job: job.id, turns: turns, sourceHash: source.hash, facts: SpeakerRunFacts(
            model: engine.model, modelRevision: await engine.revision(), requestedCompute: engine.requestedCompute,
            requestedSpeakers: job.request.speakers, device: device, seconds: watch.seconds, completedAt: now()
        ))
        guard turn?.isStopped == false, await desk.willSave(job.id) else { return .gaveWay(losesProgress: true) }
        do {
            try await library.saveSpeakers(found, for: job.recordingID, replacing: job.request.replacement)
            return .done
        } catch SpeakerSaveError.transcriptChanged {
            if await isBeingReplaced(job.recordingID) { return isToBeReplaced }
            return await beginAgain(job, desk)
        } catch { return failed(error, job) }
    }

    /// Somebody asked for a new transcript. This waits for it, or for the end of that wish, and it is
    /// not counted. The order asks again once it has the transcription, which then holds this back.
    private var isToBeReplaced: WorkTurn.End { .notReady(.checking) }

    private func isBeingReplaced(_ id: RecordingID) async -> Bool {
        do {
            _ = try await library.speakerSourceHash(for: id)
            return false
        } catch { return error as? SpeakerSaveError == .transcriptChanged }
    }

    /// The transcript is another one, and it wants speakers too. Only once, or one that changes
    /// again and again keeps the engine busy. An answer about names was about the one before.
    private func beginAgain(_ job: WorkTicket, _ desk: any WorkDesk) async -> WorkTurn.End {
        var request = job.request
        guard request.replacement == nil, request.once != true else { return failed(.transcriptChanged, job) }
        request.once = true
        do { try await desk.setRequest(request, of: job.id) } catch { return failed(.transcriptChanged, job) }
        return .gaveWay(losesProgress: false)
    }

    private func step(_ engine: any SpeakerEngine, _ source: SpeakerSource, _ job: WorkTicket, _ desk: any WorkDesk) async throws -> [SpeakerTurn] {
        let (fractions, sender) = AsyncStream.makeStream(of: Double.self, bufferingPolicy: .bufferingNewest(1))
        let task = Task { try await engine.turns(in: source.audio, speakers: job.request.speakers, phrases: source.phrases) { sender.yield($0) } }
        turn?.step = task
        let following = Task {
            var last = -1.0
            for await fraction in fractions {
                // Whole hundredths are enough for a screen. One that comes late moves nothing back.
                let fraction = (fraction * 100).rounded(.down) / 100
                guard fraction > last else { continue }
                last = fraction
                await desk.isRunning(job.id, fraction: fraction)
            }
        }
        defer {
            sender.finish()
            following.cancel()
            turn?.step = nil
        }
        return try await task.value
    }

    private func failed(_ error: any Error, _ job: WorkTicket) -> WorkTurn.End {
        switch error {
        case LibraryError.replacementNotAnswered: failed(.transcriptChanged, job)
        case SpeakerSaveError.notLabelable: failed(.notLabelable, job)
        default: failed(.storage(ErrorReason.text(error)), job, technical: ErrorReason.technical(error))
        }
    }

    private func failed(_ failure: SpeakerFailure, _ job: WorkTicket, technical: String? = nil) -> WorkTurn.End {
        // It was begun unasked, and the transcript it was for is gone: that is no news.
        if job.origin == .automatic, failure == .transcriptChanged || failure == .noTranscript { return .notReady(.notWanted) }
        // Nor that a text cannot be labelled, where only the setup was asked for.
        if job.request.afterSetup == true, [.transcriptChanged, .noTranscript, .notLabelable].contains(failure) { return .notReady(.notWanted) }
        return .failed(failure.kept(technical: technical))
    }
}
