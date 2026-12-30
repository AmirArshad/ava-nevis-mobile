import AVCore
import Foundation

/// Finds speakers on this device, one recording at a time.
///
/// Each job goes through the `HeavyWorkGate`, so it never runs beside a transcription or a
/// summary. When a recording starts or the app leaves the screen it stops at once, gives back
/// the gate and its memory, and begins again later: the engine cannot go on in the middle.
public actor DeviceSpeakers: SpeakerService {
    private struct Job {
        var token: UUID
        var request: SpeakerRequest
        /// The one that was chosen when it began. `nil`: this version has no such model.
        var engine: (any SpeakerEngine)?
        /// Nobody asked for it.
        var isAutomatic: Bool
        var task: Task<Void, Never>?
        /// The call into the engine.
        var step: Task<[SpeakerTurn], any Error>?
        var isSaving = false
    }

    private let library: any SpeakerLibrary
    private let gate: HeavyWorkGate
    private let engines: [ModelID: any SpeakerEngine]
    /// `nil` until the app has said which.
    private var chosen: ModelID?
    private let device: SummaryDevice
    private let now: @Sendable () -> Date
    private let updates = Broadcaster<SpeakerJobUpdate>()

    private var jobs: [RecordingID: Job] = [:]
    /// Of the jobs, and how the last one of a recording failed.
    private var states: [RecordingID: SpeakerJobState] = [:]
    private var startsByItself = true
    private var isActive: Bool
    private var isRecording = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(
        library: any SpeakerLibrary, gate: HeavyWorkGate, models: any ModelSetupService, decoder: any AudioFileDecoding, device: SummaryDevice
    ) {
        self.init(library: library, gate: gate, engines: [
            DownloadedEngine.communityOne: DownloadedEngine.communityOne(setup: models, decoder: decoder),
            DownloadedEngine.nemotron: DownloadedEngine.nemotron(setup: models, decoder: decoder),
        ], device: device, isActive: false)
    }

    init(
        library: any SpeakerLibrary, gate: HeavyWorkGate, engines: [ModelID: any SpeakerEngine], device: SummaryDevice, isActive: Bool = true,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.library = library
        self.gate = gate
        self.engines = engines
        self.device = device
        self.isActive = isActive
        self.now = now
    }

    // MARK: - SpeakerService

    public func availability() async -> SpeakerAvailability { await availability { await $0.isReady() } }

    private func availability(_ ask: (any SpeakerEngine) async -> Bool) async -> SpeakerAvailability {
        while true {
            let asked = chosen
            var isReady = false
            if let engine = engine(asked) { isReady = await ask(engine) }
            // Another one can have been chosen meanwhile, and this is no answer about that.
            if asked == chosen { return isReady ? .ready : .needsSetup }
        }
    }

    public func start(_ id: RecordingID, _ request: SpeakerRequest) { start(id, request, with: engine(chosen), isAutomatic: false) }

    public func transcriptWasSaved(for id: RecordingID) async {
        // A failure of an earlier transcript says nothing about this one.
        if jobs[id] == nil, states[id] != nil { clear(id) }
        guard jobs[id] == nil, let speakers = try? await library.speakers(for: id), speakers.speakers.isEmpty, speakers.result == nil, !speakers.lines.isEmpty,
              // Last, so that the choice cannot change between this answer and the start.
              // A check of the model's files says for a moment that it cannot be used.
              startsByItself, await availability({ await $0.isReadyOnceChecked() }) == .ready, startsByItself, let engine = engine(chosen)
        else { return }
        start(id, SpeakerRequest(), with: engine, isAutomatic: true)
    }

    public func setAutomatic(_ isOn: Bool) {
        startsByItself = isOn
        guard !isOn else { return }
        for (id, job) in jobs where job.isAutomatic { if case .waiting? = states[id] { cancel(id) } }
    }

    public func setModel(_ model: ModelID?) { chosen = model }

    private func engine(_ model: ModelID?) -> (any SpeakerEngine)? { model.flatMap { engines[$0] } }

    private func start(_ id: RecordingID, _ request: SpeakerRequest, with engine: (any SpeakerEngine)?, isAutomatic: Bool) {
        guard jobs[id] == nil else { return }
        let token = UUID()
        jobs[id] = Job(token: token, request: request, engine: engine, isAutomatic: isAutomatic)
        jobs[id]?.task = Task { await self.run(id, token) }
        set(isRecording ? .waiting(.recording) : .preparing, id, token)
    }

    public func cancel(_ id: RecordingID) {
        // The files are being written: it is finished, not half made.
        guard let job = jobs[id], !job.isSaving else {
            if case .failed = states[id] { clear(id) }
            return
        }
        job.task?.cancel()
        job.step?.cancel()
        jobs[id] = nil
        clear(id)
        wake()
    }

    private func clear(_ id: RecordingID) {
        states[id] = nil
        updates.send(SpeakerJobUpdate(recordingID: id, state: nil))
    }

    public func setAppActive(_ active: Bool) {
        guard active != isActive else { return }
        isActive = active
        if !active { stopSteps() }
        wake()
    }

    public func setRecording(_ isRecording: Bool) {
        guard isRecording != self.isRecording else { return }
        self.isRecording = isRecording
        if isRecording { stopSteps() }
        wake()
    }

    private func stopSteps() { for job in jobs.values { job.step?.cancel() } }

    public func jobState(for id: RecordingID) -> SpeakerJobState? { states[id] }

    public func jobStates() -> [RecordingID: SpeakerJobState] { states }

    public func jobUpdates() -> AsyncStream<SpeakerJobUpdate> { updates.stream(bufferingNewest: 256) }

    // MARK: - A job

    private func isCurrent(_ id: RecordingID, _ token: UUID) -> Bool { jobs[id]?.token == token }

    private func set(_ state: SpeakerJobState, _ id: RecordingID, _ token: UUID) {
        guard isCurrent(id, token), states[id] != state else { return }
        states[id] = state
        updates.send(SpeakerJobUpdate(recordingID: id, state: state))
    }

    private func progress(_ fraction: Double, _ id: RecordingID, _ token: UUID) {
        // Whole hundredths are enough for a screen. One that comes late moves nothing back.
        let fraction = (fraction * 100).rounded(.down) / 100
        switch states[id] {
        case .preparing?: break
        case .running(let before)? where before < fraction: break
        default: return
        }
        set(.running(fraction: fraction), id, token)
    }

    private func run(_ id: RecordingID, _ token: UUID) async {
        var lease: HeavyWorkGate.Lease?
        let failure = await find(id, token, &lease)
        if let lease { await gate.release(lease) }
        guard isCurrent(id, token) else { return }
        // It was begun unasked, and the transcript it was for is gone.
        let isNoNews = jobs[id]?.isAutomatic == true && failure == .transcriptChanged
        if isNoNews {
            jobs[id] = nil
            clear(id)
            return
        }
        set(failure.map(SpeakerJobState.failed) ?? .completed, id, token)
        jobs[id] = nil
        if failure == nil { states[id] = nil }
    }

    /// Returns why no speakers were saved. After a cancel the answer is not used.
    private func find(_ id: RecordingID, _ token: UUID, _ lease: inout HeavyWorkGate.Lease?) async -> SpeakerFailure? {
        var hasBegunAgain = false
        let engine = jobs[id]?.engine
        while let request = jobs[id]?.request, isCurrent(id, token) {
            if isRecording || !isActive {
                set(.waiting(isRecording ? .recording : .appNotActive), id, token)
                if let held = lease {
                    lease = nil
                    await gate.release(held)
                }
                await change(whileJob: id, token)
                continue
            }
            if lease == nil {
                lease = await gate.tryAcquire(owner: Self.owner)
                if lease == nil {
                    set(.waiting(Self.reason(await gate.holder)), id, token)
                    lease = try? await gate.acquire(owner: Self.owner)
                }
                // Much can have happened meanwhile.
                continue
            }
            // Read now and not at the start: while this waited, there can be a new transcript.
            let source: SpeakerSource
            do {
                guard let found = try await library.speakerSource(for: id) else { return .transcriptChanged }
                source = found
            } catch { return Self.failure(error) }
            guard let engine, await engine.isReady() else { return .needsSetup }
            guard isCurrent(id, token), !isRecording, isActive else { continue }
            set(.preparing, id, token)

            let began = ContinuousClock.now
            let turns: [SpeakerTurn]
            do { turns = try await step(engine, source, request.speakers, id, token) } catch {
                if error is CancellationError { continue }
                if error as? SpeakerEngineError == .notInstalled { return .needsSetup }
                return .engine(ErrorReason.text(error))
            }
            guard isCurrent(id, token) else { return nil }
            jobs[id]?.isSaving = true
            set(.saving, id, token)
            let found = FoundSpeakers(turns: turns, sourceHash: source.hash, facts: SpeakerRunFacts(
                model: engine.model, modelRevision: await engine.revision(), requestedCompute: engine.requestedCompute,
                requestedSpeakers: request.speakers, device: device, seconds: (ContinuousClock.now - began) / .seconds(1), completedAt: now()
            ))
            do {
                try await library.saveSpeakers(found, for: id, replacing: request.replacement)
                return nil
            } catch {
                jobs[id]?.isSaving = false
                let failure = Self.failure(error)
                // A new transcript came while this worked on the old one, and it wants speakers too.
                // Only once, or one that changes again and again keeps the engine busy. After that
                // `run` says nothing about work that nobody asked for, and that is accepted.
                if failure == .transcriptChanged, !hasBegunAgain, request.replacement == nil,
                   let new = try? await library.speakerSource(for: id), new.hash != source.hash {
                    hasBegunAgain = true
                    continue
                }
                return failure
            }
        }
        return nil
    }

    private func step(_ engine: any SpeakerEngine, _ source: SpeakerSource, _ speakers: Int?, _ id: RecordingID, _ token: UUID) async throws -> [SpeakerTurn] {
        let (fractions, sender) = AsyncStream.makeStream(of: Double.self, bufferingPolicy: .bufferingNewest(1))
        let task = Task { try await engine.turns(in: source.audio, speakers: speakers, phrases: source.phrases) { sender.yield($0) } }
        jobs[id]?.step = task
        let following = Task { for await fraction in fractions { self.progress(fraction, id, token) } }
        defer {
            sender.finish()
            following.cancel()
            if isCurrent(id, token) { jobs[id]?.step = nil }
        }
        let turns = try await task.value
        // It was told to stop just before it was done.
        if task.isCancelled { throw CancellationError() }
        return turns
    }

    private static let owner = "speakers"

    private static func reason(_ holder: String?) -> SpeakerWaitReason {
        switch holder {
        case "summary": .summary
        case owner: .speakers
        default: .transcription
        }
    }

    private static func failure(_ error: any Error) -> SpeakerFailure {
        switch error {
        case SpeakerSaveError.transcriptChanged, LibraryError.replacementNotAnswered: .transcriptChanged
        case SpeakerSaveError.notLabelable: .notLabelable
        default: .storage(ErrorReason.text(error))
        }
    }

    // MARK: - Waiting

    private func wake() {
        let waiting = waiters
        waiters = []
        for waiter in waiting { waiter.resume() }
    }

    /// Until the app comes back, a recording is over, or a job is cancelled.
    private func change(whileJob id: RecordingID, _ token: UUID) async {
        guard isCurrent(id, token), isRecording || !isActive else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}
