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
///     piece-000001.counts-<frames>
///                         only after a failed write: the piece's later frames are
///                         also in the next piece, see `CaptureFolder.noteRepeatedEnd`
///     committed.count     the committed frames of the piece being written, never forced
///                         to disk, see `CommittedCount`
///     recording.<ext>     the encoded file, worthless until the state is `encoded`
///     capture.lock        locked while a recorder has the capture open
///
/// and next to them `<captures>/recorder.lock`, locked while a recorder lives. See
/// `CaptureLocks`. The captures folder is left out of device backups.
///
/// Audio is written and forced to disk about once per second, and only then
/// counted in the timer. The manifest is written with the same commit when it has
/// something new to say: a piece that begins or is full, a marker, a gap, another
/// input. The count of the piece being written waits for the next such moment, for a
/// pause, an interruption or the end, because recovery reads that piece to its last
/// whole frame. Frame counts are the truth, never clock values. While recording, the same committed audio also feeds the encoder,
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
/// A crash or an error before 5 is done leaves a capture that
/// `recoverableCaptures()` offers. Once 5 has returned the recording is saved,
/// whatever happens to 6 and 7: Stop succeeds, and `housekeeping()` does the rest.
/// It asks the library about every capture that may have got as far as 5. One that
/// the library has, or had until the user deleted the recording, is removed and
/// never offered. When the library cannot answer, the capture is kept and reported
/// by `keptCaptures()` until it can. A capture that cannot be read, or that a newer
/// version wrote, may have got that far too, so the library is asked about it as well.
///
/// # Discarding
///
/// 1. state `discarded` is forced to disk; from here on nothing can bring it back
/// 2. the library removes what an unfinished save left there
/// 3. the folder is deleted
///
/// When 2 or 3 fails the folder stays with its marker, and housekeeping tries again.
/// Which of the two modules may touch what is written down at `FinishedCaptureSink`.
///
/// # How it works inside
///
/// All state changes are synchronous functions on this actor, which runs on its own
/// queue because it writes to disk. Everything that waits for the microphone goes
/// through one chain of jobs (`microphoneWork`) and reports back. Each change of
/// plan raises the session's `epoch`; an answer from an older epoch is ignored.
///
/// Writes block that queue. `StatusBoard` notices from outside when one hangs.
///
/// # One recorder
///
/// The app builds exactly one `CaptureRecorder` per process and keeps it. There is
/// one microphone, and a capture found on disk is a crashed one only when no other
/// recorder is writing it. The locks enforce it: while one recorder lives, a second
/// one on the same folder cannot start, and it finds, recovers and removes nothing.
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

    private nonisolated let board = StatusBoard()
    private nonisolated let locks = CaptureLocks()
    private nonisolated let levels = LevelBoard()
    private let events = Broadcaster<RecorderEvent>()
    private let log = Logger(subsystem: "AvaNevis", category: "capture")

    /// Set before the microphone is asked to open, and gone with every end of it.
    private var current: Session? { didSet { flag?.set(current != nil) } }
    /// Keeps the heavy models away.
    private let flag: RecordingFlag?
    private var microphoneWork: Task<Void, Never>?
    /// Captures from an earlier run that are being saved or discarded now.
    private var busy: Set<CaptureSessionID> = []
    private var settling: Task<Void, Never>?
    /// The library was found to have these, at a commit or when asked. Never offered
    /// again, also when their folder could not be removed yet, and a late Recover or
    /// Discard gets a true answer although the folder is gone.
    private var savedCaptures: [CaptureSessionID: StoppedRecording] = [:]
    /// The library's last answer about these was that it does not have them.
    private var unsavedCaptures: Set<CaptureSessionID> = []
    /// Those of them that a recording lists all the same, without its whole audio.
    private var repairs: [CaptureSessionID: RecordingID] = [:]
    /// The library's last answer about these was that the user deleted the recording.
    private var deletedRecordings: Set<CaptureSessionID> = []
    /// Kept captures whose raw audio is being copied out. They are also in `busy`.
    private var exporting: Set<CaptureSessionID> = []
    /// What the user was last told about each capture, by whichever list.
    private var shown: [CaptureSessionID: KeptCapture.Condition] = [:]
    /// Those that `keptCaptures()` had, and what became of the ones that left it. Both only
    /// grow while the process lives.
    private var listed: Set<CaptureSessionID> = []
    private var settled: [SettledCapture] = []

    private nonisolated let queue = DispatchSerialQueue(label: "AvaNevis.capture", qos: .userInitiated)
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    /// - Parameters:
    ///   - makeSource: called once per recording.
    ///   - flag: set as long as there is a recording.
    public init(
        directories: AppDirectories,
        encoders: any AudioEncoderFactory,
        library: any FinishedCaptureSink,
        makeSource: @escaping @Sendable () -> any AudioSource,
        clock: any CaptureClock = SystemCaptureClock(),
        storage: any FreeStorageProvider = VolumeFreeStorage(),
        configuration: CaptureConfiguration = CaptureConfiguration(),
        flag: RecordingFlag? = nil
    ) {
        self.init(
            directories: directories, encoders: encoders, library: library, makeSource: makeSource,
            clock: clock, storage: storage, configuration: configuration, files: .live, hook: nil, flag: flag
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
        hook: (@Sendable (CaptureStep) async -> Void)?,
        flag: RecordingFlag? = nil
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
        self.flag = flag
        // A failure here is met again, and answered, at the first use.
        try? CaptureFolder.prepare(captures)
        _ = locks.takeRecorder(in: captures)
    }

    /// For tests: lets go of every lock and does nothing else, as when the process
    /// dies. The recorder must not be used afterwards.
    nonisolated func simulateProcessDeath() { locks.die() }

    /// Whether the captures folder is this recorder's.
    private func claimCaptures() -> CaptureLocks.Answer {
        let answer = locks.takeRecorder(in: captures)
        guard case .gone = answer else { return answer }
        do { try CaptureFolder.prepare(captures) } catch { return .failed(error) }
        return locks.takeRecorder(in: captures)
    }

    private var ownsCaptures: Bool {
        if case .held = claimCaptures() { true } else { false }
    }

    // MARK: - What the app sees

    /// Answers also while a write hangs, with the last status and what is wrong.
    public nonisolated func status() async -> RecorderStatus {
        if let status = board.whileWriting { return status }
        return await currentStatus()
    }

    private func currentStatus() -> RecorderStatus {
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
            audioOnly: s.writer.manifest.audioOnly,
            tag: s.writer.manifest.tag,
            transcription: s.writer.manifest.transcription
        )
    }

    public nonisolated func statusStream() async -> AsyncStream<RecorderStatus> {
        if board.whileWriting != nil { return board.stream(initial: nil) }
        return await currentStatusStream()
    }

    private func currentStatusStream() -> AsyncStream<RecorderStatus> { board.stream(initial: currentStatus()) }
    public func eventStream() -> AsyncStream<RecorderEvent> { events.stream() }

    // These answer also while a write hangs. They are `async` although none waits:
    // otherwise a caller that knows this type gets the protocol's stand-ins, which are
    // empty.
    public nonisolated func levelStream() async -> AsyncStream<AudioLevel> { levels.stream() }
    public nonisolated func recentLevels() async -> RecentAudioLevels { levels.recent }
    public nonisolated func followLevels() async -> (recent: RecentAudioLevels, stream: AsyncStream<AudioLevel>) {
        levels.follow()
    }

    // MARK: - Start

    public func start(_ options: RecordingOptions) async throws(RecorderError) -> CaptureSessionID {
        if let s = current { throw .invalidState(s.phase) }
        switch claimCaptures() {
        case .held: break
        case .inUse, .gone:
            throw .startFailed("Another recording is already using AvaNevis’s storage.")
        case .failed(let error):
            log.error("Captures folder not locked: \(error)")
            if isOutOfSpace(error) { throw .storageFull }
            throw .startFailed("AvaNevis’s recording storage could not be opened. \(Self.reason(error))")
        }
        // The part of the housekeeping that needs no answer from the library: a start
        // does not wait for that.
        removeSavedAndEmpty()

        let estimate = storageEstimate()
        if let estimate, estimate.remainingRecordingTime < configuration.minimumRecordingTime { throw .storageFull }

        let id = CaptureSessionID()
        let folder = CaptureFolder(captures: captures, id: id, files: files)
        let manifest = CaptureManifest(
            sessionID: id, startedAt: clock.date(),
            audioOnly: options.audioOnly, transcription: options.transcription, tag: options.tag
        )
        let writer = CaptureWriter(folder: folder, manifest: manifest, pieceDuration: configuration.pieceDuration)
        do {
            try folder.create()
            switch locks.take(folder) {
            case .held: break
            case .inUse, .gone: throw POSIXError(.EWOULDBLOCK)
            case .failed(let error): throw error
            }
            try writer.writeManifest()
        } catch {
            try? folder.delete()
            locks.release(id)
            log.error("Capture folder not made: \(error)")
            if isOutOfSpace(error) { throw .storageFull }
            throw .startFailed("Storage for the recording could not be created. \(Self.reason(error))")
        }

        let inbox = AudioInbox(clock: clock, sampleLimit: Int(PCMFormat.capture.frames(in: configuration.memoryLimit)))
        let s = Session(id: id, writer: writer, source: makeSource(), inbox: inbox, now: clock.seconds())
        s.storage = estimate
        updateStorageWarnings(s)
        current = s
        s.ticker = makeTicker()
        s.tasks = [
            Task { [weak self, signals = s.inbox.signals] in
                for await _ in signals { await self?.drain() }
            },
            // Detached: on the recorder's queue it would wait for the write it watches.
            Task.detached { [board, clock, configuration] in
                while !Task.isCancelled {
                    let delay = board.check(at: clock.seconds(), limit: configuration.watchdogInterval)
                    do { try await clock.sleep(for: max(configuration.tickInterval, delay)) } catch { return }
                }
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
        audioStopped(s)
        commitAndCount(s)
        // That write can have ended the recording.
        guard s.phase == .recording || s.phase == .interrupted else { throw .invalidState(s.phase) }
        endInterruption(s)
        newPlan(s)
        enter(.paused, s)
        s.outage = nil
        s.willMarkGap(.userPause)
        // The microphone is released, not only ignored: the system's indicator goes
        // off, and nothing can be captured by mistake.
        enqueue(.close(s.source))
        await waitForMicrophone()
        commitRest(s)
    }

    /// The user's Pause, Stop or Discard ends what an interruption had to say: that it began,
    /// when nobody has heard that yet, and that the recording goes on by itself. Call it
    /// before `newPlan`, which sends what is untold.
    private func endInterruption(_ s: Session) {
        if s.interruptionAnnounced, !s.interruptionIsUntold { events.send(.interruptionEndedByPause) }
        s.interruptionIsUntold = false
        s.interruptionAnnounced = false
    }

    /// Pause and interruption: what was heard up to the closing belongs to the
    /// recording, and nothing may stay in memory, because the system can suspend the
    /// app from now on. So the new phase is announced after that is on disk. `tick`
    /// does not let a microphone that hangs while closing delay it by more than a
    /// second.
    private func enter(_ phase: RecorderPhase, _ s: Session) {
        s.phase = phase
        s.phaseIsUnannounced = true
        s.phaseBegan = clock.seconds()
    }

    /// Called when the microphone has closed, or is not waited for any longer.
    private func commitRest(_ s: Session) {
        drain()
        guard current === s, s.phase == .paused || s.phase == .interrupted else { return }
        commitAndCount(s)
        guard s.phase == .paused || s.phase == .interrupted else { return }
        announcePhase(s)
    }

    private func announcePhase(_ s: Session) {
        guard s.phaseIsUnannounced else { return }
        s.phaseIsUnannounced = false
        publish()
        tellInterruption(s)
    }

    private func tellInterruption(_ s: Session) {
        guard s.interruptionIsUntold else { return }
        s.interruptionIsUntold = false
        events.send(.interrupted)
    }

    public func resume() async throws(RecorderError) {
        guard let s = current else { throw .invalidState(.idle) }
        guard s.phase == .paused || s.phase == .interrupted else { throw .invalidState(s.phase) }
        s.outage?.mayReopen = true
        s.resumeAskedAt = s.resumeAskedAt ?? clock.seconds()
        requestOpen(s)
        let answer: Result<Void, RecorderError> = await withCheckedContinuation { s.resumeAnswers.append($0) }
        try answer.get()
    }

    /// The microphone hangs while opening. The phase stays what it was, and the user can
    /// try again. The microphone is closed as soon as it answers, and what it picks up
    /// until then is not recorded: nobody was told that the recording goes on.
    private func giveUpResuming(_ s: Session) {
        answerResume(s, .failure(.startFailed("The microphone did not open in time.")))
        newPlan(s)
        s.refusesAudio = true
        s.outage?.nextAttempt = clock.seconds() + configuration.reopenInterval
        enqueue(.close(s.source))
    }

    /// The app is on screen again. The system does not promise to say when an
    /// interruption is over, and it may refuse the microphone to an app in the
    /// background, so an interrupted recording tries again now, and for a short while
    /// after: the call may be ending just then. Looking at the app during a call must not
    /// start tries without an end: those wait for the system's word or the user's Resume.
    /// The app calls this each time it becomes active.
    public func applicationDidBecomeActive() {
        drain()
        guard let s = current, s.phase == .interrupted else { return }
        checkOutage(s)
        guard s.phase == .interrupted else { return }
        s.outage?.triesUntil = clock.seconds() + configuration.returnTriesLimit
        requestOpen(s)
    }

    public func addMarker() {
        drain()
        guard let s = current, [.recording, .paused, .interrupted].contains(s.phase) else { return }
        mark(s)
    }

    public func markIfRecording() -> MarkResult {
        // Can change the phase, or end the recording.
        drain()
        guard let s = current else { return .notMarked(.idle) }
        guard s.phase == .recording else { return s.endedWithoutAudio ? .endedUnsaved : .notMarked(s.phase) }
        let position = s.position
        mark(s)
        // Writing can have ended the recording. The marker goes into what is saved then,
        // unless no audio ever reached the disk: then nothing is saved.
        guard s.storageRanOut else { return .marked(position) }
        guard !s.endedWithoutAudio else { return .endedUnsaved }
        return .marked(min(position, s.writer.manifest.duration))
    }

    // `async` although it does not wait: see `levelStream`.
    public func setTag(_ tag: String?, for session: CaptureSessionID) async -> TagChange {
        change(\.tag, to: tag, for: session, named: "Tag")
    }

    public func setTranscription(_ request: TranscriptionRequest?, for session: CaptureSessionID) async -> TagChange {
        change(\.transcription, to: request, for: session, named: "Language")
    }

    private func change<Value: Equatable>(
        _ part: WritableKeyPath<CaptureManifest, Value>, to value: Value, for session: CaptureSessionID, named name: String
    ) -> TagChange {
        drain()
        guard let s = current, s.id == session, [.starting, .recording, .paused, .interrupted].contains(s.phase) else { return .notOpen }
        guard s.writer.manifest[keyPath: part] != value else { return .changed }
        // Optional, so a disk that refuses it says nothing about the audio: no warning, and
        // the recording does not end. The audio that waits in memory stays there.
        var failure: (any Error)?
        watchingTheDisk {
            do { try s.writer.change(part, to: value) } catch { failure = error }
        }
        if let failure {
            log.error("\(name, privacy: .public) not written: \(failure)")
            return .notWritten(Self.failure(failure))
        }
        publish()
        return .changed
    }

    private func mark(_ s: Session) {
        s.writer.manifest.markers.append(s.position)
        writeSoon(s)
    }

    /// Something new in the manifest goes to disk now.
    private func writeSoon(_ s: Session) {
        // The audio that waits goes first: when there is no room for the manifest,
        // nothing is written any more, and the open piece may still have taken it.
        watchingTheDisk { if s.pending.isEmpty { writeManifest(s) } else { write(s) } }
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
            endInterruption(s)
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
            endInterruption(s)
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
        let result = await discard(s.writer.folder, s.writer.manifest, running: true)
        await waitForMicrophone()
        end(s)
        return result
    }

    /// Marker first, then the library's unfinished copy, then the folder.
    ///
    /// Success means that the capture can never come back. When something could not be
    /// removed now, its marker makes the next housekeeping try again.
    ///
    /// Without the marker, only a full disk is no reason to stop: removing makes room. What
    /// else keeps the marker from being written most likely keeps the folder from being
    /// removed too, so a kept capture then stays whole, with the library's copy, and the
    /// user can try again. The recording that is `running` goes in any case. It was never
    /// handed to the library, so there is nothing to guess, and a capture left behind would
    /// come back after its Discard.
    private func discard(
        _ folder: CaptureFolder, _ manifest: CaptureManifest, running: Bool
    ) async -> Result<Void, RecorderError> {
        await hook?(.willMarkDiscarded)
        var manifest = manifest
        manifest.state = .discarded
        var markerFailure: (any Error)?
        func mark() -> Bool {
            do {
                try folder.write(manifest)
                return true
            } catch {
                log.error("Discard marker not written: \(error)")
                markerFailure = error
                return false
            }
        }
        var isMarked = mark()
        if !running, let error = markerFailure, !isOutOfSpace(error) {
            // It can be in place and only its flush have failed. Then the discard has begun.
            guard case .discarded = folder.inspect() else { return Self.notDiscarded(error) }
        }
        if isMarked { await hook?(.markedDiscarded) }
        var isForgotten = true
        do {
            try await library.forgetUnfinishedCommit(of: folder.id)
        } catch {
            log.error("Unfinished copy of a discarded capture not removed: \(error)")
            isForgotten = false
        }
        // Removing the copy can have made room for the marker.
        isMarked = isMarked || mark()
        if isForgotten { await hook?(.copyForgotten) }
        if isMarked {
            if isForgotten {
                do { try folder.delete() } catch { log.error("Discarded capture not deleted yet: \(error)") }
            }
            return .success(())
        }
        // The library may have the recording by now. Without its answer nothing goes.
        if !running, !isForgotten, let markerFailure { return Self.notDiscarded(markerFailure) }
        // Deleting outright also makes the capture impossible to bring back: the
        // library does not import a copy whose capture is gone.
        do { try folder.delete() } catch {
            log.error("Capture not discarded: \(error)")
            return Self.notDiscarded(error)
        }
        return isForgotten ? .success(()) : .failure(.saveFailed(.onlyLibraryCopyStayed))
    }

    /// For people. The log has the error itself.
    private static func reason(_ error: any Error) -> String {
        switch error {
        case CaptureFolder.EncodingProblem.noReadableAudio: "None of its audio could be read."
        case CaptureFolder.EncodingProblem.incomplete: "Part of its audio could not be read."
        default: ErrorReason.text(error)
        }
    }

    private static func failure(_ error: any Error, _ before: String = "") -> FailureReason {
        FailureReason(before + reason(error), technical: ErrorReason.technical(error))
    }

    private static func notDiscarded(_ error: any Error) -> Result<Void, RecorderError> {
        .failure(.saveFailed(Self.failure(error)))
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
            case .failure(let error): events.send(.endedEarlyUnsaved(id, reason, technical: error.technical))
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
        let interval = Signposts.begin("capture.stopSave")
        defer { Signposts.end("capture.stopSave", interval) }
        await waitForMicrophone()
        await hook?(.microphoneClosed)
        drain()
        s.inbox.close()
        commitAndCount(s)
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
            result = .failure(.saveFailed(Self.failure(error)))
        }
        end(s)
        return result
    }

    /// Steps 4 to 7 of the save order, the same for Stop and for recovery.
    private func save(
        _ folder: CaptureFolder, _ manifest: CaptureManifest, file: EncodedAudioFile, reason: CaptureEndReason
    ) async throws -> StoppedRecording {
        var manifest = manifest
        let digest = try folder.files.digest(file.url)
        // An encoded file from an earlier run, damaged since. What was noted about it stays, so
        // that the next attempt knows too.
        let noted = manifest.encoded?.sha256
        manifest.state = .encoded
        manifest.endReason = reason
        manifest.encoded = .init(
            fileName: file.url.lastPathComponent, frames: file.frameCount, bytes: file.byteCount, sha256: noted ?? digest
        )
        try folder.write(manifest)
        await hook?(.markedEncoded)

        // Whether it works or not, an earlier answer is out of date.
        unsavedCaptures.remove(folder.id)
        let recordingID: RecordingID
        do {
            recordingID = try await library.commit(FinishedCapture(
                sessionID: folder.id,
                audioFile: file.url,
                audioSHA256: digest,
                isIntact: noted == nil || noted == digest,
                startedAt: manifest.startedAt,
                duration: manifest.duration,
                audioOnly: manifest.audioOnly,
                endReason: reason,
                gaps: manifest.gaps,
                markers: manifest.markers,
                input: manifest.input,
                transcription: manifest.transcription,
                tag: manifest.tag
            ))
        } catch {
            // It can fail after the new list is in place. Only the library knows, and
            // `saved` promises that everything is on disk. The digest goes along: a repair that
            // did not happen leaves damaged audio of the right size.
            let note = FinishedAudioNote(sha256: manifest.encoded?.sha256, byteCount: manifest.encoded?.bytes)
            guard case .saved(let id)? = try? await library.recordingID(forCapture: folder.id, noted: note) else { throw error }
            log.error("The commit failed after it had saved: \(error)")
            recordingID = id
        }
        // The recording is safe now. Nothing after this line may report a failed save;
        // what is left over goes with the next housekeeping.
        let saved = StoppedRecording(recordingID: recordingID, duration: manifest.duration, endReason: reason)
        savedCaptures[folder.id] = saved
        // Also one that nobody was shown, when it is being recovered.
        if busy.contains(folder.id) { settle(folder.id, .saved(recordingID)) } else { settleIfShown(folder.id, .saved(recordingID)) }
        await hook?(.libraryCommitted)

        manifest.state = .saved
        manifest.recordingID = recordingID
        do {
            try folder.write(manifest)
            await hook?(.markedSaved)
            try folder.delete()
        } catch {
            log.error("Saved capture not removed yet: \(error)")
        }
        return saved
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

    private func isBetterThanFile(
        _ folder: CaptureFolder, _ raw: CaptureExamination.RawAudio, _ file: EncodedAudioFile, noted: String?
    ) async throws -> Bool {
        let encoders = encoders
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try folder.isBetterThanFile(raw, file, noted: noted, encoders: encoders) })
            }
        }
    }

    // MARK: - Recovery

    /// Settles what earlier runs left: removes captures that the library has, that the
    /// user discarded or whose recording the user deleted, and those that never held
    /// audio. The app may call it at launch; the functions below do it by themselves.
    ///
    /// Leaves alone what a recorder has open, and does nothing while another recorder
    /// has the captures folder.
    public func housekeeping() async {
        let previous = settling
        let run = Task {
            await previous?.value
            await self.settleLeftovers()
        }
        settling = run
        await run.value
    }

    private func settleLeftovers() async {
        guard ownsCaptures else { return }
        removeSavedAndEmpty()
        for folder in idleFolders() {
            let seen = look(folder)
            switch seen?.finding {
            case .discarded: await finishDiscard(folder)
            case .recoverable(_, _, mayBeSaved: true), .damaged(_, mayBeSaved: true): await askLibrary(folder, seen?.note)
            default: break
            }
        }
    }

    private func removeSavedAndEmpty() {
        for folder in idleFolders() {
            holding(folder) {
                switch folder.inspect() {
                case .saved(let recordingID):
                    if let recordingID { settleIfShown(folder.id, .saved(recordingID)) }
                    do { try folder.delete() } catch { log.error("Capture folder not deleted: \(error)") }
                case .empty:
                    settleIfShown(folder.id, .empty)
                    do { try folder.delete() } catch { log.error("Capture folder not deleted: \(error)") }
                case .recoverable:
                    folder.removeTemporaryFiles()
                case .damaged(let reason, _):
                    log.error("Capture kept but not recoverable: \(reason.rawValue, privacy: .public)")
                case .discarded:
                    // The marker is also written for a recording that the user deleted,
                    // and then that has been said already.
                    if !settled.contains(where: { $0.id == folder.id }) { settleIfShown(folder.id, .discarded) }
                }
            }
        }
    }

    private func settle(_ id: CaptureSessionID, _ outcome: SettledCapture.Outcome) {
        if let index = settled.firstIndex(where: { $0.id == id }) {
            settled[index].outcome = outcome
        } else {
            settled.append(SettledCapture(id: id, outcome: outcome))
        }
    }

    /// The ordinary clean-up at launch is not worth a word. A row that was on screen is.
    private func settleIfShown(_ id: CaptureSessionID, _ outcome: SettledCapture.Outcome) {
        if listed.contains(id) { settle(id, outcome) }
    }

    /// The second half of a discard that was cut short.
    private func finishDiscard(_ folder: CaptureFolder) async {
        do {
            try await library.forgetUnfinishedCommit(of: folder.id)
        } catch {
            return log.error("Unfinished copy of a discarded capture not removed: \(error)")
        }
        guard isIdle(folder.id) else { return }
        holding(folder) {
            guard case .discarded = folder.inspect() else { return }
            do { try folder.delete() } catch { log.error("Discarded capture not deleted yet: \(error)") }
        }
    }

    /// Finds out whether a capture is already a recording, and removes it if so.
    private func askLibrary(_ folder: CaptureFolder, _ note: FinishedAudioNote?) async {
        let answer: CaptureSaveState
        do {
            if let note {
                answer = try await library.recordingID(forCapture: folder.id, noted: note)
            } else {
                answer = try await library.recordingID(forCapture: folder.id)
            }
        } catch {
            unsavedCaptures.remove(folder.id)
            return log.error("The library could not be asked about a capture: \(error)")
        }
        // While waiting, the user may have begun to recover it.
        guard isIdle(folder.id) else { return }
        unsavedCaptures.remove(folder.id)
        deletedRecordings.remove(folder.id)
        repairs[folder.id] = nil
        switch answer {
        case .notSaved, .audioLost:
            if case .audioLost(let id) = answer { repairs[folder.id] = id }
            unsavedCaptures.insert(folder.id)
            // Saved once, but the library's audio is gone since: this is the only copy.
            // Without the folder, the earlier answer still stands for a late Recover.
            if folder.exists { savedCaptures[folder.id] = nil }
        case .saved(let id):
            settleIfShown(folder.id, .saved(id))
            remove(folder, as: .saved, id)
        case .deleted:
            savedCaptures[folder.id] = nil
            deletedRecordings.insert(folder.id)
            settleIfShown(folder.id, .recordingDeleted)
            remove(folder, as: .discarded, nil)
        }
    }

    private func remove(_ folder: CaptureFolder, as state: CaptureManifest.State, _ recordingID: RecordingID?) {
        holding(folder) {
            var manifest: CaptureManifest
            var isOurs = true
            switch folder.inspect() {
            case .recoverable(let found, _, mayBeSaved: true): manifest = found
            case .damaged(.newerVersion, _):
                manifest = CaptureManifest(sessionID: folder.id, startedAt: clock.date(), audioOnly: false)
                isOurs = false
            case .damaged(_, mayBeSaved: true): manifest = CaptureManifest(sessionID: folder.id, startedAt: clock.date(), audioOnly: false)
            default: return
            }
            if let recordingID, savedCaptures[folder.id] == nil {
                savedCaptures[folder.id] = StoppedRecording(
                    recordingID: recordingID, duration: manifest.duration,
                    endReason: manifest.endReason ?? .recoveredAfterInterruption
                )
            }
            // What a newer version keeps beside the audio is not known here. It is not
            // offered any more, and that version removes it.
            guard isOurs else { return }
            manifest.state = state
            manifest.recordingID = recordingID
            // Without the marker, on a full disk for example, a deletion cut short is
            // found in state `encoded` again, and the library gives the same answer.
            do { try folder.write(manifest) } catch { log.error("Settled capture not marked: \(error)") }
            do { try folder.delete() } catch { log.error("Settled capture not deleted yet: \(error)") }
        }
    }

    /// Never contains a capture that the library has.
    public func recoverableCaptures() async -> [RecoverableCapture] {
        await housekeeping()
        return lookAtAll().found.compactMap { found in
            guard found.capture.condition == .cutOff || found.capture.condition == .saveFailed, let manifest = found.manifest else { return nil }
            shown[found.capture.id] = found.capture.condition
            return RecoverableCapture(
                id: found.capture.id, startedAt: manifest.startedAt,
                recoverableDuration: manifest.duration, audioOnly: manifest.audioOnly
            )
        }.sorted { $0.startedAt < $1.startedAt }
    }

    /// Captures that are kept because something is wrong with them. The app may show
    /// them; `discardRecoverable` removes one when the user says so, except while the
    /// library cannot be asked about it (`libraryUnavailable`).
    public func damagedCaptures() async -> [DamagedCapture] {
        await housekeeping()
        return lookAtAll().found.compactMap { found in
            let reason: DamagedCapture.Reason
            switch found.capture.condition {
            case .cutOff, .saveFailed: return nil
            case .unreadable: reason = .unreadable
            case .noAudioFound: reason = .noAudioFound
            case .newerVersion: reason = .newerVersion
            case .libraryUnavailable: reason = .libraryUnavailable
            }
            shown[found.capture.id] = found.capture.condition
            return DamagedCapture(id: found.capture.id, reason: reason)
        }
    }

    /// A capture whose audio is being exported stays in the list with the same facts,
    /// although Recover and Discard answer `superseded` until the export has ended. One
    /// that is being recovered or discarded is in neither list until that has ended.
    public func keptCaptures() async -> KeptCaptures {
        await housekeeping()
        let look = lookAtAll()
        let captures = look.found.map(\.capture).sorted {
            ($0.startedAt ?? .distantFuture, $0.id.rawValue) < ($1.startedAt ?? .distantFuture, $1.id.rawValue)
        }
        for capture in captures {
            shown[capture.id] = capture.condition
            listed.insert(capture.id)
        }
        // One that was settled and is kept again, because the library lost its audio.
        settled.removeAll { old in captures.contains { $0.id == old.id } }
        return KeptCaptures(captures: captures, settled: settled, isComplete: look.isComplete)
    }

    private struct Found {
        var capture: KeptCapture
        /// What recovery would save. `nil` when there is nothing to recover.
        var manifest: CaptureManifest?
    }

    /// The one look at the disk behind all lists. Does not wait, so nothing changes
    /// between two captures. Not complete when a capture that is not found may still exist:
    /// it could not be looked at, or somebody has it open. The one being recorded is known.
    private func lookAtAll() -> (found: [Found], isComplete: Bool) {
        guard ownsCaptures else { return ([], false) }
        let listing = CaptureFolder.list(captures, files: files)
        var isComplete = listing.isComplete
        let all: [Found] = listing.folders.compactMap { folder in
            let id = folder.id
            guard id != current?.id, savedCaptures[id] == nil, !deletedRecordings.contains(id) else { return nil }
            // This recorder holds the lock while it exports, and nothing else can change.
            guard let seen = exporting.contains(id) ? folder.examine() : isIdle(id) ? look(folder) : nil else {
                if folder.exists { isComplete = false }
                return nil
            }
            return found(folder, seen)
        }
        return (all, isComplete)
    }

    private func found(_ folder: CaptureFolder, _ seen: CaptureExamination) -> Found? {
        var capture = KeptCapture(
            id: folder.id, condition: .unreadable, startedAt: seen.startedAt, audioOnly: seen.audioOnly,
            canExportRawAudio: seen.raw.map(folder.canRead) ?? false,
            location: "\(captures.lastPathComponent)/\(folder.url.lastPathComponent)"
        )
        var manifest: CaptureManifest?
        let isUnknown: Bool
        switch seen.finding {
        case .saved, .discarded, .empty:
            return nil
        case .recoverable(let found, _, let mayBeSaved):
            isUnknown = mayBeSaved && !unsavedCaptures.contains(folder.id)
            manifest = found
            capture.audioDuration = found.duration
            capture.canRecover = !isUnknown
            // A recovery that could not be saved gives its own reason to a capture that
            // was cut off all the same.
            let wasEnded = found.endReason != nil && found.endReason != .recoveredAfterInterruption
            capture.condition = wasEnded ? .saveFailed : .cutOff
        case .damaged(let reason, let mayBeSaved):
            isUnknown = mayBeSaved && !unsavedCaptures.contains(folder.id)
            switch reason {
            case .unreadable: capture.condition = .unreadable
            case .newerVersion: capture.condition = .newerVersion
            case .noAudioFound: (capture.condition, capture.audioDuration) = (.noAudioFound, 0)
            case .libraryUnavailable: capture.condition = .libraryUnavailable
            }
        }
        if isUnknown {
            (capture.condition, capture.deletion) = (.libraryUnavailable, .libraryUnavailable)
        } else {
            capture.repairs = repairs[folder.id]
        }
        capture.byteCount = folder.byteCount()
        return Found(capture: capture, manifest: manifest)
    }

    /// Folders that no recording, recovery or discard of this recorder is using.
    private func idleFolders() -> [CaptureFolder] {
        CaptureFolder.list(captures, files: files).folders.filter { isIdle($0.id) }
    }

    private func isIdle(_ id: CaptureSessionID) -> Bool { id != current?.id && !busy.contains(id) }

    /// Does `work` with the capture locked. Skips it when somebody has it open.
    private func holding(_ folder: CaptureFolder, _ work: () -> Void) {
        switch locks.take(folder) {
        case .held:
            work()
            locks.release(folder.id)
        case .inUse, .gone:
            break
        case .failed(let error):
            log.error("Capture left alone, it could not be locked: \(error)")
        }
    }

    /// `nil` for a capture that somebody has open. One that cannot be locked for
    /// another reason is not touched either, but the user hears about it.
    private func look(_ folder: CaptureFolder) -> CaptureExamination? {
        switch locks.take(folder) {
        case .held:
            defer { locks.release(folder.id) }
            return folder.examine()
        case .inUse, .gone: return nil
        case .failed: return CaptureExamination(finding: .damaged(.unreadable, mayBeSaved: true))
        }
    }

    /// Opens a capture from an earlier run. The caller ends it with `letGo`.
    private func open(_ id: CaptureSessionID) throws(RecorderError) -> CaptureFolder? {
        if !ownsCaptures || !isIdle(id) { throw .superseded }
        if savedCaptures[id] != nil { throw .superseded }
        // Taking the folder from the listing also means that `id` is never used as a path.
        guard let folder = idleFolders().first(where: { $0.id == id }) else { return nil }
        switch locks.take(folder) {
        case .held: break
        case .gone: return nil
        case .inUse: throw .superseded
        case .failed(let error):
            log.error("Capture not locked: \(error)")
            throw .saveFailed(Self.failure(error, "This recording could not be opened. "))
        }
        busy.insert(id)
        return folder
    }

    private func letGo(_ id: CaptureSessionID) {
        busy.remove(id)
        locks.release(id)
    }

    public func recover(_ id: CaptureSessionID) async throws(RecorderError) -> StoppedRecording {
        await housekeeping()
        if let saved = savedCaptures[id], ownsCaptures, isIdle(id) {
            // Saved already, perhaps from another window. The user may have deleted it since.
            let recording: CaptureSaveState
            do { recording = try await library.recordingID(forCapture: id) } catch {
                log.error("The library could not be asked about a saved capture: \(error)")
                throw .saveFailed(Self.failure(error))
            }
            guard case .saved(saved.recordingID) = recording else { throw .noAudio }
            settle(id, .saved(saved.recordingID))
            return saved
        }
        guard let folder = try open(id) else { throw .noAudio }
        defer { letGo(id) }
        var manifest: CaptureManifest
        var file: EncodedAudioFile?
        let seen = folder.examine(checksEncodedFile: true)
        switch seen.finding {
        case .recoverable(_, _, mayBeSaved: true) where !unsavedCaptures.contains(id),
             .damaged(_, mayBeSaved: true) where !unsavedCaptures.contains(id):
            throw Self.libraryDidNotAnswer
        case .recoverable(let found, let encoded, _): (manifest, file) = (found, encoded)
        default: throw .noAudio
        }
        do {
            // A capture that got as far as `encoded` was ended properly and only its
            // save is missing, so it keeps the reason it ended with, also when its
            // encoded file has to be made again.
            let reason = manifest.endReason ?? .recoveredAfterInterruption
            if let damaged = file, let raw = seen.raw, raw.manifest.frames > 0, !raw.incomplete.isEmpty || raw.manifest.frames < manifest.frames,
               try await isBetterThanFile(folder, raw, damaged, noted: manifest.encoded?.sha256) {
                (file, manifest) = (nil, raw.manifest)
            }
            if file == nil {
                (file, manifest) = try await encodeAgain(folder, manifest)
                await hook?(.encoded)
            }
            return try await save(folder, manifest, file: file!, reason: reason)
        } catch {
            log.error("Recovery failed, capture kept: \(error)")
            throw .saveFailed(Self.failure(error))
        }
    }

    /// Looks again before anything is removed. The user may have been told that a capture
    /// holds nothing that can be read, and now it does, after a file error that has
    /// passed for example. That audio was not what they gave up, so it stays, and the
    /// next look offers it.
    public func discardRecoverable(_ id: CaptureSessionID) async throws(RecorderError) {
        await housekeeping()
        // Already gone is what was asked for, but not when it was saved: `open` then
        // throws `superseded`, because the recording is in the library.
        guard let folder = try open(id) else { return }
        defer { letGo(id) }
        let manifest: CaptureManifest
        switch folder.inspect() {
        case .recoverable(_, _, mayBeSaved: true) where !unsavedCaptures.contains(id),
             .damaged(_, mayBeSaved: true) where !unsavedCaptures.contains(id):
            throw Self.libraryDidNotAnswer
        case .recoverable where shown[id] == .unreadable || shown[id] == .noAudioFound:
            throw .saveFailed("The audio of this recording can be read again, so it was not discarded.")
        case .recoverable(let found, _, _):
            manifest = found
        default:
            manifest = CaptureManifest(sessionID: id, startedAt: clock.date(), audioOnly: false)
        }
        let result = await discard(folder, manifest, running: false)
        // Without its folder it cannot come back, whatever else went wrong.
        if (try? result.get()) != nil || !folder.exists {
            settle(id, .discarded)
            events.send(.discarded(id))
        }
        try result.get()
    }

    /// Does not begin with the housekeeping, so that this alone changes nothing in the
    /// captures folder.
    public func exportRawAudio(of id: CaptureSessionID, to directory: URL) async throws(RawAudioExportError) -> RawAudioExport {
        // What is checked here is also where the file goes.
        let directory = directory.standardizedFileURL
        // Nothing may ever be added to a capture, or look like one.
        guard !CaptureFolder.isInside(directory, captures) else {
            throw .failed("The audio cannot be exported into AvaNevis’s recording folder.")
        }
        // A question to the library about this capture would find it in use, and its
        // answer would be lost.
        await settling?.value
        if savedCaptures[id] != nil || deletedRecordings.contains(id) { throw .notFound }
        let opened: CaptureFolder?
        do throws(RecorderError) {
            opened = try open(id)
        } catch {
            if case .saveFailed(let reason) = error { throw .failed(reason.text) }
            throw .inUse
        }
        guard let folder = opened else { throw .notFound }
        exporting.insert(id)
        defer {
            exporting.remove(id)
            letGo(id)
        }
        let seen = folder.examine()
        switch seen.finding {
        case .saved, .discarded: throw .notFound
        default: break
        }
        guard let raw = seen.raw else { throw .noReadableAudio }
        guard let size = CaptureFolder.waveSize(frames: raw.manifest.frames, format: raw.manifest.format) else { throw .tooLong }
        // Left by an export during which the app died. Another one that runs now has its own.
        if exporting.count == 1 { CaptureFolder.removeUnfinishedExports(in: directory) }
        // An export must not end a recording that is running. A folder that is not there yet
        // has no volume to ask.
        let reserve = current == nil ? 0 : configuration.storageReserve
        if let free = storage.freeBytes(at: CaptureFolder.nearestExisting(directory)), free - reserve < size { throw .storageFull(needed: size) }
        await hook?(.exportBegan)

        let name = CaptureFolder.rawAudioName(startedAt: seen.startedAt, id: id)
        let flag = CancellationFlag()
        // Hours of audio take a while, so it does not block this actor.
        let result: Result<RawAudioExport, any Error> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: Result {
                        try folder.writeWave(raw, to: directory, name: name) { flag.value }
                    })
                }
            }
        } onCancel: {
            flag.set()
        }
        do { return try result.get() } catch {
            log.error("Raw audio not exported: \(error)")
            if let error = error as? RawAudioExportError { throw error }
            if case CaptureFolder.EncodingProblem.noReadableAudio = error { throw .noReadableAudio }
            if error is CancellationError { throw .failed("The export was cancelled.") }
            if isOutOfSpace(error) { throw .storageFull(needed: size) }
            throw .failed(Self.reason(error))
        }
    }

    /// The library may have the recording, or the user may have deleted it there.
    /// Recovering or discarding the capture would be a guess.
    private static let libraryDidNotAnswer = RecorderError.saveFailed(
        "The library could not be asked whether it has this recording."
    )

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
            if let s = current { commitRest(s) }
        case .shutDown(let source):
            await source.shutDown()
        case .open(let id, let epoch):
            guard let s = current, s.id == id, s.epoch == epoch else { return }
            // Everything heard before is counted by now, so the next audio follows the gap.
            drain()
            guard s.epoch == epoch else { return }
            s.refusesAudio = false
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
        retime()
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
            // Whatever it is can move the next tick.
            retime()
            if item.dropped > 0 { markDropped(item.dropped, s) }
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
        let dropped = s.inbox.takeTrailingDrop()
        if dropped > 0 { markDropped(dropped, s) }
        commitIfDue(s)
    }

    /// The disk hung for so long that this many samples found no room in memory.
    private func markDropped(_ samples: Int, _ s: Session) {
        guard !s.storageRanOut else { return }
        let length = PCMFormat.capture.duration(ofFrames: Int64(samples / PCMFormat.capture.channels))
        // Counted from here, so that a gap with another reason right after is not longer for it.
        s.audioEnd += length
        if let last = s.writer.manifest.gaps.last, last.reason == .storageStall, last.position == s.position {
            s.writer.manifest.gaps[s.writer.manifest.gaps.count - 1].duration += length
        } else {
            s.writer.manifest.gaps.append(CaptureGap(position: s.position, duration: length, reason: .storageStall))
        }
    }

    private func take(_ samples: [Int16], arrival: TimeInterval, _ s: Session) {
        guard !s.storageRanOut, !s.refusesAudio else { return }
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
        audioStopped(s)
        // The system may suspend the app any moment now.
        commitAndCount(s)
        // That write can have ended the recording.
        guard s.phase == .recording || s.phase == .interrupted else { return }
        newPlan(s)
        if s.phase != .interrupted {
            s.interruptionAnnounced = true
            s.interruptionIsUntold = true
        }
        enter(.interrupted, s)
        s.willMarkGap(.interruption)
        if closing { enqueue(.close(s.source)) } else { announcePhase(s) }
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
        if now - outage.since >= limit(outage.kind) {
            endEarly(s, outage.kind == .interruption ? .interruptionNotResumed : .inputLost)
        } else if outage.mayTry(at: now), now >= outage.nextAttempt {
            requestOpen(s)
        }
    }

    private func limit(_ kind: Outage.Kind) -> TimeInterval {
        switch kind {
        case .interruption: configuration.interruptionLimit
        case .inputLost: configuration.inputLossLimit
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
        watchingTheDisk { write(s) }
    }

    /// Before a stretch without new audio, or the end: the manifest then also has the
    /// exact count.
    ///
    /// Only the count is new here: whatever else the manifest had to say went out with
    /// the commit or goes out with the write that follows. Recovery does not need the
    /// count, since it reads the open piece to its last whole frame. So a failure, also
    /// a full disk, ends nothing and warns of nothing; the next manifest carries it.
    private func commitAndCount(_ s: Session) {
        commit(s)
        guard !s.storageRanOut, s.writer.manifestLacksFrames else { return }
        watchingTheDisk {
            do {
                try s.writer.writeManifest()
            } catch {
                log.error("Manifest not written for the count alone: \(error)")
            }
        }
    }

    /// Everything that writes while recording goes through here. See `StatusBoard`.
    private func watchingTheDisk(_ work: () -> Void) {
        board.writeBegins(at: clock.seconds())
        work()
        // It had hung and was reported. Writes flow again.
        if board.writeEnded() { publish() }
    }

    /// Writes what is pending. It is taken out of the session, not copied: a second
    /// reference would make the emptied buffer a new allocation at every commit.
    private func write(_ s: Session) {
        var samples: [Int16] = []
        swap(&samples, &s.pending)
        let interval = Signposts.begin("capture.commit")
        defer { Signposts.end("capture.commit", interval) }
        do {
            try Signposts.interval("capture.writePiece") { try s.writer.append(samples) }
        } catch {
            s.warnings.insert(.writeFailed)
            log.error("Audio not written: \(error)")
            if isOutOfSpace(error) { return stopWriting(s) }
            // The failed piece is closed for good. The audio is still in memory and
            // gets one chance in a new piece. If that fails too, the disk is broken.
            try? s.writer.writeManifest()
            do {
                try Signposts.interval("capture.writePiece") { try s.writer.append(samples) }
            } catch {
                log.error("Audio not written to a new piece either: \(error)")
                return stopWriting(s)
            }
        }
        s.lastCommit = clock.seconds()
        encode(samples, s)
        // The buffer is used again, but not one that grew while the disk was slow. Before
        // the manifest, whose failure can end the recording: `stopWriting` has the last word.
        if samples.count <= 2 * PCMFormat.capture.sampleRate {
            samples.removeAll(keepingCapacity: true)
            swap(&samples, &s.pending)
        }
        writeManifest(s, evenIfOnlyCounted: false)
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

    /// - Parameter evenIfOnlyCounted: false leaves it when only the open piece has grown.
    private func writeManifest(_ s: Session, evenIfOnlyCounted: Bool = true) {
        do {
            if evenIfOnlyCounted { try s.writer.writeManifest() } else { try s.writer.writeManifestIfNeeded() }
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
            try Signposts.interval("capture.opusAppend") {
                try samples.withUnsafeBufferPointer { try s.encoder?.append($0) }
            }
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

    /// One `tick` after the other. While recording, and while anything is under way, that is
    /// every `tickInterval`. A pause or an interruption with nothing under way sleeps until
    /// there is something to do, and whatever changes that before then calls `retime`.
    private func makeTicker() -> Task<Void, Never> {
        Task { [weak self, clock] in
            while !Task.isCancelled {
                guard let delay = await self?.nextTickDelay() else { return }
                do { try await clock.sleep(for: delay) } catch { return }
                await self?.timerFired()
            }
        }
    }

    /// A ticker in a long sleep does not see what has changed since, so a new one takes its
    /// place. It looks only when the step that called this has ended or waits.
    private func retime() {
        guard let s = current, s.isTickingSlowly else { return }
        s.isTickingSlowly = false
        s.ticker?.cancel()
        s.ticker = makeTicker()
    }

    private func nextTickDelay() -> TimeInterval? {
        // A replaced ticker must not have a say in how the new one is seen.
        guard !Task.isCancelled, let s = current else { return nil }
        let oneTick = configuration.tickInterval
        // Recording has its watchdog. The others wait for something that is on its way: an
        // announcement, an answer to Resume, the microphone, audio or an event not taken yet.
        guard s.phase == .paused || s.phase == .interrupted, !s.phaseIsUnannounced,
              s.resumeAskedAt == nil, !s.isOpening, s.pending.isEmpty, s.inbox.isEmpty
        else { return oneTick }
        var due = s.storageCheckedAt + configuration.storageCheckInterval
        if owesRepetition(s) { due = min(due, s.publishedAt + 1) }
        if s.phase == .interrupted, let outage = s.outage {
            due = min(due, outage.since + limit(outage.kind))
            // One that is overdue is made now, and by now the tries can be over.
            let next = max(outage.nextAttempt, clock.seconds())
            if outage.mayTry(at: next) { due = min(due, next) }
        }
        let delay = max(oneTick, due - clock.seconds())
        s.isTickingSlowly = delay > oneTick
        return delay
    }

    private func timerFired() {
        // One that was replaced while it waited for its turn leaves this to the new one.
        guard !Task.isCancelled else { return }
        current?.isTickingSlowly = false
        tick()
    }

    /// A pause can last for hours, and each word wakes everybody who listens: when nothing
    /// changes, one repetition is enough, for somebody whom an older answer to `status()`
    /// reached after the news.
    private func owesRepetition(_ s: Session) -> Bool { !s.isRepeated || !board.isLast(currentStatus()) }

    /// Called by the ticker. Tests call it themselves.
    func tick() {
        drain()
        guard let s = current else { return }
        let now = clock.seconds()
        if now - s.phaseBegan >= 1 { announcePhase(s) }
        if let asked = s.resumeAskedAt, now - asked >= configuration.startLimit { giveUpResuming(s) }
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
            let before = (s.storage, s.warnings)
            s.storage = storageEstimate()
            updateStorageWarnings(s)
            if before != (s.storage, s.warnings) { publish() }
        }
        // While recording once per second in any case.
        if now - s.publishedAt >= 1, s.phase == .recording || owesRepetition(s) { publish() }
    }

    private func storageEstimate() -> StorageEstimate? {
        storage.freeBytes(at: captures).map { configuration.estimate(freeBytes: $0, format: .capture) }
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

    /// Says nothing while a pause or an interruption is not announced yet: that phase
    /// promises that the last audio is on disk. `announcePhase` publishes then.
    private func publish() {
        // What is said now is repeated in a second.
        retime()
        if current?.phaseIsUnannounced == true { return }
        let status = currentStatus()
        current?.publishedAt = clock.seconds()
        current?.isRepeated = board.isLast(status)
        board.publish(status)
    }

    private func audioStopped(_ s: Session) {
        s.audioArriving = false
        s.warnings.remove(.noAudioArriving)
        s.meter = LevelMeter()
    }

    /// Makes every answer that is still on its way obsolete. The caller queues what
    /// the microphone has to do instead.
    ///
    /// A microphone that was opening to end a pause or an interruption can still deliver until
    /// it is closed. The screen never said that the recording goes on, so that is not recorded.
    /// One that was only rebuilt while recording is heard to the end.
    private func newPlan(_ s: Session) {
        if s.isInsideOpen, s.phase == .paused || s.phase == .interrupted { s.refusesAudio = true }
        s.epoch += 1
        s.isOpening = false
        s.isInsideOpen = false
        // Whatever comes next has its own phase to publish, but the event is not lost.
        s.phaseIsUnannounced = false
        tellInterruption(s)
        answerResume(s, .failure(.superseded))
        retime()
    }

    private func answerResume(_ s: Session, _ answer: Result<Void, RecorderError>) {
        let waiting = s.resumeAnswers
        s.resumeAnswers = []
        s.resumeAskedAt = nil
        for continuation in waiting { continuation.resume(returning: answer) }
    }

    private func end(_ s: Session) {
        s.ticker?.cancel()
        for task in s.tasks { task.cancel() }
        locks.release(s.id)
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
    case copyForgotten
    case exportBegan
}

/// Why nothing is recorded in phase `interrupted`.
private struct Outage {
    enum Kind { case interruption, inputLost }

    var kind: Kind
    var since: TimeInterval
    /// False until the system says that the interruption is over.
    var mayReopen: Bool
    var nextAttempt: TimeInterval
    /// Until then it is tried without that word: the user has come back to the app.
    var triesUntil = -TimeInterval.infinity

    func mayTry(at time: TimeInterval) -> Bool { mayReopen || time < triesUntil }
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
    /// When the first of `resumeAnswers` was asked for.
    var resumeAskedAt: TimeInterval?
    /// The microphone may open after nobody waits for it any more. See `giveUpResuming` and `newPlan`.
    var refusesAudio = false
    var saving: Task<Result<StoppedRecording, RecorderError>, Never>?
    var discarding: Task<Result<Void, RecorderError>, Never>?
    var tasks: [Task<Void, Never>] = []
    /// Calls `tick`.
    var ticker: Task<Void, Never>?
    /// It sleeps for more than one tick. See `retime`.
    var isTickingSlowly = false

    var startedAt: Date?
    var openedAt: TimeInterval
    /// Audio that is not on disk yet, about a second at most.
    var pending: [Int16] = []
    var lastCommit: TimeInterval?
    var encoder: (any IncrementalAudioEncoder)?
    var liveEncoderIsGone = false
    /// No write is tried any more.
    var storageRanOut = false
    /// And none was successful before: there is nothing to save.
    var endedWithoutAudio: Bool { storageRanOut && writer.manifest.frames == 0 }

    /// When the last chunk ended, on the recorder's clock.
    var audioEnd: TimeInterval
    /// The reason for a gap that began, while the microphone is still closed.
    var comingGap: CaptureGapReason?
    /// The microphone was opened again: the next chunk ends this gap.
    var gapToMark: CaptureGapReason?
    var interruptionAnnounced = false
    /// Paused or interrupted, but the last audio is not on disk yet. See `enter`.
    var phaseIsUnannounced = false
    var phaseBegan: TimeInterval = 0
    var interruptionIsUntold = false

    var audioArriving = false
    var warnings: Set<RecorderWarning> = []
    var storage: StorageEstimate?
    var storageCheckedAt: TimeInterval
    var publishedAt: TimeInterval
    /// What was published last was the same as before it.
    var isRepeated = false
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
