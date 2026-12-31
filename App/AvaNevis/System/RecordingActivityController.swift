import AVCore
import AVIntents
import Foundation
import os

/// Keeps the Live Activity in step with the recorder, from launch to the end of the
/// process. It only watches: whatever goes wrong here, the recording goes on.
///
/// How often it updates. Apple documents a budget for updates by push and none for
/// updates from the running app, but says the system may hold updates back. So the
/// timer is drawn by the system, a change of state is sent at once, and the level goes
/// along in one update every few seconds.
@MainActor
final class RecordingActivityController {
    struct Timing {
        /// Between two updates that only carry a new level. Well inside
        /// `RecordingActivityState.trustedFor`, because it also renews the stale date.
        var levelInterval: TimeInterval = 5
        /// How often a state that is not live is renewed before it goes stale. A disk
        /// that hangs sends no more statuses, so this has its own timer.
        var keepaliveInterval = RecordingActivityState.trustedFor / 2
        /// Between two attempts to show a recording that has no activity.
        var requestInterval: TimeInterval = 30
        /// The system ends an activity after eight hours and leaves its last state on
        /// the Lock Screen. This ends it a little earlier, with words that stay true.
        var lifetime: TimeInterval = 7.75 * 3600
        /// How long "Saved" stays on the Lock Screen.
        var savedShownFor: TimeInterval = 15 * 60
        /// The recorder reports an early end just after it has become idle.
        var eventWait = Duration.seconds(1)
        /// How long an update waits for the levels. A recorder whose disk hangs does not
        /// answer, but its status still comes, and that must not wait behind the levels.
        var levelWait = Duration.milliseconds(500)
    }

    /// What the library says about a session that is over.
    struct SavedRecording: Equatable {
        var duration: TimeInterval
        var endReason: CaptureEndReason?
    }

    private struct Shown {
        var id: String
        var session: CaptureSessionID
        var requestedAt: Date
        var state: RecordingActivityState
    }

    private let sink: any RecordingActivitySink
    private let timing: Timing
    private let now: () -> Date
    private let log = Logger(subsystem: "AvaNevis", category: "live-activity")

    private var tasks: [Task<Void, Never>] = []
    private var recorder: (any Recorder)?
    private var savedRecording: (@Sendable (CaptureSessionID) async -> SavedRecording?)?

    private var shown: Shown?
    /// Takes the statuses and the keepalive's turns (`nil`), one after the other.
    private let turns = AsyncStream.makeStream(of: RecorderStatus?.self, bufferingPolicy: .bufferingNewest(64))
    private var keepalive: Task<Void, Never>?
    /// Asks again when the shown activity has to be replaced: a long pause sends no statuses.
    private var endOfLife: Task<Void, Never>?
    /// How many levels the recorder had sent when the bars last began from nothing. The
    /// levels are not followed: twenty readings per second for one update every few
    /// seconds. The recorder keeps the last ones, and they are read for an update.
    private var levelsBegin = Task { 0 }
    /// At most one question about levels is on its way to the recorder: one that hangs does
    /// not end when it is cancelled, so every further one would stay as well.
    private var isAskingWhereLevelsBegin = false
    private var isReadingLevels = false
    /// The bars should have begun again while an earlier read had not answered.
    private var mustBeginLevels = false
    /// The last snapshot of a session that is still open.
    private var session: RecorderStatus?
    private var lastRequest: (session: CaptureSessionID, at: Date)?
    /// Sessions the recorder has reported as ended early and not saved.
    private(set) var endedUnsaved: Set<CaptureSessionID> = []
    private var backgroundTime: BackgroundTime?

    init(
        sink: any RecordingActivitySink = LiveActivitySink(), timing: Timing = Timing(), now: @escaping () -> Date = Date.init
    ) {
        self.sink = sink
        self.timing = timing
        self.now = now
    }

    /// Starts watching, once per process. Call it at launch, before anything can
    /// start a recording.
    func start(recorder: any Recorder, library: any RecordingLibrary) {
        start(recorder: recorder) { session in
            guard let found = try? await library.recording(savedFrom: session) else { return nil }
            return SavedRecording(duration: found.duration, endReason: found.endReason)
        }
    }

    /// - Parameter savedRecording: finds the saved recording of a session. "Saved" is
    ///   shown only when it answers.
    func start(recorder: any Recorder, savedRecording: @escaping @Sendable (CaptureSessionID) async -> SavedRecording?) {
        guard tasks.isEmpty else { return }
        self.recorder = recorder
        self.savedRecording = savedRecording
        // The recorder of this process has not started yet, so whatever is still shown
        // belongs to an earlier one. Read now, before a new recording can add its own.
        let leftovers = sink.openActivities()

        tasks = [
            Task { [weak self] in
                for await event in await recorder.eventStream() { self?.receive(event) }
            },
            Task { [turn = turns.continuation] in
                for await status in await recorder.statusStream() { turn.yield(status) }
            },
            // One turn after the other, so that updates cannot overtake each other.
            Task { [weak self, turns = turns.stream] in
                await self?.endLeftovers(leftovers)
                for await status in turns {
                    if let status { await self?.receive(status) } else { await self?.keepAlive() }
                }
            },
        ]
    }

    isolated deinit {
        for task in tasks { task.cancel() }
        keepalive?.cancel()
        endOfLife?.cancel()
        backgroundTime?.end()
    }

    private func endLeftovers(_ ids: [String]) async {
        for id in ids {
            await sink.end(id, with: RecordingActivityState(outcome: .cutOff, duration: 0, at: now()), dismissal: .system)
        }
    }

    // MARK: - Following the recorder

    private func receive(_ status: RecorderStatus) async {
        guard let id = status.sessionID, status.phase != .idle else {
            if let session { await finish(session) }
            return
        }
        // A new session without an idle in between: the old one is over.
        if let session, session.sessionID != id { await finish(session) }
        let isNew = session == nil
        if isNew {
            // The event of an early end can come after the end was dealt with, or
            // without an activity to show it. Nobody asks about older sessions again.
            endedUnsaved.formIntersection([id])
        }
        session = status

        if status.phase == .stopping, backgroundTime == nil {
            // Also for a recording that ends by itself while the app is off screen.
            backgroundTime = BackgroundTime("Finish recording")
        }
        let state = RecordingActivityState(status: status, at: now())
        // Old bars must not come back as if they were new sound.
        if isNew || !state.isLive { beginLevels() }

        if let current = shown, isAtItsEnd(current) { await renew(current) }
        if shown == nil {
            await requestIfPossible(status, state)
        } else if let current = shown, isDue(state, after: current.state) {
            await update(current.id, to: state)
        }
    }

    private func update(_ id: String, to state: RecordingActivityState) async {
        shown?.state = state
        await sink.update(id, to: withLevels(state))
        keepAliveLater(state)
    }

    /// A live state is renewed only by the recorder's statuses: without them it must
    /// go stale. A warning stays true for as long as this process runs.
    private func keepAliveLater(_ state: RecordingActivityState) {
        keepalive?.cancel()
        guard !state.isLive, state.staleDate != nil else { return }
        keepalive = Task { [turn = turns.continuation, interval = timing.keepaliveInterval] in
            guard (try? await Task.sleep(for: .seconds(interval))) != nil else { return }
            turn.yield(nil)
        }
    }

    private func keepAlive() async {
        if let current = shown, isAtItsEnd(current) { return await renew(current) }
        // A status handled in the meantime may have made the state live.
        guard let current = shown, !current.state.isLive, current.state.staleDate != nil else { return }
        var state = current.state
        state.sentAt = now()
        await update(current.id, to: state)
    }

    /// The bars begin from nothing, at what the recorder has sent by now.
    private func beginLevels() {
        // The answer that is still on its way is from now or later.
        guard !isAskingWhereLevelsBegin else { return }
        guard !isReadingLevels else { return mustBeginLevels = true }
        mustBeginLevels = false
        isAskingWhereLevelsBegin = true
        levelsBegin = Task { [weak self, recorder] in
            let total = await recorder?.recentLevels().total ?? 0
            self?.isAskingWhereLevelsBegin = false
            return total
        }
    }

    /// The state with its bars, or with none when the recorder does not answer in time,
    /// and at once with none while it has not answered an earlier time.
    private func withLevels(_ state: RecordingActivityState) async -> RecordingActivityState {
        guard state.isLive, let recorder, !isReadingLevels else { return state }
        if mustBeginLevels { beginLevels() }
        isReadingLevels = true
        let (answers, answer) = AsyncStream.makeStream(of: [Double].self)
        Task { [weak self, levelsBegin] in
            let begin = await levelsBegin.value
            let levels = LevelHistory(await recorder.recentLevels(), after: begin).levels
            self?.isReadingLevels = false
            answer.yield(levels)
            answer.finish()
        }
        let limit = Task { [timing] in
            guard (try? await Task.sleep(for: timing.levelWait)) != nil else { return }
            answer.yield([])
            answer.finish()
        }
        defer { limit.cancel() }
        var state = state
        for await levels in answers {
            state.levels = levels
            break
        }
        return state
    }

    private func isDue(_ state: RecordingActivityState, after last: RecordingActivityState) -> Bool {
        guard state.showsSame(as: last) else { return true }
        // Without a stale date there is nothing to renew, and the time stands still.
        let interval = state.isLive ? timing.levelInterval : timing.keepaliveInterval
        return state.staleDate != nil && state.sentAt.timeIntervalSince(last.sentAt) >= interval
    }

    /// Fails harmlessly when Live Activities are off, when there are too many, or when
    /// the app is not on screen. Then it is tried again now and then while recording.
    private func requestIfPossible(_ status: RecorderStatus, _ state: RecordingActivityState) async {
        guard status.phase == .recording, let id = status.sessionID, sink.isEnabled else { return }
        if let lastRequest, lastRequest.session == id,
           now().timeIntervalSince(lastRequest.at) < timing.requestInterval { return }
        lastRequest = (id, now())
        let state = await withLevels(state)
        do {
            let activity = try sink.request(sessionID: id, startedAt: status.startedAt ?? now(), state: state)
            shown = Shown(id: activity, session: id, requestedAt: now(), state: state)
            keepAliveLater(state)
            endOfLife?.cancel()
            endOfLife = Task { [turn = turns.continuation, lifetime = timing.lifetime] in
                guard (try? await Task.sleep(for: .seconds(lifetime))) != nil else { return }
                turn.yield(nil)
            }
        } catch {
            log.notice("No Live Activity for this recording: \(error)")
        }
    }

    private func isAtItsEnd(_ current: Shown) -> Bool { now().timeIntervalSince(current.requestedAt) >= timing.lifetime }

    private func renew(_ current: Shown) async {
        shown = nil
        keepalive?.cancel()
        lastRequest = nil
        await sink.end(
            current.id, with: RecordingActivityState(outcome: .continuesInApp, duration: 0, at: now()), dismissal: .system
        )
    }

    private func receive(_ event: RecorderEvent) {
        guard case .endedEarlyUnsaved(let id, _, _) = event else { return }
        endedUnsaved.insert(id)
    }

    // MARK: - The end

    private func finish(_ last: RecorderStatus) async {
        session = nil
        lastRequest = nil
        defer {
            backgroundTime?.end()
            backgroundTime = nil
        }
        guard let current = shown, current.session == last.sessionID else { return }
        shown = nil
        keepalive?.cancel()
        endOfLife?.cancel()
        // Discarded: nothing is left, so nothing is shown.
        guard last.phase != .cancelling else {
            await sink.end(current.id, with: nil, dismissal: .immediate)
            return
        }
        let (outcome, duration) = await outcome(of: last)
        await sink.end(
            current.id,
            with: RecordingActivityState(outcome: outcome, duration: duration, at: now()),
            dismissal: outcome == .saved || outcome == .endedEarlySaved ? .after(timing.savedShownFor) : .system
        )
    }

    /// The recorder tells only the caller of `stop()` how it went, and that may be
    /// another screen. So the library and the recovery list are asked.
    private func outcome(of last: RecorderStatus) async -> (RecordingActivityState.Outcome, TimeInterval) {
        if let id = last.sessionID, let saved = await savedRecording?(id) {
            let isOrdinary = saved.endReason == nil || saved.endReason == .stopped
            return (isOrdinary ? .saved : .endedEarlySaved, saved.duration)
        }
        guard let id = last.sessionID, let recorder,
              await recorder.recoverableCaptures().contains(where: { $0.id == id })
        else { return (.ended, last.capturedDuration) }
        return (await endedWithoutUser(id) ? .endedEarlyKept : .notSavedKept, last.capturedDuration)
    }

    /// The event comes just after the recorder has become idle.
    private func endedWithoutUser(_ id: CaptureSessionID) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + timing.eventWait
        while !endedUnsaved.contains(id), clock.now < deadline {
            guard (try? await Task.sleep(for: .milliseconds(50))) != nil else { break }
        }
        return endedUnsaved.remove(id) != nil
    }
}
