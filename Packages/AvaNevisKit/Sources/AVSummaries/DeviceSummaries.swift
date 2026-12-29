import AVCore
import Foundation

/// Makes summaries on this device, one at a time.
///
/// Each job goes through the `HeavyWorkGate`, so it never runs beside a transcription or
/// another summary. It holds the gate only while it works: when a recording starts or the
/// app leaves the screen it gives the gate back, keeps the pieces it has finished, and goes
/// on later. A recording stops the piece in hand at once; leaving the app lets it finish.
public actor DeviceSummaries: SummaryService {
    private struct Job {
        var token: UUID
        var writer: SummaryWriter
        var task: Task<Void, Never>
        /// The call into the model.
        var step: Task<StepResult, Never>?
        var isSaving = false
    }

    private enum StepResult: Sendable {
        case done(SummaryWork)
        case interrupted
        case failed(SummaryFailure)
    }

    private let library: any SummaryLibrary
    private let gate: HeavyWorkGate
    private let model: any SummaryModel
    private let device: SummaryDevice
    private let tuning: SummaryTuning
    private let sleep: @Sendable (Duration) async throws -> Void
    private let now: @Sendable () -> Date
    private let updates = Broadcaster<SummaryJobUpdate>()

    private var jobs: [RecordingID: Job] = [:]
    /// Of the jobs, and how the last one of a recording failed.
    private var states: [RecordingID: SummaryJobState] = [:]
    private var isActive = true
    private var isRecording = false
    /// Counts how often the app left the screen.
    private var departures = 0
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    public init(library: any SummaryLibrary, gate: HeavyWorkGate, device: SummaryDevice) {
        self.init(library: library, gate: gate, device: device, model: AppleSummaryModel())
    }

    init(
        library: any SummaryLibrary, gate: HeavyWorkGate, device: SummaryDevice, model: any SummaryModel,
        tuning: SummaryTuning = SummaryTuning(),
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.library = library
        self.gate = gate
        self.device = device
        self.model = model
        self.tuning = tuning
        self.sleep = sleep
        self.now = now
    }

    // MARK: - SummaryService

    public func availability(for id: RecordingID, with writer: SummaryWriter) async -> SummaryAvailability {
        guard writer == .apple else { return .needsSetup }
        return await availability(of: try? await library.summarySource(for: id)).0
    }

    /// With the language that the summary will be written in.
    private func availability(of source: SummarySource?) async -> (SummaryAvailability, String?) {
        let model = await model.availability()
        guard model == .ready else { return (model, nil) }
        guard let source, hasEnoughSpeech(source) else { return (.tooLittleSpeech, nil) }
        guard let language = SpokenLanguage.of(source) else { return (.unsupportedLanguage(""), nil) }
        return await self.model.supports(language: language) ? (.ready, language) : (.unsupportedLanguage(language), nil)
    }

    private func hasEnoughSpeech(_ source: SummarySource) -> Bool {
        var count = 0
        for segment in source.segments {
            count += segment.text.count { $0.isLetter || $0.isNumber }
            if count >= tuning.leastSpeech { return true }
        }
        return false
    }

    public func start(_ id: RecordingID, with writer: SummaryWriter) {
        guard jobs[id] == nil else { return }
        let token = UUID()
        let task = Task { await self.run(id, token) }
        jobs[id] = Job(token: token, writer: writer, task: task)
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
        if !active { departures += 1 }
        wake()
    }

    public func setRecording(_ isRecording: Bool) {
        guard isRecording != self.isRecording else { return }
        self.isRecording = isRecording
        if isRecording { for job in jobs.values { job.step?.cancel() } }
        wake()
    }

    public func jobState(for id: RecordingID) -> SummaryJobState? { states[id] }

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
        let failure = await make(id, token, &lease)
        if let lease { await gate.release(lease) }
        guard isCurrent(id, token) else { return }
        set(failure.map(SummaryJobState.failed) ?? .completed, id, token)
        jobs[id] = nil
        if failure == nil { states[id] = nil }
    }

    /// Returns why there is no summary. After a cancel the answer is not used.
    private func make(_ id: RecordingID, _ token: UUID, _ lease: inout HeavyWorkGate.Lease?) async -> SummaryFailure? {
        guard jobs[id]?.writer == .apple else { return .unavailable(.needsSetup) }
        var source: SummarySource
        do {
            guard let found = try await library.summarySource(for: id) else { return .unavailable(.tooLittleSpeech) }
            source = found
        } catch { return .storage(ErrorReason.text(error)) }
        var language: String
        switch await begun(source) {
        case .success(let begun): language = begun
        case .failure(let reason): return reason
        }
        var work = SummaryWork(source: source, language: language, model: model, tuning: tuning, sleep: sleep)
        // The model was asked for a piece of this work, and work of that kind was given up once.
        var wasAsked = false, hasBegunAgain = false

        while work.result == nil {
            guard isCurrent(id, token) else { return nil }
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
                    switch await begun(source) {
                    case .success(let begun): language = begun
                    case .failure(let reason): return reason
                    }
                    work = SummaryWork(source: source, language: language, model: model, tuning: tuning, sleep: sleep)
                    continue
                }
            } catch { return .storage(ErrorReason.text(error)) }
            guard isCurrent(id, token), !isRecording, isActive else { continue }
            let progress = work.progress
            set(progress.map { .running(piece: $0.piece, of: $0.count) } ?? .preparing, id, token)
            // The first step only splits the transcript.
            if progress != nil { wasAsked = true }
            let departuresBefore = departures
            switch await step(work, id, token) {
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
        do {
            try await library.saveSummary(FinishedSummary(
                text: text, source: source, language: language, languageIsUnsure: SpokenLanguage.isUnsure(text, language: language),
                model: model.name, device: device, madeAt: now(), missing: work.missing, facts: work.facts
            ), for: id)
            return nil
        } catch SummarySaveError.transcriptChanged {
            return .transcriptChanged
        } catch {
            return .storage(ErrorReason.text(error))
        }
    }

    /// The language to work in, or why there can be no summary of this text.
    private func begun(_ source: SummarySource) async -> Begun {
        let (availability, language) = await availability(of: source)
        return language.map(Begun.success) ?? .failure(.unavailable(availability))
    }

    private enum Begun { case success(String), failure(SummaryFailure) }

    private func step(_ work: SummaryWork, _ id: RecordingID, _ token: UUID) async -> StepResult {
        let task = Task { () -> StepResult in
            // The app can have left between the last look and the start of this task.
            guard isActive else { return .interrupted }
            var next = work
            let began = ContinuousClock.now
            do throws(SummaryWork.StepError) { _ = try await next.step() } catch {
                switch error {
                case .interrupted: return .interrupted
                case .failed(let failure): return .failed(failure)
                }
            }
            next.spent((ContinuousClock.now - began) / .seconds(1))
            return .done(next)
        }
        jobs[id]?.step = task
        let result = await task.value
        if isCurrent(id, token) { jobs[id]?.step = nil }
        return result
    }

    // MARK: - Waiting

    private func wake() {
        let waiting = waiters.values
        waiters = [:]
        for waiter in waiting { waiter.resume() }
    }

    /// Until the app comes back, a recording is over, or a job is cancelled.
    private func change(whileJob id: RecordingID, _ token: UUID) async {
        guard isCurrent(id, token), isRecording || !isActive else { return }
        await withCheckedContinuation { waiters[UUID()] = $0 }
    }
}
