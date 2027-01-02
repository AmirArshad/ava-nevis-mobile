import AVCore
import AVFAudio
import Foundation
import Synchronization
@testable import AvaNevis

func sample(_ id: String, title: String = "Title", status: TranscriptionStatus = .pending, audioOnly: Bool = false,
            request: TranscriptionRequest? = nil) -> Recording {
    Recording(id: RecordingID(id), title: title, date: Date(timeIntervalSince1970: 1_700_000_000), duration: 60,
              audioOnly: audioOnly, transcription: status, transcriptionRequest: request)
}

func deletedSample(_ id: String, title: String = "Title", at deletedAt: Date = .now, isDue: Bool = false, bytes: Int64 = 1_000) -> DeletedRecording {
    DeletedRecording(id: DeletedRecordingID("entry-\(id)"), recording: sample(id, title: title), deletedAt: deletedAt,
                     removalDate: deletedAt.addingTimeInterval(RecentlyDeleted.keepingTime), isDue: isDue, byteCount: bytes)
}

/// What several doubles were asked, in one order.
actor CallLog {
    private(set) var calls: [String] = []
    func add(_ call: String) { calls.append(call) }
}

actor LibraryDouble: RecordingLibrary {
    var items: [Recording]
    var entries: [DeletedRecording] = []
    var transcripts: [RecordingID: Transcript] = [:]
    private var searchResult = SearchResult(hits: [])
    var failure: LibraryError?
    var unreadable = 0
    /// Storage the library counts and no entry names.
    var extraBytes: Int64 = 0
    /// Recently Deleted entries that cannot be read, one by one.
    var unreadableEntries: [UnreadableDeletedEntry] = []
    /// Everything else "Needs attention" says about the library.
    var found = LibraryAttention()
    var saveStates: [CaptureSessionID: CaptureSaveState] = [:]
    private var sessions: [CaptureSessionID: RecordingID] = [:]
    var removalFailure: LibraryError?
    /// Set: a delete and a restore happen, and then this is thrown.
    var doubt: LibraryError?
    /// Only the purge fails.
    var purgeFailure: LibraryError?
    var log: CallLog?
    /// What is hand-made on the transcripts.
    var handwork: [RecordingID: TranscriptHandwork] = [:]
    var handworkFailure: LibraryError?
    var versions: [TranscriptVersion] = []
    var versionsFailure: LibraryError?
    var versionTranscripts: [TranscriptVersionID: Transcript] = [:]
    var versionDeletionFailure: LibraryError?
    private(set) var calls: [String] = []
    private(set) var purges = 0
    /// How often the whole list was read.
    private(set) var listReads = 0
    /// Every separate question about what is in Recently Deleted.
    private(set) var deletedReads = 0
    /// Only the figure for the storage cannot be found out.
    var byteCountFailure: LibraryError?
    private var listeners: [AsyncStream<LibraryChange>.Continuation] = []

    init(_ items: [Recording] = []) { self.items = items }

    func set(items: [Recording]) { self.items = items }
    func set(entries: [DeletedRecording]) { self.entries = entries }
    func set(unreadable: Int) { self.unreadable = unreadable }
    func set(byteCountFailure: LibraryError?) { self.byteCountFailure = byteCountFailure }
    func set(extraBytes: Int64) { self.extraBytes = extraBytes }
    func set(unreadableEntries: [UnreadableDeletedEntry]) { self.unreadableEntries = unreadableEntries }
    func set(found: LibraryAttention) { self.found = found }
    func set(_ state: CaptureSaveState, for capture: CaptureSessionID) { saveStates[capture] = state }
    func set(removalFailure: LibraryError?) { self.removalFailure = removalFailure }
    func set(doubt: LibraryError?) { self.doubt = doubt }
    func set(purgeFailure: LibraryError?) { self.purgeFailure = purgeFailure }
    func set(log: CallLog) { self.log = log }
    func set(hits: [SearchHit], leavesOut: Bool = false) { searchResult = SearchResult(hits: hits, leavesOut: leavesOut) }
    func set(failure: LibraryError?) { self.failure = failure }
    func set(_ transcript: Transcript, for id: RecordingID) { transcripts[id] = transcript }
    func set(_ handwork: TranscriptHandwork?, for id: RecordingID) { self.handwork[id] = handwork }
    func set(handworkFailure: LibraryError?) { self.handworkFailure = handworkFailure }
    func set(versions: [TranscriptVersion]) { self.versions = versions }
    func set(versionsFailure: LibraryError?) { self.versionsFailure = versionsFailure }
    func set(_ transcript: Transcript, for version: TranscriptVersionID) { versionTranscripts[version] = transcript }
    func set(versionDeletionFailure: LibraryError?) { self.versionDeletionFailure = versionDeletionFailure }
    func send(_ change: LibraryChange) { listeners.forEach { $0.yield(change) } }
    private func check() throws { if let failure { throw failure } }

    func attention() -> LibraryAttention {
        var answer = found
        if !unreadableEntries.isEmpty { answer.items.append(.unreadableDeletedRecordings(unreadableEntries)) }
        return answer
    }
    func unreadableRecentlyDeleted() throws -> [UnreadableDeletedEntry] { deletedReads += 1; try check(); return unreadableEntries }
    func removeUnreadableDeleted(_ id: DeletedRecordingID) throws {
        calls.append("remove anyway \(id)")
        if let removalFailure { throw removalFailure }
        guard unreadableEntries.contains(where: { $0.id == id }) else { throw LibraryError.notInRecentlyDeleted(id) }
        unreadableEntries.removeAll { $0.id == id }
        send(.recentlyDeletedChanged)
    }
    func recordingID(forCapture sessionID: CaptureSessionID) -> CaptureSaveState { saveStates[sessionID] ?? .notSaved }
    func forgetUnfinishedCommit(of sessionID: CaptureSessionID) {}
    private var listHold: AsyncStream<CheckedContinuation<Void, Never>>.Continuation?
    private var recordingHold: AsyncStream<CheckedContinuation<Void, Never>>.Continuation?
    /// Like `holdNextTranscript`, for the whole list; a failure is held back too.
    func holdNextList() -> AsyncStream<CheckedContinuation<Void, Never>> {
        let (stream, continuation) = AsyncStream.makeStream(of: CheckedContinuation<Void, Never>.self)
        listHold = continuation
        return stream
    }
    func holdNextRecording() -> AsyncStream<CheckedContinuation<Void, Never>> {
        let (stream, continuation) = AsyncStream.makeStream(of: CheckedContinuation<Void, Never>.self)
        recordingHold = continuation
        return stream
    }
    func recordings() async throws -> [Recording] {
        listReads += 1
        let answer = Result { () throws -> [Recording] in try check(); return items }
        if let hold = listHold {
            listHold = nil
            await withCheckedContinuation { _ = hold.yield($0) }
        }
        return try answer.get()
    }
    /// Every recording asked for by itself, in order.
    private(set) var readOne: [RecordingID] = []
    func recording(_ id: RecordingID) async throws -> Recording? {
        readOne.append(id)
        try check()
        let answer = items.first { $0.id == id }
        if let hold = recordingHold {
            recordingHold = nil
            await withCheckedContinuation { _ = hold.yield($0) }
        }
        return answer
    }
    private(set) var transcriptReads = 0
    func set(savedFrom session: CaptureSessionID, _ id: RecordingID) { sessions[session] = id }
    func recording(savedFrom sessionID: CaptureSessionID) throws -> Recording? {
        try check()
        return items.first { $0.id == sessions[sessionID] }
    }
    func changes() -> AsyncStream<LibraryChange> {
        let (stream, continuation) = AsyncStream.makeStream(of: LibraryChange.self)
        continuation.yield(.reloaded)
        listeners.append(continuation)
        return stream
    }
    func rename(_ id: RecordingID, to title: String) throws {
        calls.append("rename \(id) \(title)")
        try check()
        if let index = items.firstIndex(where: { $0.id == id }) { items[index].title = title }
        send(.updated(id))
    }
    func delete(_ id: RecordingID) async throws {
        calls.append("delete \(id)")
        await log?.add("library delete \(id)")
        try check()
        guard let index = items.firstIndex(where: { $0.id == id }) else { throw LibraryError.notFound(id) }
        var entry = deletedSample(id.rawValue)
        entry.recording = items.remove(at: index)
        entries.insert(entry, at: 0)
        send(.deleted(id))
        send(.recentlyDeletedChanged)
        if let doubt { throw doubt }
    }
    func recentlyDeleted() throws -> [DeletedRecording] { deletedReads += 1; try check(); return entries }
    private func take(_ id: DeletedRecordingID) throws -> DeletedRecording {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { throw LibraryError.notInRecentlyDeleted(id) }
        return entries.remove(at: index)
    }
    func restore(_ id: DeletedRecordingID) async throws -> RecordingID {
        calls.append("restore \(id)")
        await log?.add("library restore \(id)")
        try check()
        let recording = try take(id).recording
        items.append(recording)
        send(.added(recording.id))
        send(.recentlyDeletedChanged)
        if let doubt { throw doubt }
        return recording.id
    }
    func deletePermanently(_ id: DeletedRecordingID) throws {
        calls.append("delete now \(id)")
        try check()
        _ = try take(id)
        send(.recentlyDeletedChanged)
    }
    func deletePermanently(_ ids: [DeletedRecordingID]) throws {
        calls.append("delete all \(ids.map(\.rawValue).joined(separator: " "))")
        try check()
        entries.removeAll { ids.contains($0.id) }
        send(.recentlyDeletedChanged)
    }
    func purgeExpiredRecentlyDeleted() throws -> Int {
        purges += 1
        if let purgeFailure { throw purgeFailure }
        let due = entries.filter(\.isDue).count
        guard due > 0 else { return 0 }
        entries.removeAll(where: \.isDue)
        send(.recentlyDeletedChanged)
        return due
    }
    func recentlyDeletedUnreadableCount() throws -> Int { deletedReads += 1; try check(); return max(unreadable, unreadableEntries.count) }
    func recentlyDeletedByteCount() throws -> Int64 {
        deletedReads += 1
        try check()
        if let byteCountFailure { throw byteCountFailure }
        return entries.reduce(0) { $0 + $1.byteCount } + extraBytes
    }
    /// One look. Entries that are only counted get a name here.
    func recentlyDeletedSummary() throws -> RecentlyDeletedSummary {
        deletedReads += 1
        try check()
        let unnamed = max(0, unreadable - unreadableEntries.count)
        return RecentlyDeletedSummary(
            entries: entries,
            unreadable: unreadableEntries + (0..<unnamed).map { UnreadableDeletedEntry(id: DeletedRecordingID("unreadable-\($0)")) },
            byteCount: byteCountFailure == nil ? entries.reduce(0) { $0 + $1.byteCount } + extraBytes : nil
        )
    }
    var tagFailure: LibraryError?
    func set(tagFailure: LibraryError?) { self.tagFailure = tagFailure }
    func setTag(_ tag: String?, for id: RecordingID) throws {
        calls.append("tag \(id) \(tag ?? "none")")
        if let tagFailure { throw tagFailure }
        if let index = items.firstIndex(where: { $0.id == id }) { items[index].tag = tag }
        send(.updated(id))
    }
    /// The file every recording plays from. None: the audio is missing.
    var audio: URL?
    func set(audio: URL) { self.audio = audio }
    func audioURL(for id: RecordingID) throws -> URL {
        guard let audio else { throw LibraryError.audioMissing(id) }
        return audio
    }
    private var transcriptHold: AsyncStream<CheckedContinuation<Void, Never>>.Continuation?
    /// The next question about a transcript says what is true when it is asked, and is
    /// answered when the test resumes what arrives here.
    func holdNextTranscript() -> AsyncStream<CheckedContinuation<Void, Never>> {
        let (stream, continuation) = AsyncStream.makeStream(of: CheckedContinuation<Void, Never>.self)
        transcriptHold = continuation
        return stream
    }
    func transcript(for id: RecordingID) async -> Transcript? {
        transcriptReads += 1
        let answer = transcripts[id]
        if let hold = transcriptHold {
            transcriptHold = nil
            await withCheckedContinuation { _ = hold.yield($0) }
        }
        return answer
    }
    func saveTranscript(_ transcript: Transcript, for id: RecordingID) {}
    func markTranscriptionPending(_ id: RecordingID, request: TranscriptionRequest) throws { calls.append("pending \(id) \(request.engine)"); try check() }
    func markTranscriptionFailed(_ id: RecordingID, code: String, message: String?) { calls.append("failed \(id) \(code)") }
    func search(_ query: String) throws -> SearchResult { calls.append("search \(query)"); try check(); return searchResult }
    func exportTranscript(_ id: RecordingID, as format: TranscriptExportFormat) throws -> URL { throw LibraryError.notFound(id) }
    func commit(_ capture: FinishedCapture) throws -> RecordingID { throw LibraryError.writeFailed("double") }

    func transcriptHandwork(for id: RecordingID) throws -> TranscriptHandwork? {
        if let handworkFailure { throw handworkFailure }
        return handwork[id]
    }
    func transcriptVersions(for id: RecordingID) throws -> [TranscriptVersion] {
        if let versionsFailure { throw versionsFailure }
        return versions
    }
    func transcript(for id: RecordingID, version: TranscriptVersionID) throws -> Transcript {
        guard let transcript = versionTranscripts[version] else { throw LibraryError.versionNotFound(id, version) }
        return transcript
    }
    func exportTranscript(_ id: RecordingID, version: TranscriptVersionID, as format: TranscriptExportFormat) throws -> URL {
        calls.append("export \(id) \(version) \(format.fileExtension)")
        guard versionTranscripts[version] != nil else { throw LibraryError.versionNotFound(id, version) }
        return URL(filePath: "/exports/\(version).\(format.fileExtension)")
    }
    /// Happens while the text is read.
    var whileReading: (@Sendable () async -> Void)?
    func set(whileReading: (@Sendable () async -> Void)?) { self.whileReading = whileReading }
    func plainTranscript(_ id: RecordingID, version: TranscriptVersionID?) async throws -> String {
        try check()
        await whileReading?()
        return "Words of \(id) \(version?.rawValue ?? "current")"
    }
    func deleteTranscriptVersion(_ version: TranscriptVersionID, for id: RecordingID) throws {
        calls.append("delete version \(id) \(version)")
        if let versionDeletionFailure { throw versionDeletionFailure }
        guard versions.contains(where: { $0.id == version }) else { throw LibraryError.versionNotFound(id, version) }
        versions.removeAll { $0.id == version }
        send(.updated(id))
    }
}

actor TranscriptionDouble: TranscriptionService {
    var states: [RecordingID: TranscriptionJobState] = [:]
    var descriptors: [EngineDescriptor] = []
    var availabilities: [EngineID: EngineAvailability] = [:]
    var failure: TranscriptionError?
    var log: CallLog?
    /// Every separate question about jobs.
    private(set) var stateReads = 0
    private var holdsStates = false
    private var held: CheckedContinuation<Void, Never>?
    private(set) var resumes = 0
    private(set) var requests: [TranscriptionRequest] = []
    private(set) var calls: [String] = []
    private var listeners: [AsyncStream<TranscriptionJobUpdate>.Continuation] = []

    func set(_ state: TranscriptionJobState, for id: RecordingID) {
        states[id] = state
        listeners.forEach { $0.yield(TranscriptionJobUpdate(recordingID: id, engine: .parakeetV3, state: state)) }
    }
    private var detail: String?
    func set(failureDetail: String?) { detail = failureDetail }
    func failureDetail(for id: RecordingID) -> String? { detail }
    func set(log: CallLog) { self.log = log }
    func set(failure: TranscriptionError?) { self.failure = failure }
    func set(engines: [(EngineDescriptor, EngineAvailability)]) {
        descriptors = engines.map(\.0)
        availabilities = Dictionary(uniqueKeysWithValues: engines.map { ($0.0.id, $0.1) })
    }

    private var heldQuestions: Set<EngineID?> = []
    private var questions: [EngineID?: CheckedContinuation<Void, Never>] = [:]
    /// The next question about this engine, `nil`: about which there are, is answered only
    /// after `answer(_:)`.
    func hold(_ engine: EngineID?) { heldQuestions.insert(engine) }
    func isAsked(_ engine: EngineID?) -> Bool { questions[engine] != nil }
    func answer(_ engine: EngineID?) { questions.removeValue(forKey: engine)?.resume() }
    private func wait(_ engine: EngineID?) async {
        guard heldQuestions.remove(engine) != nil else { return }
        await withCheckedContinuation { questions[engine] = $0 }
    }
    func set(_ availability: EngineAvailability, of engine: EngineID) { availabilities[engine] = availability }

    func engines() async -> [EngineDescriptor] {
        await wait(nil)
        return descriptors
    }
    func availability(of engine: EngineID, language: String?) async -> EngineAvailability {
        await wait(engine)
        return availabilities[engine] ?? .ready
    }
    func enqueue(_ id: RecordingID, request: TranscriptionRequest) throws(TranscriptionError) {
        calls.append("enqueue \(id) \(request.engine)")
        requests.append(request)
        if let failure { throw failure }
    }
    func cancel(_ id: RecordingID) async { calls.append("cancel \(id)"); await log?.add("queue cancel \(id)") }
    func dropJobIfDeleted(_ id: RecordingID) async { calls.append("drop \(id)"); await log?.add("queue drop \(id)") }
    func resumePending() async { resumes += 1; await log?.add("queue resume") }
    func setAppActive(_ active: Bool) {}
    func jobState(for id: RecordingID) async -> TranscriptionJobState? {
        stateReads += 1
        let answer = states[id]
        await holdAnswer()
        return answer
    }
    func jobStates() async -> [RecordingID: TranscriptionJobState] {
        stateReads += 1
        let answer = states
        await holdAnswer()
        return answer
    }
    private func holdAnswer() async {
        guard holdsStates else { return }
        holdsStates = false
        await withCheckedContinuation { held = $0 }
    }
    /// The next answer about jobs says what is true when it is asked, and arrives late.
    func holdStates() { holdsStates = true }
    var isHolding: Bool { held != nil }
    func releaseStates() { held?.resume(); held = nil }
    func jobUpdates() -> AsyncStream<TranscriptionJobUpdate> {
        let (stream, continuation) = AsyncStream.makeStream(of: TranscriptionJobUpdate.self)
        listeners.append(continuation)
        return stream
    }
}

/// Models that are not set up. It counts the streams whose first state the reader is done with:
/// it then asks for the next one, which ends the stream.
actor FirstStateStore: ModelSetupService {
    private(set) var dealtWith = 0
    func models() async -> [ModelDescriptor] { [] }
    func state(of model: ModelID) async -> ModelSetupState { .notInstalled }
    func stateStream(of model: ModelID) async -> AsyncStream<ModelSetupState> {
        let isSent = Mutex(false)
        return AsyncStream<ModelSetupState>(unfolding: { () -> ModelSetupState? in
            let isFirst = isSent.withLock { sent -> Bool in
                defer { sent = true }
                return !sent
            }
            if isFirst { return .notInstalled }
            await self.done()
            return nil
        })
    }
    private func done() { dealtWith += 1 }
    func install(_ model: ModelID) async throws(ModelSetupError) { throw .unknownModel(model) }
    func cancel(_ model: ModelID) async {}
    func remove(_ model: ModelID) async throws(ModelSetupError) {}
    func installedLocation(of model: ModelID) async -> URL? { nil }
}

actor RecorderDouble: Recorder {
    private var current = RecorderStatus.idle
    private var listeners: [AsyncStream<RecorderStatus>.Continuation] = []
    private var holdsStatus = false
    private var askers: [CheckedContinuation<Void, Never>] = []
    /// How many wait for an answer that is being held back.
    var waiting: Int { askers.count }

    init(phase: RecorderPhase = .idle) { current.phase = phase }

    func set(_ phase: RecorderPhase) {
        current.phase = phase
        listeners.forEach { $0.yield(current) }
    }
    /// Answers to `status()` are held back. They say what was true when it was asked.
    func holdStatus() { holdsStatus = true }
    func releaseStatus() {
        holdsStatus = false
        askers.forEach { $0.resume() }
        askers = []
    }
    func status() async -> RecorderStatus {
        let answer = current
        if holdsStatus { await withCheckedContinuation { askers.append($0) } }
        return answer
    }
    func statusStream() -> AsyncStream<RecorderStatus> {
        let (stream, continuation) = AsyncStream.makeStream(of: RecorderStatus.self)
        continuation.yield(current)
        listeners.append(continuation)
        return stream
    }
    func levelStream() -> AsyncStream<AudioLevel> { AsyncStream { $0.finish() } }
    func eventStream() -> AsyncStream<RecorderEvent> { AsyncStream { $0.finish() } }
    func start(_ options: RecordingOptions) throws(RecorderError) -> CaptureSessionID { throw .startFailed("double") }
    func pause() throws(RecorderError) {}
    func resume() throws(RecorderError) {}
    func addMarker() {}
    func markIfRecording() -> MarkResult { .notMarked(current.phase) }
    func stop() throws(RecorderError) -> StoppedRecording { throw .invalidState(.idle) }
    func discard() throws(RecorderError) {}
    func recoverableCaptures() -> [RecoverableCapture] { [] }
    func recover(_ id: CaptureSessionID) throws(RecorderError) -> StoppedRecording { throw .invalidState(.idle) }
    func discardRecoverable(_ id: CaptureSessionID) throws(RecorderError) {}
    func keptCaptures() -> KeptCaptures { KeptCaptures() }
    func exportRawAudio(of id: CaptureSessionID, to directory: URL) throws(RawAudioExportError) -> RawAudioExport { throw .notFound }
}

// MARK: - Player

/// Audio whose samples are their own frame numbers (up to `Int16.max`), handed
/// out in pieces no larger than `piece`.
struct CountingDecoder: AudioFileDecoding {
    var frameCount: Int64
    var piece = 64
    var failsAt: Int64?

    func openReader(for url: URL) -> any AudioFileReader { Reader(self) }

    final class Reader: AudioFileReader {
        let format = PCMFormat(sampleRate: 1000, channels: 1)
        let frameCount: Int64
        private let source: CountingDecoder
        private var position: Int64 = 0

        init(_ source: CountingDecoder) {
            self.source = source
            frameCount = source.frameCount
        }
        func seek(toFrame frame: Int64) { position = frame }
        func read(maxFrames: Int) throws -> [Int16] {
            if let failsAt = source.failsAt, position >= failsAt { throw PlaybackFailure.unreadable("broken") }
            let count = min(Int64(min(maxFrames, source.piece)), frameCount - position)
            guard count > 0 else { return [] }
            defer { position += count }
            return (position..<position + count).map { Int16($0) }
        }
        func close() {}
    }
}

/// Stands in for the sound card: the test decides how far it has played.
final class OutputDouble: PlaybackOutput, @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [(samples: [Int16], played: @Sendable () -> Void)] = []
    private var clock: Int64 = 0
    private var _isRunning = false
    private var _rate = 1.0
    private var hardwareChange: (@Sendable () -> Void)?

    var isRunning: Bool { lock.withLock { _isRunning } }
    var rate: Double { lock.withLock { _rate } }
    var queuedSamples: [Int16] { lock.withLock { queue.flatMap(\.samples) } }

    /// Plays the next buffers.
    func play(buffers: Int = 1) {
        let done = lock.withLock {
            let done = queue.prefix(buffers)
            queue.removeFirst(done.count)
            clock += Int64(done.reduce(0) { $0 + $1.samples.count })
            return done
        }
        done.forEach { $0.played() }
    }
    /// The clock runs with nothing to play.
    func idle(frames: Int64) { lock.withLock { clock += frames } }

    func prepare(_ format: PCMFormat) {}
    func schedule(_ samples: [Int16], played: @escaping @Sendable () -> Void) { lock.withLock { queue.append((samples, played)) } }
    func start() { lock.withLock { _isRunning = true } }
    func reset() {
        let dropped = lock.withLock {
            defer { queue = []; clock = 0 }
            return queue
        }
        // Like the real node: dropped buffers report back too.
        dropped.forEach { $0.played() }
    }
    func stop() { reset(); lock.withLock { _isRunning = false } }
    var playedFrames: Int64? { lock.withLock { clock } }
    func setRate(_ rate: Double) { lock.withLock { _rate = rate } }
    func onHardwareChange(_ handler: @escaping @Sendable () -> Void) { lock.withLock { hardwareChange = handler } }
    /// Another output device: the system has stopped this one.
    func changeHardware() { lock.withLock { _isRunning = false; return hardwareChange }?() }
}

final class SessionDouble: PlaybackSession, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [String] = []
    private var refusal: (any Error)?
    private var isHeld = false
    var calls: [String] { lock.withLock { _calls } }
    var isHeldByRecording: Bool { lock.withLock { isHeld } }
    /// As while the microphone of a recording still has the session.
    func hold(_ isHeld: Bool) { lock.withLock { self.isHeld = isHeld } }
    func refuse(_ error: any Error) { lock.withLock { refusal = error } }
    func activate() throws {
        try lock.withLock {
            _calls.append("activate")
            if isHeld { throw PlaybackFailure.recordingInProgress }
            if let refusal { throw refusal }
        }
    }
    func deactivate() { lock.withLock { _calls.append("deactivate") } }
    func events() -> AsyncStream<PlaybackSessionEvent> { AsyncStream { _ in } }
}
