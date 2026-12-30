import AVCore
import Foundation

/// Makes summaries on this device, one at a time.
///
/// Each job goes through the `HeavyWorkGate`, so it never runs beside a transcription or
/// another summary. It holds the gate only while it works: when a recording starts or the
/// app leaves the screen it gives the gate back, keeps the pieces it has finished, and goes
/// on later. The same when the device gets too hot, after the piece in hand. A recording stops that at once. Leaving the app lets Apple's model
/// finish it and stops a downloaded one, which cannot work off screen.
///
/// A downloaded model is in memory only while the job holds the gate.
public actor DeviceSummaries: SummaryService {
    private struct Job {
        var token: UUID
        /// The one that was asked for. `nil`: the one of the recording's tag.
        var format: SummaryFormat?
        /// Of the writer the job was started with. `nil` for one that this version does not know.
        var writer: (model: any SummaryModel, tuning: SummaryTuning)?
        var task: Task<Void, Never>
        /// The call into the model.
        var step: Task<StepResult, Never>?
        /// Stopped for a recording, or because the app left. Also when that is over again before the
        /// model has noticed: it is freed all the same, for its work was cut off.
        var hasToFree = false
        var isSaving = false
    }

    private enum StepResult: Sendable {
        case done(SummaryWork)
        case interrupted
        case failed(SummaryFailure)
    }

    private let library: any SummaryLibrary
    private let gate: HeavyWorkGate
    private let device: SummaryDevice
    /// A new model for each job, so none finds what another left.
    private let writer: @Sendable (SummaryWriter) -> (model: any SummaryModel, tuning: SummaryTuning)?
    private let sleep: @Sendable (Duration) async throws -> Void
    private let now: @Sendable () -> Date
    private let isTooHot: @Sendable () -> Bool
    /// How long until a hot device is looked at again.
    private static let coolingPause = Duration.seconds(10)
    private let updates = Broadcaster<SummaryJobUpdate>()

    private var jobs: [RecordingID: Job] = [:]
    /// Of the jobs, and how the last one of a recording failed.
    private var states: [RecordingID: SummaryJobState] = [:]
    private var isActive: Bool
    private var isRecording = false
    /// Counts how often the app left the screen.
    private var departures = 0
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    /// `models` has the files of the downloaded models. Without it they count as not set up.
    public init(library: any SummaryLibrary, gate: HeavyWorkGate, models: (any ModelSetupService)? = nil, device: SummaryDevice) {
        self.init(library: library, gate: gate, device: device, isActive: false) { writer in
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
        library: any SummaryLibrary, gate: HeavyWorkGate, device: SummaryDevice, isActive: Bool = true,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        now: @escaping @Sendable () -> Date = { Date() },
        isTooHot: @escaping @Sendable () -> Bool = { ProcessInfo.processInfo.thermalState == .critical },
        writer: @escaping @Sendable (SummaryWriter) -> (model: any SummaryModel, tuning: SummaryTuning)?
    ) {
        self.library = library
        self.gate = gate
        self.device = device
        self.isActive = isActive
        self.sleep = sleep
        self.now = now
        self.isTooHot = isTooHot
        self.writer = writer
    }

    // MARK: - SummaryService

    public func availability(for id: RecordingID, with writer: SummaryWriter) async -> SummaryAvailability {
        guard let (model, tuning) = self.writer(writer) else { return .needsSetup }
        return await availability(of: try? await library.summarySource(for: id), model, tuning).0
    }

    /// With the language that the summary will be written in.
    private func availability(
        of source: SummarySource?, _ model: any SummaryModel, _ tuning: SummaryTuning
    ) async -> (SummaryAvailability, String?) {
        let state = await model.availability()
        guard state == .ready else { return (state, nil) }
        guard let source, hasEnoughSpeech(source, least: tuning.leastSpeech) else { return (.tooLittleSpeech, nil) }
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

    public func start(_ id: RecordingID, with writer: SummaryWriter, as format: SummaryFormat?) {
        guard jobs[id] == nil else { return }
        let token = UUID()
        let task = Task { await self.run(id, token) }
        jobs[id] = Job(token: token, format: format, writer: self.writer(writer), task: task)
        set(isRecording ? .waiting(.recording) : .preparing, id, token)
    }

    public func cancel(_ id: RecordingID) {
        // The files are being written: it is finished, not half made.
        guard let job = jobs[id], !job.isSaving else {
            if case .failed = states[id] { clear(id) }
            return
        }
        job.task.cancel()
        job.step?.cancel()
        jobs[id] = nil
        clear(id)
        wake()
    }

    private func clear(_ id: RecordingID) {
        states[id] = nil
        updates.send(SummaryJobUpdate(recordingID: id, state: nil))
    }

    public func setAppActive(_ active: Bool) {
        guard active != isActive else { return }
        isActive = active
        if !active {
            departures += 1
            for (id, job) in jobs where job.writer?.model.stopsOffScreen == true { stopStep(of: id) }
        }
        wake()
    }

    public func setRecording(_ isRecording: Bool) {
        guard isRecording != self.isRecording else { return }
        self.isRecording = isRecording
        if isRecording { for id in jobs.keys { stopStep(of: id) } }
        wake()
    }

    private func stopStep(of id: RecordingID) {
        jobs[id]?.step?.cancel()
        jobs[id]?.hasToFree = true
    }

    public func jobState(for id: RecordingID) -> SummaryJobState? { states[id] }

    public func jobStates() -> [RecordingID: SummaryJobState] { states }

    public func jobUpdates() -> AsyncStream<SummaryJobUpdate> { updates.stream(bufferingNewest: 256) }

    // MARK: - A job

    private func isCurrent(_ id: RecordingID, _ token: UUID) -> Bool { jobs[id]?.token == token }

    private func set(_ state: SummaryJobState, _ id: RecordingID, _ token: UUID) {
        guard isCurrent(id, token), states[id] != state else { return }
        states[id] = state
        updates.send(SummaryJobUpdate(recordingID: id, state: state))
    }

    private func run(_ id: RecordingID, _ token: UUID) async {
        var lease: HeavyWorkGate.Lease?
        // Cancelled, and perhaps started again, before it began.
        guard isCurrent(id, token) else { return }
        let model = jobs[id]?.writer?.model
        let failure = await make(id, token, &lease)
        await model?.close()
        if let lease { await gate.release(lease) }
        guard isCurrent(id, token) else { return }
        set(failure.map(SummaryJobState.failed) ?? .completed, id, token)
        jobs[id] = nil
        if failure == nil { states[id] = nil }
    }

    /// Returns why there is no summary. After a cancel the answer is not used.
    private func make(_ id: RecordingID, _ token: UUID, _ lease: inout HeavyWorkGate.Lease?) async -> SummaryFailure? {
        guard let job = jobs[id], let (model, tuning) = job.writer else { return .unavailable(.needsSetup) }
        var source: SummarySource
        do {
            guard let found = try await library.summarySource(for: id) else { return .unavailable(.tooLittleSpeech) }
            source = found
        } catch { return .storage(ErrorReason.text(error)) }
        // Settled here for the whole job, whatever tag the recording gets meanwhile.
        let tag = source.tag, format = job.format ?? SummaryFormat(tag: tag)
        var language: String
        switch await begun(source, model, tuning) {
        case .success(let begun): language = begun
        case .failure(let reason): return reason
        }
        var work = SummaryWork(source: source, language: language, format: format, model: model, tuning: tuning, sleep: sleep)
        // The model was asked for a piece of this work, and work of that kind was given up once.
        var wasAsked = false, hasBegunAgain = false

        while work.result == nil {
            guard isCurrent(id, token) else { return nil }
            let reason = reasonToWait
            if reason != nil || jobs[id]?.hasToFree == true {
                jobs[id]?.hasToFree = false
                if let reason { set(.waiting(reason), id, token) }
                if let held = lease {
                    lease = nil
                    await model.close()
                    await gate.release(held)
                }
                await change(whileJob: id, token)
                continue
            }
            if lease == nil {
                lease = await gate.tryAcquire(owner: "summary")
                if lease == nil {
                    set(.waiting(.deviceBusy), id, token)
                    lease = try? await gate.acquire(owner: "summary")
                }
                // Much can have happened meanwhile.
                continue
            }
            do {
                // No work for a text that is no longer there.
                guard let current = try await library.summarySource(for: id) else { return .transcriptChanged }
                // Until the model was asked, beginning again costs nothing. After that it happens once.
                let mayBegin = !wasAsked || !hasBegunAgain
                // New names alone do not end work that has begun: people are often named one after
                // the other. The summary is then saved as made with the earlier names.
                if current.hash != source.hash
                    || mayBegin && work.facts.pieces == 0 && current.speakerNamesHash != source.speakerNamesHash {
                    // Speakers can have been found while this waited, and their labels are part of
                    // the text. It begins with the new one.
                    guard mayBegin else { return .transcriptChanged }
                    if wasAsked { hasBegunAgain = true }
                    wasAsked = false
                    source = current
                    switch await begun(source, model, tuning) {
                    case .success(let begun): language = begun
                    case .failure(let reason): return reason
                    }
                    work = SummaryWork(source: source, language: language, format: format, model: model, tuning: tuning, sleep: sleep)
                    continue
                }
            } catch { return .storage(ErrorReason.text(error)) }
            let isOpen = await model.isOpen
            guard isCurrent(id, token), reasonToWait == nil else { continue }
            let departuresBefore = departures
            guard isOpen else {
                set(.preparing, id, token)
                switch await step(id, token, { [work] () throws(SummaryWork.StepError) in try await Self.open(model); return work }) {
                case .failed(let failure) where departures == departuresBefore: return failure
                default: continue
                }
            }
            let progress = work.progress
            set(progress.map { .running(piece: $0.piece, of: $0.count) } ?? .preparing, id, token)
            // The first step only splits the transcript.
            if progress != nil { wasAsked = true }
            switch await step(id, token, { [work] () throws(SummaryWork.StepError) in try await Self.step(work) }) {
            case .interrupted: continue
            case .done(let next):
                // Off screen the system can stop the model with any error. Such a step does not count.
                if departures != departuresBefore, next.troubles > work.troubles { continue }
                work = next
            case .failed(let failure):
                if departures != departuresBefore { continue }
                return failure
            }
        }

        guard isCurrent(id, token), let text = work.result else { return nil }
        jobs[id]?.isSaving = true
        set(.saving, id, token)
        // Writing needs neither the model nor the device, and a recording may want both.
        await model.close()
        if let held = lease {
            lease = nil
            await gate.release(held)
        }
        do {
            try await library.saveSummary(FinishedSummary(
                text: text, source: source, format: format, tag: tag, language: language, languageIsUnsure: SpokenLanguage.isUnsure(text, language: language),
                model: model.name, modelID: model.id, device: device, madeAt: now(), missing: work.missing, facts: work.facts
            ), for: id)
            return nil
        } catch SummarySaveError.transcriptChanged {
            return .transcriptChanged
        } catch {
            return .storage(ErrorReason.text(error))
        }
    }

    /// The language to work in, or why there can be no summary of this text.
    private func begun(_ source: SummarySource, _ model: any SummaryModel, _ tuning: SummaryTuning) async -> Begun {
        let (availability, language) = await availability(of: source, model, tuning)
        return language.map(Begun.success) ?? .failure(.unavailable(availability))
    }

    private enum Begun { case success(String), failure(SummaryFailure) }

    /// A call into the model, which a recording or a cancel can stop.
    private func step(
        _ id: RecordingID, _ token: UUID, _ body: @escaping @Sendable () async throws(SummaryWork.StepError) -> SummaryWork
    ) async -> StepResult {
        let task = Task { () -> StepResult in
            // The app can have left, or the device become too hot, between the last look and the start of this task.
            guard reasonToWait == nil else { return .interrupted }
            do throws(SummaryWork.StepError) { return .done(try await body()) } catch {
                switch error {
                case .interrupted: return .interrupted
                case .failed(let failure): return .failed(failure)
                }
            }
        }
        jobs[id]?.step = task
        let result = await task.value
        if isCurrent(id, token) { jobs[id]?.step = nil }
        return result
    }

    private static func step(_ work: SummaryWork) async throws(SummaryWork.StepError) -> SummaryWork {
        var next = work
        let began = ContinuousClock.now
        _ = try await next.step()
        next.spent((ContinuousClock.now - began) / .seconds(1))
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

    // MARK: - Waiting

    private func wake() {
        let waiting = waiters.values
        waiters = [:]
        for waiter in waiting { waiter.resume() }
    }

    private var reasonToWait: SummaryWaitReason? {
        if isRecording { .recording } else if !isActive { .appNotActive } else if isTooHot() { .deviceTooHot } else { nil }
    }

    /// Until the app comes back, a recording is over, a job is cancelled, or the device may have cooled down.
    private func change(whileJob id: RecordingID, _ token: UUID) async {
        guard isCurrent(id, token), let reason = reasonToWait else { return }
        let waiter = UUID()
        // Wakes this job alone: with two of them, each would otherwise wake the other all the time.
        let look = reason == .deviceTooHot ? Task {
            guard (try? await sleep(Self.coolingPause)) != nil else { return }
            waiters.removeValue(forKey: waiter)?.resume()
        } : nil
        await withCheckedContinuation { waiters[waiter] = $0 }
        look?.cancel()
    }
}

