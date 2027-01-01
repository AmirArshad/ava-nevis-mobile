import AVCore
import Foundation
@testable import AvaNevis

/// A recorder that is moved by the test and writes down what it was asked.
actor SystemRecorderDouble: Recorder {
    private var current = RecorderStatus.idle
    private var statuses: [AsyncStream<RecorderStatus>.Continuation] = []
    private var events: [AsyncStream<RecorderEvent>.Continuation] = []
    nonisolated let levels = LevelFeed()
    private var hangs = false
    private var hung: [CheckedContinuation<Void, Never>] = []
    /// Questions about levels that have not been answered.
    var unanswered: Int { hung.count }
    private var recoverable: [RecoverableCapture] = []
    private(set) var calls: [String] = []
    /// How often somebody asked what can be recovered.
    private(set) var recoveryReads = 0
    var stopResult = Result<StoppedRecording, RecorderError>.success(
        StoppedRecording(recordingID: RecordingID("20260102_030405"), duration: 65, endReason: .stopped)
    )

    /// True once the controller listens to the status and the events.
    var isWatched: Bool { !statuses.isEmpty && !events.isEmpty }

    func send(_ status: RecorderStatus) {
        current = status
        statuses.forEach { $0.yield(status) }
    }
    func send(_ event: RecorderEvent) { events.forEach { $0.yield(event) } }
    func send(_ level: AudioLevel) { levels.send(level) }
    func keep(_ id: CaptureSessionID) {
        recoverable.append(RecoverableCapture(id: id, startedAt: .now, recoverableDuration: 5, audioOnly: false))
    }
    func set(stop: Result<StoppedRecording, RecorderError>) { stopResult = stop }

    func status() -> RecorderStatus { current }
    func statusStream() -> AsyncStream<RecorderStatus> {
        let (stream, continuation) = AsyncStream.makeStream(of: RecorderStatus.self)
        continuation.yield(current)
        statuses.append(continuation)
        return stream
    }
    func levelStream() -> AsyncStream<AudioLevel> { levels.follow().stream }
    func recentLevels() async -> RecentAudioLevels {
        if hangs { await withCheckedContinuation { hung.append($0) } }
        return levels.recent()
    }
    /// As with a disk that hangs: no answer about levels, while the status still comes.
    func hang() { hangs = true }
    func recoverFromHang() {
        hangs = false
        hung.forEach { $0.resume() }
        hung = []
    }
    func followLevels() -> (recent: RecentAudioLevels, stream: AsyncStream<AudioLevel>) { levels.follow() }
    func eventStream() -> AsyncStream<RecorderEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: RecorderEvent.self)
        events.append(continuation)
        return stream
    }
    func start(_ options: RecordingOptions) throws(RecorderError) -> CaptureSessionID {
        calls.append("start")
        throw .startFailed("scripted")
    }
    func pause() throws(RecorderError) {
        calls.append("pause")
        (current.phase, current.audioArriving) = (.paused, false)
    }
    func resume() throws(RecorderError) {
        calls.append("resume")
        (current.phase, current.audioArriving) = (.recording, true)
    }
    func addMarker() {
        calls.append("mark")
        if current.phase == .recording { current.markers.append(current.capturedDuration) }
    }
    func markIfRecording() -> MarkResult {
        guard current.phase == .recording else {
            calls.append("mark")
            return .notMarked(current.phase)
        }
        addMarker()
        return .marked(current.capturedDuration)
    }
    func stop() throws(RecorderError) -> StoppedRecording {
        calls.append("stop")
        return try stopResult.get()
    }
    func discard() throws(RecorderError) { calls.append("discard") }
    func recoverableCaptures() -> [RecoverableCapture] {
        recoveryReads += 1
        return recoverable
    }
    func recover(_ id: CaptureSessionID) throws(RecorderError) -> StoppedRecording { throw .noAudio }
    func discardRecoverable(_ id: CaptureSessionID) throws(RecorderError) { calls.append("discardRecoverable") }
    func keptCaptures() -> KeptCaptures { KeptCaptures(captures: recoverable.map { KeptCapture($0) }) }
    func exportRawAudio(of id: CaptureSessionID, to directory: URL) throws(RawAudioExportError) -> RawAudioExport { throw .notFound }
}

@MainActor
final class SinkDouble: RecordingActivitySink {
    struct Refused: Error {}
    struct End: Equatable {
        var id: String
        var outcome: RecordingActivityState.Outcome?
        var duration: TimeInterval?
        var dismissal: RecordingActivityDismissal
    }

    var enabled = true
    /// Asked once for each status of a recording without an activity, so a test can
    /// wait until one has been dealt with.
    private(set) var enabledReads = 0
    var isEnabled: Bool {
        enabledReads += 1
        return enabled
    }
    var refuses = false
    var open: [String] = []
    private(set) var attempts = 0
    private(set) var requested: [RecordingActivityState] = []
    private(set) var updates: [RecordingActivityState] = []
    /// Everything shown while recording, in order.
    private(set) var states: [RecordingActivityState] = []
    private(set) var ends: [End] = []

    func openActivities() -> [String] { open }
    func request(sessionID: CaptureSessionID, startedAt: Date, state: RecordingActivityState) throws -> String {
        attempts += 1
        if refuses { throw Refused() }
        requested.append(state)
        states.append(state)
        return "activity-\(requested.count)"
    }
    func update(_ id: String, to state: RecordingActivityState) {
        updates.append(state)
        states.append(state)
    }
    func end(_ id: String, with state: RecordingActivityState?, dismissal: RecordingActivityDismissal) {
        ends.append(End(id: id, outcome: state?.outcome, duration: state?.capturedDuration, dismissal: dismissal))
    }
}

/// Waits until `condition` holds, for work that runs in other tasks.
@MainActor
func becomesTrue(_ condition: () async -> Bool) async -> Bool {
    for _ in 0..<400 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return false
}
