import AVCapture
import AVCore
import AVEncoding
import AVLibrary
import Foundation
import Testing
@testable import AvaNevis

/// A recorder that does what the test says and remembers what it was asked.
actor ScriptedRecorder: Recorder {
    nonisolated let statuses = Broadcaster<RecorderStatus>()
    nonisolated let levels = LevelFeed()
    nonisolated let events = Broadcaster<RecorderEvent>()
    private var current = RecorderStatus.idle
    private(set) var calls: [String] = []
    private(set) var startOptions: [RecordingOptions] = []
    private var captures: [KeptCapture] = []
    private var settled: [SettledCapture] = []
    private var exportResult: Result<RawAudioExport, RawAudioExportError> = .failure(.noReadableAudio)
    private(set) var exportFolders: [URL] = []
    private(set) var statusStreams = 0
    private(set) var eventStreams = 0
    /// Somebody listens to the status and the events: nothing that is sent now gets lost.
    var isFollowed: Bool { statusStreams > 0 && eventStreams > 0 }

    private var startError: RecorderError?
    private var stopResult: Result<StoppedRecording, RecorderError> =
        .success(StoppedRecording(recordingID: RecordingID("20261225_120000"), duration: 65, endReason: .stopped))
    private var commandError: RecorderError?
    private var recoverResult: Result<StoppedRecording, RecorderError> = .failure(.noAudio)
    private var markersAreKept = true
    private var holdsStart = false
    private var holdsRecentLevels = false
    private var holdsStop = false
    private var holdsWork = false
    private var held: CheckedContinuation<Void, Never>?

    func fail(start error: RecorderError) { startError = error }
    /// Another window's recording is open, and a start of this one is refused.
    func isTaken(by session: CaptureSessionID) { taken = session }
    private var taken: CaptureSessionID?
    func fail(commands error: RecorderError?) { commandError = error }
    func answer(stop result: Result<StoppedRecording, RecorderError>) { stopResult = result }
    func answer(recover result: Result<StoppedRecording, RecorderError>) { recoverResult = result }
    func leave(_ captures: [KeptCapture]) { self.captures = captures }
    func leave(_ captures: [RecoverableCapture]) { self.captures = captures.map { KeptCapture($0) } }
    /// The capture is gone, and the recorder says why unless `outcome` is `nil`.
    func settle(_ id: CaptureSessionID, _ outcome: SettledCapture.Outcome?) {
        captures.removeAll { $0.id == id }
        if let outcome { settled.append(SettledCapture(id: id, outcome: outcome)) }
    }
    func answer(export result: Result<RawAudioExport, RawAudioExportError>) { exportResult = result }
    /// Recover, export and discard wait for `release()`.
    func holdWork() { holdsWork = true }
    var isHolding: Bool { held != nil }
    private func waitIfHeld() async {
        guard holdsWork else { return }
        holdsWork = false
        await withCheckedContinuation { held = $0 }
    }
    func holdStart() { holdsStart = true }
    /// The next question about the recent levels waits for `release()`.
    func holdRecentLevels() { holdsRecentLevels = true }
    func holdStop() { holdsStop = true }
    func losesMarkers() { markersAreKept = false }
    private var markOfAnother: TimeInterval?
    func isAlsoMarkedByAnother(at position: TimeInterval) { markOfAnother = position }
    func release() { held?.resume(); held = nil }

    private var afterMark: RecorderStatus?
    /// Something else happened to the recording, and nobody has been told yet.
    func become(_ status: RecorderStatus, afterMark: Bool = false) {
        if afterMark { self.afterMark = status } else { current = status }
    }

    func set(_ status: RecorderStatus) {
        current = status
        statuses.send(status)
    }

    func status() -> RecorderStatus { current }
    func statusStream() -> AsyncStream<RecorderStatus> {
        statusStreams += 1
        return statuses.stream(initial: current)
    }
    func levelStream() -> AsyncStream<AudioLevel> { levels.follow().stream }
    func recentLevels() async -> RecentAudioLevels {
        if holdsRecentLevels {
            holdsRecentLevels = false
            await withCheckedContinuation { held = $0 }
        }
        return levels.recent()
    }
    func followLevels() -> (recent: RecentAudioLevels, stream: AsyncStream<AudioLevel>) { levels.follow() }
    func eventStream() -> AsyncStream<RecorderEvent> {
        eventStreams += 1
        return events.stream()
    }

    /// As the real recorder: only an open recording takes a tag, not one being saved.
    private var takesTags = true
    func refusesTags() { takesTags = false }

    private var tagFailure: FailureReason?
    func failsTags(_ reason: FailureReason) { tagFailure = reason }

    func setTag(_ tag: String?, for session: CaptureSessionID) -> TagChange {
        calls.append("tag \(tag ?? "none")")
        guard takesTags, current.sessionID == session, [.starting, .recording, .paused, .interrupted].contains(current.phase)
        else { return .notOpen }
        if let tagFailure { return .notWritten(tagFailure) }
        current.tag = tag
        set(current)
        return .changed
    }

    func start(_ options: RecordingOptions) async throws(RecorderError) -> CaptureSessionID {
        calls.append("start")
        startOptions.append(options)
        if holdsStart {
            set(RecorderStatus(phase: .starting))
            await withCheckedContinuation { held = $0 }
        }
        if let taken {
            set(RecorderStatus(phase: .recording, sessionID: taken, audioArriving: true))
            throw .invalidState(.recording)
        }
        if let startError {
            set(.idle)
            throw startError
        }
        let id = CaptureSessionID()
        takesTags = true
        var recording = RecorderStatus(phase: .recording, sessionID: id, audioArriving: true, audioOnly: options.audioOnly)
        recording.tag = options.tag
        set(recording)
        return id
    }

    func pause() async throws(RecorderError) {
        calls.append("pause")
        if let commandError { throw commandError }
        current.phase = .paused
        current.audioArriving = false
        set(current)
    }

    func resume() async throws(RecorderError) {
        calls.append("resume")
        if let commandError { throw commandError }
        current.phase = .recording
        current.audioArriving = true
        set(current)
    }

    func addMarker() {
        calls.append("mark")
        if markersAreKept { current.markers.append(12) }
        set(current)
    }

    func markIfRecording() -> MarkResult {
        guard current.phase == .recording else { return .notMarked(current.phase) }
        addMarker()
        guard let position = current.markers.last else { return .notMarked(current.phase) }
        // A Shortcut marks right after it, before anybody else asks.
        if let next = markOfAnother {
            current.markers.append(next)
            set(current)
        }
        if let afterMark { current = afterMark }
        return .marked(position)
    }

    func stop() async throws(RecorderError) -> StoppedRecording {
        calls.append("stop")
        takesTags = false
        if holdsStop { await withCheckedContinuation { held = $0 } }
        set(.idle)
        return try stopResult.get()
    }

    func discard() async throws(RecorderError) {
        calls.append("discard")
        if let commandError { throw commandError }
        guard current.phase != .idle else { throw .invalidState(.idle) }
        set(.idle)
    }

    func recoverableCaptures() -> [RecoverableCapture] {
        captures.filter { $0.condition == .cutOff || $0.condition == .saveFailed }.map {
            RecoverableCapture(id: $0.id, startedAt: $0.startedAt ?? .now, recoverableDuration: $0.audioDuration ?? 0, audioOnly: $0.audioOnly ?? false)
        }
    }
    func keptCaptures() -> KeptCaptures { KeptCaptures(captures: captures, settled: settled, isComplete: canList) }
    var canList = true
    func set(canList: Bool) { self.canList = canList }
    func exportRawAudio(of id: CaptureSessionID, to directory: URL) async throws(RawAudioExportError) -> RawAudioExport {
        calls.append("export")
        exportFolders.append(directory)
        await waitIfHeld()
        var export = try exportResult.get()
        export.file = directory.appending(path: "raw.wav")
        do { try Data([1]).write(to: export.file) } catch { throw .failed("\(error)") }
        return export
    }

    func recover(_ id: CaptureSessionID) async throws(RecorderError) -> StoppedRecording {
        calls.append("recover")
        await waitIfHeld()
        let result = try recoverResult.get()
        settle(id, .saved(result.recordingID))
        return result
    }

    func discardRecoverable(_ id: CaptureSessionID) async throws(RecorderError) {
        calls.append("discardRecoverable")
        await waitIfHeld()
        if let commandError { throw commandError }
        settle(id, .discarded)
    }
}

extension KeptCapture {
    /// The facts the recorder gives for a capture it offers.
    init(_ capture: RecoverableCapture) {
        self.init(id: capture.id, condition: .cutOff, startedAt: capture.startedAt, audioDuration: capture.recoverableDuration,
                  byteCount: 1_000, audioOnly: capture.audioOnly, canRecover: true, canExportRawAudio: true,
                  location: "captures/\(capture.id.rawValue).capture")
    }
}

actor RecordingQueue: TranscriptionService {
    private(set) var enqueued: [RecordingID] = []
    private(set) var requests: [TranscriptionRequest] = []
    /// Of what was handed over.
    private(set) var origins: [WorkOrigin] = []
    private var error: TranscriptionError?
    private var available = EngineAvailability.ready
    nonisolated let updates = Broadcaster<TranscriptionJobUpdate>()
    private var state = TranscriptionJobState.waiting(.queued)

    func set(_ state: TranscriptionJobState) { self.state = state }
    func fail(_ error: TranscriptionError) { self.error = error }
    func set(_ availability: EngineAvailability) { available = availability }
    /// What the queue knows to be the newest request, when it is not the one it is given.
    private var newest: TranscriptionRequest?
    func set(newest: TranscriptionRequest?) { self.newest = newest }
    func enqueuePending(_ id: RecordingID, request: TranscriptionRequest?, origin: WorkOrigin) async throws(TranscriptionError) -> TranscriptionRequest? {
        origins.append(origin)
        let request = newest ?? request
        if let request, request.engine != .unassigned { try await enqueue(id, request: request) }
        return request
    }

    private var isSilent = false
    private var asking: [CheckedContinuation<Void, Never>] = []
    /// Questions about the engines get no answer until `speak()`.
    func fallSilent() { isSilent = true }
    func speak() {
        isSilent = false
        asking.forEach { $0.resume() }
        asking = []
    }

    func engines() async -> [EngineDescriptor] {
        if isSilent { await withCheckedContinuation { asking.append($0) } }
        return [EngineDescriptor(id: .parakeetV3, name: "Parakeet v3", summary: "", languages: [], requiredModel: nil)]
    }
    func availability(of engine: EngineID, language: String?) -> EngineAvailability { available }
    func enqueue(_ id: RecordingID, request: TranscriptionRequest) async throws(TranscriptionError) {
        if let error { throw error }
        enqueued.append(id)
        requests.append(request)
    }
    func cancel(_ id: RecordingID) {}
    func dropJobIfDeleted(_ id: RecordingID) {}
    func resumePending() {}
    func setAppActive(_ active: Bool) {}
    func jobState(for id: RecordingID) -> TranscriptionJobState? { state }
    func jobStates() -> [RecordingID: TranscriptionJobState] { [:] }
    func jobUpdates() -> AsyncStream<TranscriptionJobUpdate> { updates.stream() }
}

struct UnusedModels: ModelSetupService {
    func models() async -> [ModelDescriptor] { [] }
    func state(of model: ModelID) async -> ModelSetupState { .notInstalled }
    func stateStream(of model: ModelID) async -> AsyncStream<ModelSetupState> { AsyncStream { $0.finish() } }
    func install(_ model: ModelID) async throws(ModelSetupError) {}
    func cancel(_ model: ModelID) async {}
    func remove(_ model: ModelID) async throws(ModelSetupError) {}
    func installedLocation(of model: ModelID) async -> URL? { nil }
}

/// Stands for the system's microphone permission.
@MainActor
final class PermissionDouble {
    var permission: RecordEnvironment.Permission
    var answer = true
    var asked = 0
    init(_ permission: RecordEnvironment.Permission) { self.permission = permission }
}

/// What the Record screen does with the levels while it can be seen.
@MainActor
final class LevelScreen {
    private let task: Task<Void, Never>
    init(_ model: RecordModel) { task = Task { await model.followLevels() } }
    func leave() async {
        task.cancel()
        await task.value
    }
    isolated deinit { task.cancel() }
}

/// A model on a scripted recorder and a real library in a temporary directory.
@MainActor
struct RecordBench {
    let recorder = ScriptedRecorder()
    let queue = RecordingQueue()
    let permission: PermissionDouble
    let liveActivities: LiveActivitiesDouble
    let preferences: AppPreferences
    let services: AppServices
    let model: RecordModel
    let spoken: Spoken

    final class Spoken { var texts: [String] = [] }

    /// Removes what the bench itself put on disk when the bench is gone.
    private final class Leftovers {
        let suite = "RecordTests-\(UUID().uuidString)"
        let folder: AppDirectories?
        init(folder: AppDirectories?) { self.folder = folder }
        deinit {
            folder?.remove()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
    }
    private let leftovers: Leftovers

    init(
        permission: RecordEnvironment.Permission = .granted,
        reminderSeen: Bool = true,
        engine: EngineID? = nil,
        audioOnly: Bool = false,
        recorder other: (any Recorder)? = nil,
        directories given: AppDirectories? = nil,
        library: (any RecordingLibrary)? = nil,
        liveActivitiesEnabled: Bool? = true
    ) {
        let directories = given ?? .temporary()
        leftovers = Leftovers(folder: given == nil ? directories : nil)
        let permission = PermissionDouble(permission)
        self.permission = permission
        let liveActivities = LiveActivitiesDouble(liveActivitiesEnabled)
        self.liveActivities = liveActivities
        preferences = AppPreferences(defaults: UserDefaults(suiteName: leftovers.suite)!)
        preferences.recordingReminderSeen = reminderSeen
        if let engine { preferences.keep(engine: engine) }
        preferences.recordAudioOnly = audioOnly
        services = AppServices(
            recorder: other ?? recorder, library: library ?? FileRecordingLibrary(directories: directories),
            transcription: queue, models: UnusedModels(), audioDecoder: AudioFileDecoder(), directories: directories
        )
        let spoken = Spoken()
        self.spoken = spoken
        model = RecordModel(
            services: services, preferences: preferences,
            system: RecordEnvironment(
                microphonePermission: { permission.permission },
                requestMicrophone: {
                    permission.asked += 1
                    permission.permission = permission.answer ? .granted : .denied
                    return permission.answer
                },
                expectedInput: { nil },
                storage: { _ in nil },
                canAskForNotifications: { false },
                requestNotifications: { false },
                liveActivitiesEnabled: { liveActivities.isEnabled },
                liveActivityChanges: { liveActivities.changes.stream() }
            ),
            device: "iPhone",
            markDuration: .milliseconds(50),
            announce: { spoken.texts.append($0) }
        )
    }

    /// Subscribes the model and waits until it listens.
    func follow() async {
        await model.activate()
        _ = await eventually { await recorder.isFollowed }
    }

    /// The waveform comes into view and follows the levels until it leaves again.
    func showLevels() async -> LevelScreen {
        let screen = LevelScreen(model)
        #expect(await eventually { model.levelsDrawn != nil })
        return screen
    }

    /// A model that is subscribed, with a running recording.
    static func recording(engine: EngineID? = nil, audioOnly: Bool = false) async -> RecordBench {
        let bench = RecordBench(engine: engine, audioOnly: audioOnly)
        await bench.follow()
        await bench.model.startTapped()
        return bench
    }

    /// The folder of a capture that is not settled yet.
    func leaveCapture(_ id: CaptureSessionID) throws {
        try FileManager.default.createDirectory(
            at: services.directories.captures.appendingPathComponent("\(id.rawValue).capture"), withIntermediateDirectories: true
        )
    }

    var saved: RecordNotice.Saved? {
        if case .saved(let saved) = model.notice { saved } else { nil }
    }

    var problem: RecordNotice.Problem? {
        if case .problem(let problem) = model.notice { problem } else { nil }
    }
}

/// The switch for Live Activities in Settings.
@MainActor
final class LiveActivitiesDouble {
    var isEnabled: Bool?
    let changes = Broadcaster<Bool>()
    init(_ isEnabled: Bool?) { self.isEnabled = isEnabled }
}

extension AppDirectories {
    static func temporary() -> AppDirectories {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RecordTests-\(UUID().uuidString)")
        return AppDirectories(root: root, exports: root.appendingPathComponent("Exports"))
    }

    /// Everything below the root, once a test is done with it.
    func remove() { try? FileManager.default.removeItem(at: root) }
}

/// Waits for something that arrives over a stream.
@MainActor
func eventually(within limit: Duration = .seconds(60), _ condition: () async -> Bool) async -> Bool {
    let end = ContinuousClock.now + limit
    while ContinuousClock.now < end {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}
