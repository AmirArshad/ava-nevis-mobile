import AVCore
import Foundation

/// Makes summaries on this device, one at a time.
///
/// `WorkQueue` keeps the jobs on disk, says when each has its turn and holds the device for it, so
/// this never runs beside a transcription or a search for speakers. When something else goes first
/// it frees the model. The pieces it has finished are on disk, and in memory too for the next
/// turn, as the disk can be full. A recording stops the piece in hand at once. Leaving the app
/// without the system's leave to go on lets Apple's model finish it and stops a downloaded one, which
/// cannot work off screen then.
///
/// A downloaded model is in memory only during a turn.
public actor DeviceSummaries: SummaryService, WorkPerformer {
    private typealias Writer = (model: any SummaryModel, tuning: SummaryTuning)

    /// The job that has the device.
    private struct Turn {
        var job: WorkJobID
        var stopsOffScreen: Bool
        /// The call into the model.
        var step: Task<StepResult, Never>?
        /// Interrupted or cancelled. Also when that is over again before the model has noticed: it
        /// is freed all the same, for its work was cut off.
        var isStopped = false
        /// What was done so far is not needed any more.
        var isDiscarded = false
        /// Counts how often the app left the screen.
        var departures = 0
    }

    /// What a job has done so far.
    private struct Begun {
        var writer: Writer
        var source: SummarySource
        var basis: SavedPieces.Basis
        var language: String { basis.language }
        var format: SummaryFormat { work.format }
        /// Of the recording when the work began first.
        var tag: String?
        /// The model was asked for a piece of this work.
        var wasAsked = false
        /// Never goes back, also when a piece is split.
        var fraction = 0.0
        var work: SummaryWork

        var saved: Data? {
            SavedPieces(work, on: basis, speakerNamesHash: source.speakerNamesHash, tag: tag, fraction: fraction)?.data
        }

        /// Changes nothing when that belongs to other work or makes no sense.
        mutating func goOn(from data: Data) {
            guard let saved = SavedPieces(data, for: basis) else { return }
            source.speakerNamesHash = saved.speakerNamesHash
            (tag, fraction, wasAsked) = (saved.tag, saved.fraction, true)
            work.goOn(from: saved.work)
        }
    }

    private enum StepResult: Sendable {
        case done(SummaryWork)
        case interrupted
        case failed(SummaryFailure, isUnknown: Bool = false)
    }

    private let library: any SummaryLibrary
    private let gate: HeavyWorkGate
    private let device: SummaryDevice
    /// A new model for each job, so none finds what another left.
    private let writer: @Sendable (SummaryWriter) -> (model: any SummaryModel, tuning: SummaryTuning)?
    private let sleep: @Sendable (Duration) async throws -> Void
    private let now: @Sendable () -> Date
    private let mirror = WorkMirror<SummaryJobState, SummaryJobUpdate>(
        .summary, completed: .completed, words: { SummaryJobState($0, runs: $1) }, update: { SummaryJobUpdate(recordingID: $0, state: $1) }
    )

    private weak var desk: (any WorkDesk)?
    private var turn: Turn?
    /// Of the jobs that gave way.
    private var begun: [WorkJobID: Begun] = [:]
    /// The models whose setup jobs have waited for.
    private var observers: [ModelID: Task<Void, Never>] = [:]

    /// `models` has the files of the downloaded models. Without it they count as not set up.
    public init(library: any SummaryLibrary, gate: HeavyWorkGate, models: (any ModelSetupService)? = nil, device: SummaryDevice) {
        self.init(library: library, gate: gate, device: device) { writer in
            switch writer {
            case .apple: (AppleSummaryModel(), SummaryTuning())
            case .downloaded(let id):
                if let models, let profile = DownloadedModelProfile.all.first(where: { $0.id == id }) {
                    (DownloadedSummaryModel(profile, files: models), .downloaded)
                } else { nil }
            }
        }
    }

    init(
        library: any SummaryLibrary, gate: HeavyWorkGate, device: SummaryDevice,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        now: @escaping @Sendable () -> Date = { Date() },
        writer: @escaping @Sendable (SummaryWriter) -> (model: any SummaryModel, tuning: SummaryTuning)?
    ) {
        self.library = library
        self.gate = gate
        self.device = device
        self.sleep = sleep
        self.now = now
        self.writer = writer
    }

    deinit { for observer in observers.values { observer.cancel() } }

    /// Before the order starts. Without one nothing can be asked for.
    public func follow(_ desk: any WorkDesk) async {
        self.desk = desk
        await mirror.follow(desk)
    }

    // MARK: - SummaryService

    public func availability(for id: RecordingID, with writer: SummaryWriter) async -> SummaryAvailability {
        guard let (model, tuning) = self.writer(writer) else { return .needsSetup }
        return await availability(model, tuning) { try? await library.summarySource(for: id) }.0
    }

    /// With the language that the summary will be written in. The transcript is asked for only when
    /// the model can be used: reading and hashing a long one takes a while.
    private func availability(
        _ model: any SummaryModel, _ tuning: SummaryTuning, of transcript: () async -> SummarySource?
    ) async -> (SummaryAvailability, String?) {
        let state = await model.availability()
        guard state == .ready else { return (state, nil) }
        guard let source = await transcript(), hasEnoughSpeech(source, least: tuning.leastSpeech) else { return (.tooLittleSpeech, nil) }
        guard let language = SpokenLanguage.of(source) else { return (.unsupportedLanguage(""), nil) }
        return await model.supports(language: language) ? (.ready, language) : (.unsupportedLanguage(language), nil)
    }

    private func hasEnoughSpeech(_ source: SummarySource, least: Int) -> Bool {
        var count = 0
        for segment in source.segments {
            count += segment.text.count { $0.isLetter || $0.isNumber }
            if count >= least { return true }
        }
        return false
    }

    public func start(_ id: RecordingID, _ request: SummaryRequest) async { await mirror.start(id, WorkRequest(request)) }
    public func request(for id: RecordingID) async -> SummaryRequest? { await mirror.request(for: id).map(SummaryRequest.init) }
    public func cancel(_ id: RecordingID) async { await mirror.cancel(id) }
    public func jobState(for id: RecordingID) async -> SummaryJobState? { await mirror.state(for: id) }
    public func jobStates() async -> [RecordingID: SummaryJobState] { await mirror.states }
    public func jobUpdates() async -> AsyncStream<SummaryJobUpdate> { await mirror.changes() }

    // MARK: - WorkPerformer

    public func readiness(of job: WorkTicket) async -> WorkReadiness {
        // What cannot be read now shows when its turn comes. Saving the same job again changes nothing.
        if (try? await library.summaryIsSaved(by: job.id, for: job.recordingID)) == true { return .saved }
        let asked = SummaryWriter(stored: job.request.writer)
        // This version may not know the model.
        guard let model = writer(asked)?.model else { return .missing(asked.downloadedModel) }
        let answer = await model.readiness()
        if answer != .ready { observe(model) }
        return answer
    }

    public func engine(of job: WorkTicket) -> WorkEngine? { Self.workEngine(SummaryWriter(stored: job.request.writer).downloadedModel) }

    /// - Parameter model: `nil`: the system's own.
    private static func workEngine(_ model: ModelID?) -> WorkEngine? {
        switch model {
        case nil: .appleSummary
        case DownloadedModelProfile.bonsai.id: .bonsai
        case DownloadedModelProfile.gemma.id: .gemma
        default: nil
        }
    }

    /// Asks the order to look again each time the model can have become ready. For the system's own
    /// the order does so whenever the app comes back.
    private func observe(_ model: any SummaryModel) {
        guard let id = model.id, observers[id] == nil else { return }
        observers[id] = Task { [weak self] in
            var last: WorkReadiness?
            for await answer in await model.changes() where answer != last {
                last = answer
                guard let self else { return }
                await self.desk?.readinessChanged(.summary)
            }
        }
    }

    public func interrupt(_ id: WorkJobID, for reason: WorkInterruption) {
        guard turn?.job == id else { return }
        if reason == .leftApp {
            turn?.departures += 1
            guard turn?.stopsOffScreen == true else { return }
        }
        stop()
    }

    public func discard(_ job: WorkTicket) -> Bool {
        begun[job.id] = nil
        if turn?.job == job.id {
            turn?.isDiscarded = true
            stop()
        }
        return true
    }

    private func stop() {
        turn?.isStopped = true
        turn?.step?.cancel()
    }

    public func perform(_ job: WorkTicket, _ lease: HeavyWorkGate.Lease) async -> WorkTurn {
        var work = begun.removeValue(forKey: job.id)
        guard let writer = work?.writer ?? writer(SummaryWriter(stored: job.request.writer)) else {
            return WorkTurn(.notReady(await readiness(of: job)))
        }
        turn = Turn(job: job.id, stopsOffScreen: writer.model.stopsOffScreen)
        let end = await make(job, writer, lease, &work)
        // The memory is free before the order gives the device to another.
        await writer.model.close()
        let isDiscarded = turn?.isDiscarded != false
        turn = nil
        switch end {
        case .done: await mirror.isDone(job)
        case .failed: break
        case .gaveWay, .notReady: if !isDiscarded { begun[job.id] = work }
        }
        return WorkTurn(end)
    }

    /// Asked after every wait and right before the model is called.
    private func mayGoOn(_ lease: HeavyWorkGate.Lease) async -> Bool { await gate.mayGoOn(lease) && turn?.isStopped == false }

    private func make(_ job: WorkTicket, _ writer: Writer, _ lease: HeavyWorkGate.Lease, _ begun: inout Begun?) async -> WorkTurn.End {
        // Asked again: while it waited, everything can have changed.
        let answer = await readiness(of: job)
        guard answer == .ready else { return .notReady(answer) }
        guard let desk else { return .notReady(.checking) }
        let model = writer.model
        var request = job.request
        // What changed while this waited costs nothing to begin with. The rest is counted.
        var isFirstLook = true, wasCounted = false
        // Read once. What is in memory is never older.
        var mayBeSaved = begun == nil

        while begun?.work.result == nil {
            guard await mayGoOn(lease) else { return .gaveWay(losesProgress: false) }
            let source: SummarySource
            do {
                // No work for a text that is no longer there.
                guard let found = try await library.summarySource(for: job.recordingID) else { return failed(.noTranscript, model) }
                source = found
            } catch { return failed(.storage(ErrorReason.text(error)), model, technical: ErrorReason.technical(error)) }
            let isOther = source.hash != begun?.source.hash
            // New names alone do not end work that has begun: people are often named one after
            // the other. The summary is then saved as made with the earlier names.
            let hasNewNames = begun?.work.facts.pieces == 0 && source.speakerNamesHash != begun?.source.speakerNamesHash
            // Until the model was asked, beginning again costs nothing. After that it happens once.
            let isCounted = !isFirstLook && begun?.wasAsked == true
            isFirstLook = false
            if isOther && isCounted && request.once == true { return failed(.transcriptChanged, model) }
            if isOther || hasNewNames && !(isCounted && request.once == true) {
                let (availability, language) = await availability(model, writer.tuning) { source }
                guard let language else {
                    guard let missing = availability.missing(model.id) else { return failed(.unavailable(availability), model) }
                    observe(model)
                    return .notReady(missing)
                }
                // Settled when the work begins, whatever tag the recording gets later.
                let format = request.format.flatMap(SummaryFormat.init(rawValue:)) ?? SummaryFormat(tag: source.tag)
                request.format = format.rawValue
                if isCounted { request.once = true }
                do { try await desk.setRequest(request, of: job.id) } catch {
                    // It would begin again and again if that could not be kept.
                    if isCounted { return failed(.transcriptChanged, model) }
                }
                begun = Begun(
                    writer: writer, source: source,
                    basis: SavedPieces.Basis(
                        job: job.id, transcript: source.hash, model: model.id, revision: await model.revision(), format: format.rawValue, language: language
                    ),
                    tag: begun.map(\.tag) ?? source.tag,
                    work: SummaryWork(source: source, language: language, format: format, model: model, tuning: writer.tuning, sleep: sleep)
                )
                if mayBeSaved, let data = await desk.pieces(of: job.id) { begun?.goOn(from: data) }
                mayBeSaved = false
                // Much can have happened meanwhile.
                continue
            }
            guard var now = begun else { continue }

            let isOpen = await model.isOpen
            if !isOpen || !wasCounted {
                guard await desk.willLoad(job.id, with: Self.workEngine(model.id)) else { return .gaveWay(losesProgress: false) }
                wasCounted = true
            }
            // The first step only splits the transcript.
            let progress = isOpen ? now.work.progress : nil
            if let progress {
                now.fraction = max(now.fraction, now.work.fraction)
                await mirror.isRunning(job, as: .running(piece: progress.piece, of: progress.count), fraction: now.fraction)
            }
            let departures = turn?.departures
            guard await mayGoOn(lease) else { return .gaveWay(losesProgress: false) }
            if progress != nil { now.wasAsked = true }
            let result = await step { [work = now.work] () throws(SummaryWork.StepError) in
                if isOpen { return try await Self.step(work) }
                try await Self.open(model)
                return work
            }
            begun = now
            // Off screen the system can stop the model with any error. Such a step does not count.
            let wasAway = turn?.departures != departures
            switch result {
            case .interrupted: continue
            case .done(let next):
                if wasAway, next.troubles > now.work.troubles { continue }
                // Too much was asked of it, and off screen the system allows less.
                // The same for an error without an explanation: nothing is left out because of it.
                if next.facts.retries > now.work.facts.retries || next.unknowns > now.work.unknowns, await desk.isFailureOfLeaving(job.id) { return .gaveWay(losesProgress: false) }
                begun?.work = next
                guard progress != nil else { continue }
                // With the piece that is finished now: a cancel throws it away.
                let fraction = max(now.fraction, next.fraction)
                begun?.fraction = fraction
                // Whether it may go on is asked after this.
                if let data = begun?.saved, await desk.savePieces(data, of: job.id) {
                    await desk.savedPiece(of: job.id, fraction: fraction)
                } else {
                    await desk.finishedPiece(of: job.id, fraction: fraction)
                }
            case .failed(let failure, let isUnknown):
                if wasAway { continue }
                guard await mayGoOn(lease) else { return .gaveWay(losesProgress: false) }
                // The others are about the text or the answer. A model of the system that is not ready any
                // more is asked again on screen, before anybody is told to set it up.
                let canComeFromLeaving = isUnknown || [.busy, .notLoaded, .unavailable(.notReady)].contains(failure)
                if canComeFromLeaving, await desk.isFailureOfLeaving(job.id) { return .gaveWay(losesProgress: false) }
                guard case .unavailable(let reason) = failure, let missing = reason.missing(model.id) else { return failed(failure, model) }
                observe(model)
                return .notReady(missing)
            }
        }

        guard let done = begun, let text = done.work.result else { return .gaveWay(losesProgress: false) }
        // Writing needs neither the model nor the device, and a recording may want both.
        await model.close()
        guard await desk.willSave(job.id) else { return .gaveWay(losesProgress: false) }
        do {
            try await library.saveSummary(FinishedSummary(
                job: job.id, text: text, source: done.source, format: done.format, tag: done.tag, language: done.language,
                languageIsUnsure: SpokenLanguage.isUnsure(text, language: done.language), model: model.name, modelID: model.id,
                device: device, madeAt: now(), missing: done.work.missing, facts: done.work.facts
            ), for: job.recordingID, replacing: request.replaces.map(SummaryID.init(rawValue:)))
            return .done
        } catch SummarySaveError.transcriptChanged {
            guard request.once != true else { return failed(.transcriptChanged, model) }
            request.once = true
            do { try await desk.setRequest(request, of: job.id) } catch { return failed(.transcriptChanged, model) }
            begun = nil
            return .gaveWay(losesProgress: false)
        } catch { return failed(.storage(ErrorReason.text(error)), model, technical: ErrorReason.technical(error)) }
    }

    private func failed(_ failure: SummaryFailure, _ model: any SummaryModel, technical: String? = nil) -> WorkTurn.End {
        .failed(failure.kept(writer: model.name, model: model.id, device: device.name, technical: technical))
    }

    /// A call into the model, which can be stopped.
    private func step(_ body: @escaping @Sendable () async throws(SummaryWork.StepError) -> SummaryWork) async -> StepResult {
        let task = Task { () -> StepResult in
            do throws(SummaryWork.StepError) { return .done(try await body()) } catch {
                switch error {
                case .interrupted: return .interrupted
                case .failed(let failure): return .failed(failure)
                case .unknown: return .failed(.unusable, isUnknown: true)
                }
            }
        }
        turn?.step = task
        defer { turn?.step = nil }
        return await task.value
    }

    private static func step(_ work: SummaryWork) async throws(SummaryWork.StepError) -> SummaryWork {
        var next = work
        let watch = AwakeStopwatch()
        _ = try await next.step()
        next.spent(watch.seconds)
        return next
    }

    private static func open(_ model: any SummaryModel) async throws(SummaryWork.StepError) {
        do throws(SummaryModelError) { try await model.open() } catch {
            if Task.isCancelled { throw .interrupted }
            switch error {
            case .unavailable(let reason): throw .failed(.unavailable(reason))
            default: throw .failed(.notLoaded)
            }
        }
    }
}
