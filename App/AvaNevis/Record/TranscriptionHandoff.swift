import AVCore

/// Hands a saved recording to the transcription queue, with the engine the user
/// chose when it was recorded. Nothing is ever queued with another engine.
struct TranscriptionHandoff: Sendable {
    let library: any RecordingLibrary
    let transcription: any TranscriptionService

    /// - Parameter options: what the recording was started with, when known. The
    ///   saved recording says the same and is asked first, because the recording
    ///   may have been started by another window or an earlier launch.
    ///
    /// Asking twice for the same recording and engine is harmless: the queue keeps
    /// one job.
    func run(_ id: RecordingID, options: RecordingOptions? = nil) async -> TranscriptionOutcome {
        let audioOnly: Bool
        let request: TranscriptionRequest?
        if let recording = try? await library.recording(id) {
            audioOnly = recording.audioOnly
            request = recording.transcriptionRequest
        } else if let options {
            audioOnly = options.audioOnly
            request = options.transcription
        } else {
            return .notQueued(String(localized: "Could not read the saved recording. Try again in Library."))
        }
        if audioOnly { return .audioOnly }
        guard let request, request.engine != .unassigned else { return .noEngine }

        let name = await engineName(request.engine)
        do {
            try await transcription.enqueue(id, request: request)
        } catch {
            return Self.outcome(of: error, engine: name)
        }
        return .queued(engine: name, state: await transcription.jobState(for: id) ?? .waiting(.queued))
    }

    /// Queues the recording and shows what becomes of it: first the answer of the queue, then
    /// each new state of its job until it has completed or the returned task is cancelled.
    /// A failed job is followed on: the user can try again in Library. `nil` when there is
    /// nothing to follow: no job was queued, or it has completed already.
    @MainActor func follow(
        _ id: RecordingID, options: RecordingOptions?, show: @escaping @MainActor (TranscriptionOutcome) -> Void
    ) async -> Task<Void, Never>? {
        // Before the job exists, so that none of its states is missed.
        let updates = await transcription.jobUpdates()
        let first = await run(id, options: options)
        guard case .queued(let engine, let state) = first else {
            show(first)
            return nil
        }
        show(await outcome(engine: engine, state: state, of: id))
        if state == .completed { return nil }
        return Task {
            for await update in updates where update.recordingID == id {
                // The end of an earlier job of this recording can still be on its way.
                if update.state == .completed, let now = await transcription.jobState(for: id), now != .completed { continue }
                let outcome = await outcome(engine: engine, state: update.state, of: id)
                guard !Task.isCancelled else { return }
                show(outcome)
                if update.state == .completed { return }
            }
        }
    }

    /// A job can complete without a word, and that is not a transcript to look forward to.
    private func outcome(engine: String, state: TranscriptionJobState, of id: RecordingID) async -> TranscriptionOutcome {
        if state == .completed, let transcript = try? await library.transcript(for: id), transcript.segments.isEmpty {
            return .noSpeech
        }
        return .queued(engine: engine, state: state)
    }

    /// What will happen to a recording that is saved with this request.
    func plan(for request: TranscriptionRequest?) async -> AfterStopPlan {
        guard let request else { return .noLanguage }
        if request.engine == .unassigned {
            return request.language.map(AfterStopPlan.unsupportedLanguage) ?? .noLanguage
        }
        return switch await transcription.availability(of: request.engine, language: request.language) {
        case .ready: .transcribe
        case .needsSetup: .needsDownload
        case .unsupportedLanguage: .unsupportedLanguage(request.language ?? "")
        case .unsupportedDevice(let reason): .unsupportedDevice(reason: reason)
        }
    }

    func engineName(_ id: EngineID) async -> String {
        await transcription.engines().first { $0.id == id }?.name ?? id.rawValue
    }

    private static func outcome(of error: TranscriptionError, engine: String) -> TranscriptionOutcome {
        switch error {
        case .audioOnlyRecording: .audioOnly
        case .engineUnavailable(_, .unsupportedLanguage):
            .notQueued(String(localized: "\(engine) does not support the chosen language."))
        case .engineUnavailable(_, .unsupportedDevice(let reason)): .notQueued(reason)
        case .engineUnavailable: .notQueued(String(localized: "\(engine) is not available."))
        case .audioUnreadable(let reason), .modelLoadFailed(let reason), .engineFailed(let reason): .notQueued(reason)
        case .cancelled: .notQueued(String(localized: "Transcription was cancelled."))
        // A recording that was just saved has no transcript. Should one be there after all, nothing is replaced from here.
        case .replacementNeedsAnswer:
            .notQueued(String(localized: "Kept the edited transcript. To transcribe again, open it in Library."))
        }
    }
}
