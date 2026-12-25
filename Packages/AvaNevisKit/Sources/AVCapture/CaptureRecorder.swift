import AVCore
import Foundation
import os

/// The recorder: microphone to disk to library.
///
/// # On disk
///
/// One folder per capture, `<captures>/<sessionID>.capture/`:
///
///     manifest.json       CaptureManifest, replaced atomically
///     piece-000001.pcm    raw audio, Int16 little-endian, 48 kHz mono, no header
///     piece-000002.pcm    a new piece about every minute
///     recording.<ext>     the encoded file, worthless until the state is `encoded`
///
/// Audio is written and forced to disk about once per second, and only then
/// counted in the manifest and in the timer. Frame counts are the truth, never
/// clock values. While recording, the same committed audio also feeds the encoder,
/// so that Stop is quick. If that encoder fails, Stop encodes from the pieces.
///
/// # Saving, in this order
///
/// 1. close the microphone
/// 2. commit the last audio
/// 3. finish the encoded file (it forces itself to disk)
/// 4. manifest state `encoded`
/// 5. the library copies the file and forces its copy to disk
/// 6. manifest state `saved`, with the recording's ID
/// 7. delete the folder, audio first, manifest last
///
/// A crash or an error before 6 leaves a capture that `recoverableCaptures()`
/// offers. Between 5 and 6 the library is simply asked again: it is idempotent by
/// session ID. After 6 only the deletion is left, and the next launch does it.
///
/// # Discarding
///
/// State `discarded` is forced to disk first, then the folder is deleted. From
/// the marker on nothing can bring the capture back.
///
/// # How it works inside
///
/// All state changes are synchronous functions on this actor, which runs on its own
/// queue because it writes to disk. Everything that waits for the microphone goes
/// through one chain of jobs (`microphoneWork`) and reports back. Each change of
/// plan raises the session's `epoch`; an answer from an older epoch is ignored.
///
/// The app makes one recorder and keeps it. A second one on the same folder would
/// take the first one's running capture for a crashed one.
public actor CaptureRecorder: Recorder {
    private let captures: URL
    private let encoders: any AudioEncoderFactory
    private let library: any FinishedCaptureSink
    private let makeSource: @Sendable () -> any AudioSource
    private let clock: any CaptureClock
    private let storage: any FreeStorageProvider
    private let configuration: CaptureConfiguration
    private let files: CaptureFileOperations
    private let hook: (@Sendable (CaptureStep) async -> Void)?

    private let statuses = Broadcaster<RecorderStatus>()
    private let levels = Broadcaster<AudioLevel>()
    private let events = Broadcaster<RecorderEvent>()
    private let log = Logger(subsystem: "AvaNevis", category: "capture")

    private var current: Session?
    private var microphoneWork: Task<Void, Never>?
    /// Captures from an earlier run that are being saved or discarded now.
    private var busy: Set<CaptureSessionID> = []
    private var didHousekeeping = false

    private nonisolated let queue = DispatchSerialQueue(label: "AvaNevis.capture", qos: .userInitiated)
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    /// - Parameter makeSource: called once per recording.
    public init(
        directories: AppDirectories,
        encoders: any AudioEncoderFactory,
        library: any FinishedCaptureSink,
        makeSource: @escaping @Sendable () -> any AudioSource,
        clock: any CaptureClock = SystemCaptureClock(),
        storage: any FreeStorageProvider = VolumeFreeStorage(),
        configuration: CaptureConfiguration = CaptureConfiguration()
    ) {
        self.init(
            directories: directories, encoders: encoders, library: library, makeSource: makeSource,
            clock: clock, storage: storage, configuration: configuration, files: .live, hook: nil
        )
    }

    /// For tests: `files` breaks the disk, `hook` stops the recorder between steps.
    init(
        directories: AppDirectories,
        encoders: any AudioEncoderFactory,
        library: any FinishedCaptureSink,
        makeSource: @escaping @Sendable () -> any AudioSource,
        clock: any CaptureClock,
        storage: any FreeStorageProvider,
        configuration: CaptureConfiguration,
        files: CaptureFileOperations,
        hook: (@Sendable (CaptureStep) async -> Void)?
    ) {
        captures = directories.captures
        self.encoders = encoders
        self.library = library
        self.makeSource = makeSource
        self.clock = clock
        self.storage = storage
        self.configuration = configuration
        self.files = files
        self.hook = hook
    }

    // MARK: - What the app sees

    public func status() -> RecorderStatus {
        guard let s = current else { return .idle }
        return RecorderStatus(
            phase: s.phase,
            sessionID: s.id,
            startedAt: s.startedAt,
            capturedDuration: s.writer.manifest.duration,
            audioArriving: s.audioArriving,
            input: s.writer.manifest.input,
            storage: s.storage,
            warnings: s.warnings,
            gaps: s.writer.manifest.gaps,
            markers: s.writer.manifest.markers,
            audioOnly: s.writer.manifest.audioOnly
        )
    }

    public func statusStream() -> AsyncStream<RecorderStatus> { statuses.stream(initial: status()) }
    public func levelStream() -> AsyncStream<AudioLevel> { levels.stream() }
    public func eventStream() -> AsyncStream<RecorderEvent> { events.stream() }

    // MARK: - Start

    public func start(_ options: RecordingOptions) async throws(RecorderError) -> CaptureSessionID {
        if let s = current { throw .invalidState(s.phase) }
        housekeeping()

        let estimate = storageEstimate()
        if let estimate, estimate.remainingRecordingTime < configuration.minimumRecordingTime { throw .storageFull }

        let id = CaptureSessionID()
        let folder = CaptureFolder(captures: captures, id: id, files: files)
        let manifest = CaptureManifest(
            sessionID: id, startedAt: clock.date(),
            audioOnly: options.audioOnly, transcription: options.transcription
        )
        let writer = CaptureWriter(folder: folder, manifest: manifest, pieceDuration: configuration.pieceDuration)
        do {
            try folder.create()
            try writer.writeManifest()
        } catch {
            try? folder.delete()
            if isOutOfSpace(error) { throw .storageFull }
            throw .startFailed("The capture folder could not be made: \(error)")
        }

        let s = Session(id: id, writer: writer, source: makeSource(), inbox: AudioInbox(clock: clock), now: clock.seconds())
        s.storage = estimate
        updateStorageWarnings(s)
        current = s
        s.tasks = [
            Task { [weak self, clock, interval = configuration.tickInterval] in
                while !Task.isCancelled {
                    do { try await clock.sleep(for: interval) } catch { return }
                    await self?.tick()
                }
            },
            Task { [weak self, signals = s.inbox.signals] in
                for await _ in signals { await self?.drain() }
            },
        ]
        publish()
        requestOpen(s)
        let answer: Result<CaptureSessionID, RecorderError> = await withCheckedContinuation { s.startAnswer = $0 }
        return try answer.get()
    }

    /// Ends a start that has not opened the microphone yet. Nothing was recorded.
    /// It does not wait for the microphone, which may be what hangs.
    private func cancelStart(_ s: Session, _ error: RecorderError) {
        newPlan(s)
        enqueue(.shutDown(s.source))
        s.inbox.close()
        try? s.writer.folder.delete()
        end(s)
        s.startAnswer?.resume(returning: .failure(error))
        s.startAnswer = nil
    }

    // MARK: - Pause, resume, markers

    public func pause() async throws(RecorderError) {
        drain()
        guard let s = current else { throw .invalidState(.idle) }
        guard s.phase == .recording || s.phase == .interrupted else { throw .invalidState(s.phase) }
        newPlan(s)
        s.phase = .paused
        s.outage = nil
        s.willMarkGap(.userPause)
        audioStopped(s)
        // The microphone is released, not only ignored: the system's indicator goes
        // off, and nothing can be captured by mistake.
        enqueue(.close(s.source))
        publish()
        await waitForMicrophone()
        // What was heard up to the closing belongs to the recording.
        drain()
        if current === s, s.phase == .paused { commit(s) }
    }

    public func resume() async throws(RecorderError) {
        guard let s = current else { throw .invalidState(.idle) }
        guard s.phase == .paused || s.phase == .interrupted else { throw .invalidState(s.phase) }
        s.outage?.mayReopen = true
        requestOpen(s)
        let answer: Result<Void, RecorderError> = await withCheckedContinuation { s.resumeAnswers.append($0) }
        try answer.get()
    }

    /// The app is on screen again. The system does not promise to say when an
    /// interruption is over, and it may refuse the microphone to an app in the
    /// background, so an interrupted recording tries again now. The app calls this
    /// each time it becomes active.
    public func applicationDidBecomeActive() {
        drain()
        guard let s = current, s.phase == .interrupted else { return }
        s.outage?.mayReopen = true
        checkOutage(s)
        if s.phase == .interrupted { requestOpen(s) }
    }

    public func addMarker() {
        drain()
        guard let s = current, [.recording, .paused, .interrupted].contains(s.phase) else { return }
        s.writer.manifest.markers.append(s.position)
        writeManifest(s)
        publish()
    }

    // MARK: - Stop and Discard

    public func stop() async throws(RecorderError) -> StoppedRecording {
        drain()
        guard let s = current else { throw .invalidState(.idle) }
        switch s.phase {
        case .starting:
            cancelStart(s, .superseded)
            throw .noAudio
        case .cancelling:
            throw .superseded
        case .idle, .recording, .paused, .interrupted:
            beginSaving(s, .stopped)
        case .stopping:
            // A recording that ends by itself is being saved: that is the answer.
            break
        }
        guard let saving = s.saving else { throw .invalidState(s.phase) }
        return try await saving.value.get()
    }

    public func discard() async throws(RecorderError) {
        guard let s = current else { throw .invalidState(.idle) }
        switch s.phase {
        case .starting:
            cancelStart(s, .superseded)
            return
        case .stopping:
            throw .superseded
        case .cancelling:
            break
        case .idle, .recording, .paused, .interrupted:
            newPlan(s)
            s.phase = .cancelling
            audioStopped(s)
            s.inbox.close()
            enqueue(.shutDown(s.source))
            s.discarding = Task { await self.discardCurrent(s) }
        }
        guard let discarding = s.discarding else { throw .invalidState(s.phase) }
        try await discarding.value.get()
    }

    private func discardCurrent(_ s: Session) async -> Result<Void, RecorderError> {
        publish()
        s.encoder?.abandon()
        s.encoder = nil
        s.writer.closePiece()
        let result = await discard(s.writer.folder, s.writer.manifest)
        await waitForMicrophone()
        end(s)
        return result
    }

    /// Marker first, then the deletion.
    private func discard(_ folder: CaptureFolder, _ manifest: CaptureManifest) async -> Result<Void, RecorderError> {
        await hook?(.willMarkDiscarded)
        var manifest = manifest
        manifest.state = .discarded
        do {
            try folder.write(manifest)
        } catch {
            // No room for the marker, for example. Deleting outright also makes the
            // capture impossible to bring back, and it frees the room.
            log.error("Discard marker not written: \(error)")
            do {
                try folder.delete()
                return .success(())
            } catch {
                return .failure(.saveFailed("The capture could not be discarded: \(error)"))
            }
        }
        await hook?(.markedDiscarded)
        // When this fails the marker stays and the next launch tries again.
        do { try folder.delete() } catch { log.error("Discarded capture not deleted yet: \(error)") }
        return .success(())
    }

    /// Ends a recording without the user.
    private func endEarly(_ s: Session, _ reason: CaptureEndReason) {
        guard [.recording, .paused, .interrupted].contains(s.phase) else { return }
        beginSaving(s, reason)
        guard let saving = s.saving else { return }
        Task { [events, id = s.id] in
            switch await saving.value {
            case .success(let recording): events.send(.endedEarly(recording))
            // Also when there was no audio at all. The user has to hear that the
            // recording ended; `recoverableCaptures()` says whether anything is left.
            case .failure: events.send(.endedEarlyUnsaved(id, reason))
            }
        }
    }

    private func beginSaving(_ s: Session, _ reason: CaptureEndReason) {
        newPlan(s)
        s.phase = .stopping
        audioStopped(s)
        enqueue(.shutDown(s.source))
        s.saving = Task { await self.finish(s, reason) }
        publish()
    }

    private func finish(_ s: Session, _ reason: CaptureEndReason) async -> Result<StoppedRecording, RecorderError> {
        await waitForMicrophone()
        await hook?(.microphoneClosed)
        drain()
        s.inbox.close()
        commit(s)
        s.writer.closePiece()
        await hook?(.lastAudioCommitted)

        guard s.writer.manifest.frames > 0 else {
            s.encoder?.abandon()
            s.encoder = nil
            try? s.writer.folder.delete()
            end(s)
            return .failure(.noAudio)
        }

        var reason = reason
        if s.storageRanOut, reason == .stopped { reason = .storageFull }
        let result: Result<StoppedRecording, RecorderError>
        do {
            var manifest = s.writer.manifest
            manifest.clampPositions()
            var file: EncodedAudioFile?
            if let encoder = s.encoder {
                s.encoder = nil
                do {
                    file = try CaptureFolder.finish(encoder, expecting: manifest.frames)
                } catch {
                    encoder.abandon()
                    liveEncodingFailed(s, error)
                }
            }
            if file == nil {
                (file, manifest) = try await encodeAgain(s.writer.folder, manifest)
            }
            await hook?(.encoded)
            result = .success(try await save(s.writer.folder, manifest, file: file!, reason: reason))
        } catch {
            log.error("Capture kept for recovery: \(error)")
            result = .failure(.saveFailed("\(error)"))
        }
        end(s)
        return result
    }

    /// Steps 4 to 7 of the save order, the same for Stop and for recovery.
    private func save(
        _ folder: CaptureFolder, _ manifest: CaptureManifest, file: EncodedAudioFile, reason: CaptureEndReason
    ) async throws -> StoppedRecording {
        var manifest = manifest
        manifest.state = .encoded
        manifest.endReason = reason
        manifest.encoded = .init(fileName: file.url.lastPathComponent, frames: file.frameCount, bytes: file.byteCount)
        try folder.write(manifest)
        await hook?(.markedEncoded)

        let recordingID = try await library.commit(FinishedCapture(
            sessionID: folder.id,
            audioFile: file.url,
            startedAt: manifest.startedAt,
            duration: manifest.duration,
            audioOnly: manifest.audioOnly,
            endReason: reason,
            gaps: manifest.gaps,
            markers: manifest.markers,
            input: manifest.input,
            transcription: manifest.transcription
        ))
        await hook?(.libraryCommitted)

        manifest.state = .saved
        manifest.recordingID = recordingID
        try folder.write(manifest)
        await hook?(.markedSaved)

        // The recording is safe. A leftover folder is deleted at the next launch.
        do { try folder.delete() } catch { log.error("Saved capture not deleted yet: \(error)") }
        return StoppedRecording(recordingID: recordingID, duration: manifest.duration, endReason: reason)
    }

    /// Encoding hours of audio takes minutes, so it does not block this actor.
    private func encodeAgain(
        _ folder: CaptureFolder, _ manifest: CaptureManifest
    ) async throws -> (EncodedAudioFile, CaptureManifest) {
        let encoders = encoders
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try folder.encode(manifest, with: encoders) })
            }
        }
    }

    // MARK: - Recovery

    /// Deletes what earlier runs saved, discarded or never filled. Runs once,
    /// before the first use of the recorder; the app may call it at launch.
    public func housekeeping() {
        guard !didHousekeeping else { return }
        didHousekeeping = true
        for folder in CaptureFolder.all(in: captures, files: files) where folder.id != current?.id {
            switch folder.inspect() {
            case .finished, .empty:
                do { try folder.delete() } catch { log.error("Capture folder not deleted: \(error)") }
            case .recoverable:
                folder.removeTemporaryFiles()
            case .damaged(let reason):
                log.error("Capture kept but not recoverable: \(reason.rawValue, privacy: .public)")
            }
        }
    }

    public func recoverableCaptures() -> [RecoverableCapture] {
        housekeeping()
        return idleFolders().compactMap { folder in
            guard case .recoverable(let manifest, _) = folder.inspect() else { return nil }
            return RecoverableCapture(
                id: folder.id, startedAt: manifest.startedAt,
                recoverableDuration: manifest.duration, audioOnly: manifest.audioOnly
            )
        }.sorted { $0.startedAt < $1.startedAt }
    }

    /// Captures that are kept because something is wrong with them. The app may show
    /// them; `discardRecoverable` removes one when the user says so.
    public func damagedCaptures() -> [DamagedCapture] {
        housekeeping()
        return idleFolders().compactMap { folder in
            guard case .damaged(let reason) = folder.inspect() else { return nil }
            return DamagedCapture(id: folder.id, reason: reason)
        }
    }

    /// Folders that no recording, recovery or discard is using.
    private func idleFolders() -> [CaptureFolder] {
        CaptureFolder.all(in: captures, files: files).filter { $0.id != current?.id && !busy.contains($0.id) }
    }

    public func recover(_ id: CaptureSessionID) async throws(RecorderError) -> StoppedRecording {
        housekeeping()
        if busy.contains(id) || current?.id == id { throw .superseded }
        // Taking the folder from the listing also means that `id` is never used as a path.
        guard let folder = idleFolders().first(where: { $0.id == id }),
              case .recoverable(var manifest, var file) = folder.inspect()
        else { throw .noAudio }

        busy.insert(id)
        defer { busy.remove(id) }
        do {
            // A capture that got as far as `encoded` was ended properly and only its
            // save is missing, so it keeps the reason it ended with.
            let reason = file == nil ? .recoveredAfterInterruption : manifest.endReason ?? .recoveredAfterInterruption
            if file == nil {
                (file, manifest) = try await encodeAgain(folder, manifest)
                await hook?(.encoded)
            }
            return try await save(folder, manifest, file: file!, reason: reason)
        } catch {
            log.error("Recovery failed, capture kept: \(error)")
            throw .saveFailed("\(error)")
        }
    }

    public func discardRecoverable(_ id: CaptureSessionID) async throws(RecorderError) {
        housekeeping()
        if busy.contains(id) || current?.id == id { throw .superseded }
        // Already gone is what was asked for.
        guard let folder = idleFolders().first(where: { $0.id == id }) else { return }
        busy.insert(id)
        defer { busy.remove(id) }
        let manifest: CaptureManifest
        if case .recoverable(let found, _) = folder.inspect() {
            manifest = found
        } else {
            manifest = CaptureManifest(sessionID: id, startedAt: clock.date(), audioOnly: false)
        }
        try await discard(folder, manifest).get()
    }

    // MARK: - The microphone's jobs

    private enum MicrophoneJob: Sendable {
        case open(CaptureSessionID, epoch: Int)
        case close(any AudioSource)
        case shutDown(any AudioSource)
    }

    /// Runs after everything asked for before, also from an earlier session.
    private func enqueue(_ job: MicrophoneJob) {
        let previous = microphoneWork
        microphoneWork = Task {
            await previous?.value
            await self.run(job)
        }
    }

    private func run(_ job: MicrophoneJob) async {
        switch job {
        case .close(let source):
            await source.close()
            drain()
        case .shutDown(let source):
            await source.shutDown()
        case .open(let id, let epoch):
            guard let s = current, s.id == id, s.epoch == epoch else { return }
            // Everything heard before is counted by now, so the next audio follows the gap.
            drain()
            guard s.epoch == epoch else { return }
            s.gapToMark = s.gapToMark ?? s.comingGap
            s.comingGap = nil
            s.isInsideOpen = true
            let result: Result<AudioInputDescriptor?, AudioSourceError>
            do throws(AudioSourceError) {
                result = .success(try await s.source.open { [inbox = s.inbox] in inbox.deliver($0) })
            } catch {
                result = .failure(error)
            }
            // Whoever changed the plan has also queued what comes next.
            guard current === s, s.epoch == epoch else { return }
            s.isOpening = false
            s.isInsideOpen = false
            switch result {
            case .success(let input): didOpen(s, input)
            case .failure(let error): didNotOpen(s, error)
            }
        }
    }

    private func requestOpen(_ s: Session) {
        guard !s.isOpening else { return }
        s.isOpening = true
        enqueue(.open(s.id, epoch: s.epoch))
    }

    private func didOpen(_ s: Session, _ input: AudioInputDescriptor?) {
        s.openedAt = clock.seconds()
        s.writer.manifest.input = input ?? s.writer.manifest.input
        s.outage = nil
        if s.phase == .starting {
            let now = clock.date()
            s.startedAt = now
            s.audioEnd = s.openedAt
            s.writer.manifest.startedAt = now
        }
        s.phase = .recording
        publish()
        s.startAnswer?.resume(returning: .success(s.id))
        s.startAnswer = nil
        answerResume(s, .success(()))
        drain()
    }

    private func didNotOpen(_ s: Session, _ error: AudioSourceError) {
        let failure: RecorderError = switch error {
        case .permissionDenied: .microphoneDenied
        case .unavailable(let reason): .startFailed(reason)
        }
        switch s.phase {
        case .starting:
            cancelStart(s, failure)
        case .recording:
            // Reopening after a route change failed.
            loseInput(s, retryAt: clock.seconds() + configuration.reopenInterval)
        case .paused:
            enqueue(.close(s.source))
        default:
            s.outage?.nextAttempt = clock.seconds() + configuration.reopenInterval
        }
        answerResume(s, .failure(failure))
    }

    /// Waits until the microphone is closed, but not forever: the audio is already
    /// here, and a hanging audio service must not keep it from being saved.
    private func waitForMicrophone() async {
        guard let work = microphoneWork else { return }
        let (done, signal) = AsyncStream<Void>.makeStream()
        let waiter = Task { await work.value; signal.finish() }
        let limit = Task { [clock, limit = configuration.closeLimit] in
            do { try await clock.sleep(for: limit) } catch { return }
            signal.finish()
        }
        for await _ in done {}
        waiter.cancel()
        limit.cancel()
    }

    // MARK: - Incoming audio and events

    /// Takes everything the microphone delivered. Never waits.
    ///
    /// While the microphone is opening, deliveries stay in the inbox: what they mean
    /// (the end of a gap, an interruption of the new audio) is known only once it is
    /// open. `didOpen` and every change of plan let them through.
    private func drain() {
        guard let s = current, s.phase != .starting, s.phase != .cancelling, !s.isInsideOpen else { return }
        while let item = s.inbox.next() {
            switch item.event {
            case .audio(let samples): take(samples, arrival: item.arrival, s)
            case .interruptionBegan: interruptionBegan(s, at: item.arrival)
            case .interruptionEnded(let shouldResume): interruptionEnded(s, shouldResume: shouldResume)
            case .inputChanged(let input, let needsReopen): inputChanged(s, input, needsReopen: needsReopen)
            case .mediaServicesReset: mediaServicesReset(s)
            case .failed(let reason):
                log.error("Microphone failed: \(reason, privacy: .public)")
                if s.phase == .recording { loseInput(s, retryAt: clock.seconds()) }
            }
        }
        commitIfDue(s)
    }

    private func take(_ samples: [Int16], arrival: TimeInterval, _ s: Session) {
        guard !s.storageRanOut else { return }
        let start = arrival - PCMFormat.capture.duration(ofFrames: Int64(samples.count))
        let missing = start - s.audioEnd
        // Chunks arrive a little early or late. Below these limits nothing was lost.
        let tolerance: TimeInterval = switch s.gapToMark {
        case .userPause, .interruption: 0.01
        case .some: 0.3
        case nil: 1
        }
        if missing > tolerance {
            s.writer.manifest.gaps.append(CaptureGap(
                position: s.position, duration: missing, reason: s.gapToMark ?? .unknown
            ))
        }
        // The rest of the old microphone's audio can still come before the gap.
        if missing > tolerance || arrival > s.openedAt { s.gapToMark = nil }
        s.audioEnd = arrival
        s.pending += samples

        guard s.phase == .recording else { return }
        s.meter.add(samples) { levels.send($0) }
        if s.interruptionAnnounced {
            // Said only now, when audio really arrives again.
            s.interruptionAnnounced = false
            events.send(.resumedAfterInterruption(gap: max(0, missing)))
        }
        if !s.audioArriving {
            s.audioArriving = true
            s.warnings.remove(.noAudioArriving)
            publish()
        }
    }

    private func interruptionBegan(_ s: Session, at time: TimeInterval) {
        guard s.phase == .recording || s.phase == .interrupted else { return }
        if s.phase == .interrupted, s.outage?.kind == .interruption {
            s.outage?.mayReopen = false
        } else {
            s.outage = Outage(kind: .interruption, since: time, mayReopen: false, nextAttempt: time)
        }
        interrupt(s)
    }

    /// The microphone is gone and it is not another app's doing.
    private func loseInput(_ s: Session, retryAt: TimeInterval) {
        s.outage = Outage(kind: .inputLost, since: clock.seconds(), mayReopen: true, nextAttempt: retryAt)
        // The audio session is kept: in the background it might not come back.
        interrupt(s, closing: false)
        checkOutage(s)
    }

    private func interrupt(_ s: Session, closing: Bool = true) {
        newPlan(s)
        let isNew = s.phase != .interrupted
        s.phase = .interrupted
        s.willMarkGap(.interruption)
        audioStopped(s)
        if closing { enqueue(.close(s.source)) }
        // The system may suspend the app any moment now.
        commit(s)
        guard s.phase == .interrupted else { return }
        publish()
        if isNew {
            s.interruptionAnnounced = true
            events.send(.interrupted)
        }
    }

    private func interruptionEnded(_ s: Session, shouldResume: Bool) {
        guard s.phase == .interrupted, s.outage?.kind == .interruption, shouldResume else { return }
        s.outage?.mayReopen = true
        s.outage?.nextAttempt = clock.seconds()
        checkOutage(s)
    }

    private func inputChanged(_ s: Session, _ input: AudioInputDescriptor?, needsReopen: Bool) {
        if let input, input != s.writer.manifest.input {
            s.writer.manifest.input = input
            publish()
        }
        if needsReopen { reopen(s, .routeChange) }
    }

    private func mediaServicesReset(_ s: Session) {
        if s.phase == .recording {
            reopen(s, .interruption)
        } else if s.phase == .interrupted {
            // The service that would have reported the end of the interruption is gone.
            s.outage?.mayReopen = true
        }
    }

    /// Rebuilds the microphone while the recording goes on.
    private func reopen(_ s: Session, _ reason: CaptureGapReason) {
        // Route changes come in bursts; one rebuild that has not run yet does for all.
        guard s.phase == .recording, !s.isOpening else { return }
        s.willMarkGap(reason)
        requestOpen(s)
    }

    /// Ends an interruption that lasts too long, or tries to end it.
    private func checkOutage(_ s: Session) {
        guard s.phase == .interrupted, let outage = s.outage else { return }
        let now = clock.seconds()
        switch outage.kind {
        case .interruption where now - outage.since >= configuration.interruptionLimit:
            endEarly(s, .interruptionNotResumed)
        case .inputLost where now - outage.since >= configuration.inputLossLimit:
            endEarly(s, .inputLost)
        default:
            if outage.mayReopen, now >= outage.nextAttempt { requestOpen(s) }
        }
    }

    // MARK: - Writing

    private func commitIfDue(_ s: Session) {
        let perCommit = Int(configuration.commitInterval * Double(PCMFormat.capture.sampleRate))
        guard let last = s.lastCommit, clock.seconds() - last < configuration.commitInterval, s.pending.count < perCommit
        else { return commit(s) }
    }

    /// Forces the waiting audio to disk, then counts it, then encodes it.
    private func commit(_ s: Session) {
        guard !s.pending.isEmpty, !s.storageRanOut else { return }
        let samples = s.pending
        do {
            try s.writer.append(samples)
        } catch {
            s.warnings.insert(.writeFailed)
            log.error("Audio not written: \(error)")
            if isOutOfSpace(error) { return stopWriting(s) }
            // The failed piece is closed for good. The audio is still in memory and
            // gets one chance in a new piece. If that fails too, the disk is broken.
            try? s.writer.writeManifest()
            do {
                try s.writer.append(samples)
            } catch {
                log.error("Audio not written to a new piece either: \(error)")
                return stopWriting(s)
            }
        }
        s.pending.removeAll(keepingCapacity: true)
        s.lastCommit = clock.seconds()
        encode(samples, s)
        writeManifest(s)
        s.writer.rollIfNeeded()
        publish()
    }

    /// Nothing more can be written: keep what was committed and save it. The end
    /// reasons have no separate case for a defective disk; the warning tells.
    private func stopWriting(_ s: Session) {
        s.storageRanOut = true
        s.pending = []
        // Published before the phase changes: no status may show living audio now.
        audioStopped(s)
        publish()
        endEarly(s, .storageFull)
    }

    private func writeManifest(_ s: Session) {
        do {
            try s.writer.writeManifest()
        } catch {
            // The audio itself is on disk, and recovery finds it there. The next
            // commit writes the manifest again.
            s.warnings.insert(.writeFailed)
            log.error("Manifest not written: \(error)")
            if isOutOfSpace(error) { stopWriting(s) }
        }
    }

    private func encode(_ samples: [Int16], _ s: Session) {
        guard !s.liveEncoderIsGone else { return }
        do {
            if s.encoder == nil {
                let url = s.writer.folder.encodedURL(encoders)
                s.encoder = try encoders.makeEncoder(at: url, format: .capture)
                CaptureFolder.allowWritingWhileLocked(url)
            }
            try samples.withUnsafeBufferPointer { try s.encoder?.append($0) }
        } catch {
            s.encoder?.abandon()
            s.encoder = nil
            liveEncodingFailed(s, error)
        }
    }

    private func liveEncodingFailed(_ s: Session, _ error: any Error) {
        s.liveEncoderIsGone = true
        s.warnings.insert(.liveEncodingFailed)
        log.error("Live encoding failed, encoding again from the raw audio at Stop: \(error)")
        publish()
    }

    // MARK: - Watching

    /// Called a few times per second during a session.
    func tick() {
        drain()
        guard let s = current else { return }
        let now = clock.seconds()
        switch s.phase {
        case .starting:
            if now - s.createdAt >= configuration.startLimit {
                cancelStart(s, .startFailed("The microphone did not open in time."))
                return
            }
        case .recording:
            if now - max(s.audioEnd, s.openedAt) >= configuration.watchdogInterval, !s.warnings.contains(.noAudioArriving) {
                s.audioArriving = false
                s.warnings.insert(.noAudioArriving)
                publish()
            }
        case .interrupted:
            checkOutage(s)
        default:
            break
        }
        guard current === s else { return }
        if now - s.storageCheckedAt >= configuration.storageCheckInterval {
            s.storageCheckedAt = now
            s.storage = storageEstimate()
            updateStorageWarnings(s)
            publish()
        }
        if now - s.publishedAt >= 1 { publish() }
    }

    private func storageEstimate() -> StorageEstimate? {
        // The captures folder may not exist before the first recording.
        try? FileManager.default.createDirectory(at: captures, withIntermediateDirectories: true)
        return storage.freeBytes(at: captures).map { configuration.estimate(freeBytes: $0, format: .capture) }
    }

    private func updateStorageWarnings(_ s: Session) {
        s.warnings.subtract([.storageLow, .storageCritical])
        guard let left = s.storage?.remainingRecordingTime else { return }
        if left < configuration.storageCriticalTime {
            s.warnings.insert(.storageCritical)
        } else if left < configuration.storageLowTime {
            s.warnings.insert(.storageLow)
        }
    }

    // MARK: - Session

    private func publish() {
        current?.publishedAt = clock.seconds()
        statuses.send(status())
    }

    private func audioStopped(_ s: Session) {
        s.audioArriving = false
        s.warnings.remove(.noAudioArriving)
        s.meter = LevelMeter()
    }

    /// Makes every answer that is still on its way obsolete. The caller queues what
    /// the microphone has to do instead.
    private func newPlan(_ s: Session) {
        s.epoch += 1
        s.isOpening = false
        s.isInsideOpen = false
        answerResume(s, .failure(.superseded))
    }

    private func answerResume(_ s: Session, _ answer: Result<Void, RecorderError>) {
        let waiting = s.resumeAnswers
        s.resumeAnswers = []
        for continuation in waiting { continuation.resume(returning: answer) }
    }

    private func end(_ s: Session) {
        for task in s.tasks { task.cancel() }
        guard current === s else { return }
        current = nil
        publish()
    }

    /// For tests: waits until nothing is left to do.
    func settle() async {
        while true {
            drain()
            let work = microphoneWork
            await work?.value
            if work == microphoneWork { break }
        }
        drain()
    }
}

/// The moments between which a crash must lose nothing.
enum CaptureStep: Hashable, Sendable {
    case microphoneClosed
    case lastAudioCommitted
    case encoded
    case markedEncoded
    case libraryCommitted
    case markedSaved
    case willMarkDiscarded
    case markedDiscarded
}

/// Why nothing is recorded in phase `interrupted`.
private struct Outage {
    enum Kind { case interruption, inputLost }

    var kind: Kind
    var since: TimeInterval
    /// False until the system says that the interruption is over.
    var mayReopen: Bool
    var nextAttempt: TimeInterval
}

/// One recording from Start to its end. Only the recorder touches it.
private final class Session {
    let id: CaptureSessionID
    let writer: CaptureWriter
    let source: any AudioSource
    let inbox: AudioInbox
    let createdAt: TimeInterval

    var phase = RecorderPhase.starting
    var epoch = 0
    /// An open job is queued or running.
    var isOpening = false
    /// The source's `open` has been called and has not answered yet.
    var isInsideOpen = false
    var outage: Outage?
    var startAnswer: CheckedContinuation<Result<CaptureSessionID, RecorderError>, Never>?
    var resumeAnswers: [CheckedContinuation<Result<Void, RecorderError>, Never>] = []
    var saving: Task<Result<StoppedRecording, RecorderError>, Never>?
    var discarding: Task<Result<Void, RecorderError>, Never>?
    var tasks: [Task<Void, Never>] = []

    var startedAt: Date?
    var openedAt: TimeInterval
    /// Audio that is not on disk yet, about a second at most.
    var pending: [Int16] = []
    var lastCommit: TimeInterval?
    var encoder: (any IncrementalAudioEncoder)?
    var liveEncoderIsGone = false
    /// No write is tried any more.
    var storageRanOut = false

    /// When the last chunk ended, on the recorder's clock.
    var audioEnd: TimeInterval
    /// The reason for a gap that began, while the microphone is still closed.
    var comingGap: CaptureGapReason?
    /// The microphone was opened again: the next chunk ends this gap.
    var gapToMark: CaptureGapReason?
    var interruptionAnnounced = false

    var audioArriving = false
    var warnings: Set<RecorderWarning> = []
    var storage: StorageEstimate?
    var storageCheckedAt: TimeInterval
    var publishedAt: TimeInterval
    var meter = LevelMeter()

    init(id: CaptureSessionID, writer: CaptureWriter, source: any AudioSource, inbox: AudioInbox, now: TimeInterval) {
        self.id = id
        self.writer = writer
        self.source = source
        self.inbox = inbox
        createdAt = now
        openedAt = now
        audioEnd = now
        storageCheckedAt = now
        publishedAt = now
    }

    /// The end of the audio received so far, in seconds.
    var position: TimeInterval {
        writer.manifest.format.duration(ofFrames: writer.manifest.frames + Int64(pending.count))
    }

    /// The first reason wins while no audio has come back in between.
    func willMarkGap(_ reason: CaptureGapReason) {
        comingGap = comingGap ?? gapToMark ?? reason
        gapToMark = nil
    }
}
