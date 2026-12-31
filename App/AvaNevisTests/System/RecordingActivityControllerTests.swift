import AVCapture
import AVCore
import AVEncoding
import AVIntents
import AVLibrary
import Foundation
import Testing
@testable import AvaNevis

@MainActor
@Suite struct RecordingActivityControllerTests {
    private final class Clock {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        /// How often the controller has asked.
        private(set) var reads = 0
        func read() -> Date {
            reads += 1
            return now
        }
    }

    private let recorder = SystemRecorderDouble()
    private let sink = SinkDouble()
    private let clock = Clock()
    private let session = CaptureSessionID()

    private func makeController(
        saved: RecordingActivityController.SavedRecording? = nil, eventWait: Duration = .milliseconds(200),
        keepaliveInterval: TimeInterval = 30, lifetime: TimeInterval = 7.75 * 3600
    ) async -> RecordingActivityController {
        var timing = RecordingActivityController.Timing()
        timing.eventWait = eventWait
        timing.keepaliveInterval = keepaliveInterval
        timing.lifetime = lifetime
        let controller = RecordingActivityController(sink: sink, timing: timing) { [clock] in clock.read() }
        controller.start(recorder: recorder) { _ in saved }
        #expect(await becomesTrue { await recorder.isWatched })
        return controller
    }

    private func status(
        _ phase: RecorderPhase, arriving: Bool = false, duration: TimeInterval = 10, warnings: Set<RecorderWarning> = []
    ) -> RecorderStatus {
        RecorderStatus(
            phase: phase, sessionID: session, startedAt: clock.now, capturedDuration: duration,
            audioArriving: arriving, warnings: warnings
        )
    }

    private func beginRecording() async {
        await recorder.send(status(.recording, arriving: true))
        #expect(await becomesTrue { sink.requested.count == 1 })
    }

    @Test func anActivityAppearsWhenRecordingBeginsAndNotBefore() async {
        let controller = await makeController()
        await recorder.send(status(.starting))
        await recorder.send(status(.recording))
        #expect(await becomesTrue { sink.requested.count == 1 })
        #expect(sink.requested.first?.phase == .recording)
        #expect(sink.requested.first?.isLive == false)
        #expect(sink.attempts == 1)
        withExtendedLifetime(controller) {}
    }

    @Test func changesGoAtOnceAndTicksOnlyNowAndThen() async {
        let controller = await makeController()
        await beginRecording()
        for second in 1...4 {
            clock.now += 1
            await recorder.send(status(.recording, arriving: true, duration: 10 + Double(second)))
        }
        // A change that must not wait. It also proves that the ticks have been seen.
        await recorder.send(status(.recording, arriving: false, warnings: [.noAudioArriving]))
        #expect(await becomesTrue { !sink.updates.isEmpty })
        #expect(sink.updates.map(\.isLive) == [false])

        await recorder.send(status(.paused))
        await recorder.send(status(.recording, arriving: true))
        #expect(await becomesTrue { sink.updates.count == 3 })
        clock.now += 5
        await recorder.send(status(.recording, arriving: true, duration: 20))
        #expect(await becomesTrue { sink.updates.count == 4 })
        #expect(sink.updates.last?.capturedDuration == 20)
        withExtendedLifetime(controller) {}
    }

    @Test func aWarningIsRenewedEveryHalfTrustAndNotWithEveryTick() async {
        let controller = await makeController()
        await beginRecording()
        await recorder.send(status(.recording, warnings: [.noAudioArriving]))
        #expect(await becomesTrue { sink.updates.count == 1 })
        for _ in 0..<5 {
            clock.now += 5
            let reads = clock.reads
            await recorder.send(status(.recording, warnings: [.noAudioArriving]))
            // Once for the state and once for its age. An update would follow without a pause.
            #expect(await becomesTrue { clock.reads >= reads + 2 })
            #expect(sink.updates.count == 1)
        }
        clock.now += 5
        await recorder.send(status(.recording, warnings: [.noAudioArriving]))
        #expect(await becomesTrue { sink.updates.count == 2 })
        #expect(sink.updates.map(\.sentAt) == [clock.now - 30, clock.now])
        withExtendedLifetime(controller) {}
    }

    /// A disk that hangs sends the warning once and then nothing.
    @Test func aWarningDoesNotGoStaleWhenNoMoreStatusesCome() async throws {
        let controller = await makeController(keepaliveInterval: 0.02)
        await beginRecording()
        // A live state is left to go stale.
        try await Task.sleep(for: .milliseconds(100))
        #expect(sink.updates.isEmpty)

        await recorder.send(status(.recording, warnings: [.storageSlow]))
        #expect(await becomesTrue { !sink.updates.isEmpty })
        clock.now += 30
        #expect(await becomesTrue { sink.updates.last?.sentAt == clock.now })
        #expect(sink.updates.last?.warning == .storageSlow)

        await recorder.send(.idle)
        #expect(await becomesTrue { !sink.ends.isEmpty })
        let sent = sink.updates.count
        try await Task.sleep(for: .milliseconds(100))
        #expect(sink.updates.count == sent)
        withExtendedLifetime(controller) {}
    }

    @Test func levelsComeFromTheRecorderAndAreGoneAfterAPause() async {
        let controller = await makeController()
        await beginRecording()
        #expect(sink.requested[0].levels.isEmpty)
        for _ in 0..<12 { await recorder.send(AudioLevel(peak: 0.5, rms: 0.1)) }
        #expect(await becomesTrue {
            clock.now += 5
            await recorder.send(status(.recording, arriving: true))
            return sink.updates.last?.levels == [0.5, 0.5]
        })
        await recorder.send(status(.paused))
        await recorder.send(status(.recording, arriving: true))
        #expect(await becomesTrue { sink.updates.last?.isLive == true && sink.updates.last?.levels == [] })
        withExtendedLifetime(controller) {}
    }

    /// Against the way the bars were made before: every level appended as it came, and
    /// begun from nothing by the same statuses.
    @Test func theBarsAreThoseOfAFollowerAndNobodyFollows() async {
        let controller = await makeController(saved: .init(duration: 12, endReason: .stopped))
        var random = SystemRandomNumberGenerator()
        var expected = LevelHistory()
        var open = status(.recording, arriving: true)
        var isOpen = false
        var wasLive = false
        var handled = 0
        var livesCompared = 0
        for step in 0..<120 {
            if step % 40 == 39 {
                // The next status belongs to a new recording.
                await recorder.send(.idle)
                #expect(await becomesTrue { sink.ends.count == step / 40 + 1 })
                open.sessionID = CaptureSessionID()
                isOpen = false
                wasLive = false
            }
            for _ in 0..<Int.random(in: 0...60, using: &random) {
                let level = AudioLevel(peak: .random(in: 0...1, using: &random), rms: 0)
                await recorder.send(level)
                expected.append(level)
            }
            // Never the same silent state twice: that would be no update to wait for.
            let isLive = !wasLive || Int.random(in: 0..<4, using: &random) > 0
            open.phase = isLive || Bool.random(using: &random) ? .recording : .paused
            open.audioArriving = isLive
            if !isOpen || !isLive { expected = LevelHistory() }
            isOpen = true
            wasLive = isLive
            clock.now += 40
            let reads = recorder.levels.reads
            await recorder.send(open)
            handled += 1
            #expect(await becomesTrue { sink.states.count == handled })
            #expect(sink.states.last?.isLive == isLive)
            #expect(sink.states.last?.levels == (isLive ? expected.levels : []))
            // Where the next bars begin is known before more levels come.
            #expect(await becomesTrue { recorder.levels.reads > reads })
            if isLive, !expected.levels.isEmpty { livesCompared += 1 }
        }
        #expect(livesCompared > 20)
        #expect(recorder.levels.followers == 0)
        withExtendedLifetime(controller) {}
    }

    @Test func aRecorderThatDoesNotAnswerHoldsUpNoStatus() async {
        let controller = await makeController()
        await beginRecording()
        for _ in 0..<12 { await recorder.send(AudioLevel(peak: 0.5, rms: 0.1)) }
        await recorder.hang()
        clock.now += 5
        // An update with levels is due just as the disk begins to hang.
        await recorder.send(status(.recording, arriving: true))
        await recorder.send(status(.recording, arriving: false, warnings: [.noAudioArriving]))
        #expect(await becomesTrue { sink.updates.last?.isLive == false })
        #expect(sink.updates.map(\.isLive) == [true, false])
        #expect(sink.updates.first?.levels == [])

        await recorder.recoverFromHang()
        clock.now += 5
        await recorder.send(status(.recording, arriving: true))
        #expect(await becomesTrue { sink.updates.last?.isLive == true })
        #expect(sink.updates.last?.levels == [], "nothing from before the hang")
        withExtendedLifetime(controller) {}
    }

    /// A question to a recorder that hangs cannot be taken back, so there is only ever one.
    @Test func aRecorderThatHangsIsAskedForLevelsOnce() async {
        let controller = await makeController()
        await beginRecording()
        await recorder.hang()
        for update in 1...5 {
            clock.now += 5
            await recorder.send(status(.recording, arriving: true, duration: 10 + Double(update)))
            #expect(await becomesTrue { sink.updates.count == update })
        }
        #expect(await recorder.unanswered == 1)
        #expect(sink.updates.allSatisfy { $0.isLive && $0.levels.isEmpty })

        await recorder.recoverFromHang()
        for _ in 0..<12 { await recorder.send(AudioLevel(peak: 0.5, rms: 0.1)) }
        #expect(await becomesTrue {
            clock.now += 5
            await recorder.send(status(.recording, arriving: true))
            return sink.updates.last?.levels.isEmpty == false
        })
        withExtendedLifetime(controller) {}
    }

    /// The level is looked at for an update, not with every status.
    @Test func levelsAreReadOnlyForAnUpdate() async {
        let controller = await makeController()
        await beginRecording()
        let reads = recorder.levels.reads
        for second in 1...4 {
            clock.now += 1
            await recorder.send(status(.recording, arriving: true, duration: 10 + Double(second)))
        }
        clock.now += 1
        await recorder.send(status(.recording, arriving: true, duration: 15))
        #expect(await becomesTrue { sink.updates.count == 1 })
        #expect(recorder.levels.reads == reads + 1)
        withExtendedLifetime(controller) {}
    }

    @Test func theLibraryIsAskedForTheSessionAndNotForItsWholeList() async {
        let library = LibraryDouble([sample("other"), sample("mine")])
        await library.set(savedFrom: session, RecordingID("mine"))
        let controller = RecordingActivityController(sink: sink) { [clock] in clock.now }
        controller.start(recorder: recorder, library: library)
        #expect(await becomesTrue { await recorder.isWatched })
        await beginRecording()
        await recorder.send(.idle)
        #expect(await becomesTrue { !sink.ends.isEmpty })
        #expect(sink.ends == [.init(id: "activity-1", outcome: .saved, duration: 60, dismissal: .after(900))])
        #expect(await library.listReads == 0)
        withExtendedLifetime(controller) {}
    }

    @Test func aStoppedRecordingEndsAsSavedWithTheSavedDuration() async {
        let controller = await makeController(saved: .init(duration: 12, endReason: .stopped))
        await beginRecording()
        await recorder.send(status(.stopping))
        await recorder.send(.idle)
        #expect(await becomesTrue { !sink.ends.isEmpty })
        #expect(sink.ends == [.init(id: "activity-1", outcome: .saved, duration: 12, dismissal: .after(900))])
        #expect(sink.updates.last?.phase == .stopping)
        withExtendedLifetime(controller) {}
    }

    @Test func aRecordingSavedWithoutTheUserEndsAsEndedEarly() async {
        let controller = await makeController(saved: .init(duration: 12, endReason: .inputLost))
        await beginRecording()
        await recorder.send(.idle)
        #expect(await becomesTrue { !sink.ends.isEmpty })
        #expect(sink.ends.first?.outcome == .endedEarlySaved)
        withExtendedLifetime(controller) {}
    }

    @Test func anUnsavedEarlyEndIsKeptForRecoveryAlsoWhenTheEventComesLate() async {
        let controller = await makeController(eventWait: .seconds(30))
        await beginRecording()
        await recorder.keep(session)
        await recorder.send(.idle)
        // The controller has seen the end and now waits for the reason.
        #expect(await becomesTrue { await recorder.recoveryReads == 1 })
        #expect(sink.ends.isEmpty)
        await recorder.send(.endedEarlyUnsaved(session, .storageFull))
        #expect(await becomesTrue { !sink.ends.isEmpty })
        #expect(sink.ends == [.init(id: "activity-1", outcome: .endedEarlyKept, duration: 10, dismissal: .system)])
        withExtendedLifetime(controller) {}
    }

    @Test func aStopThatCouldNotSaveNeverSaysSaved() async {
        let controller = await makeController()
        await beginRecording()
        await recorder.keep(session)
        await recorder.send(status(.stopping))
        await recorder.send(.idle)
        #expect(await becomesTrue { !sink.ends.isEmpty })
        #expect(sink.ends.first?.outcome == .notSavedKept)
        withExtendedLifetime(controller) {}
    }

    @Test func anEndNobodyCanExplainClaimsNothing() async {
        let controller = await makeController()
        await beginRecording()
        await recorder.send(.idle)
        #expect(await becomesTrue { !sink.ends.isEmpty })
        #expect(sink.ends.first?.outcome == .ended)
        withExtendedLifetime(controller) {}
    }

    @Test func discardRemovesTheActivityAtOnce() async {
        let controller = await makeController(saved: .init(duration: 12, endReason: .stopped))
        await beginRecording()
        await recorder.send(status(.cancelling))
        await recorder.send(.idle)
        #expect(await becomesTrue { !sink.ends.isEmpty })
        #expect(sink.ends == [.init(id: "activity-1", outcome: nil, duration: nil, dismissal: .immediate)])
        withExtendedLifetime(controller) {}
    }

    @Test func withLiveActivitiesOffNothingIsAskedFor() async {
        sink.enabled = false
        let controller = await makeController(saved: .init(duration: 12, endReason: .stopped))
        await recorder.send(status(.recording, arriving: true))
        await recorder.send(status(.paused))
        await recorder.send(.idle)
        // Statuses are handled one after the other: once the next recording has been
        // looked at, everything before it has been dealt with.
        var second = status(.recording, arriving: true)
        second.sessionID = CaptureSessionID()
        await recorder.send(second)
        #expect(await becomesTrue { sink.enabledReads == 2 })
        #expect(sink.attempts == 0 && sink.updates.isEmpty && sink.ends.isEmpty)
        #expect(await recorder.calls.isEmpty)
        withExtendedLifetime(controller) {}
    }

    @Test func aRefusedActivityIsTriedAgainNowAndThen() async {
        sink.refuses = true
        let controller = await makeController()
        await recorder.send(status(.recording, arriving: true))
        #expect(await becomesTrue { sink.attempts == 1 })
        clock.now += 10
        await recorder.send(status(.recording, arriving: true))
        #expect(await becomesTrue { sink.enabledReads == 2 })
        #expect(sink.attempts == 1)
        sink.refuses = false
        clock.now += 25
        await recorder.send(status(.recording, arriving: true))
        #expect(await becomesTrue { sink.requested.count == 1 })
        withExtendedLifetime(controller) {}
    }

    @Test func earlyEndsWithoutAnActivityDoNotPileUp() async {
        sink.enabled = false
        let controller = await makeController()
        for count in 1...3 {
            var open = status(.recording, arriving: true)
            open.sessionID = CaptureSessionID()
            await recorder.send(open)
            #expect(await becomesTrue { sink.enabledReads == count })
            await recorder.send(.idle)
            await recorder.send(.endedEarlyUnsaved(open.sessionID!, .storageFull))
            #expect(await becomesTrue { controller.endedUnsaved.contains(open.sessionID!) })
        }
        #expect(controller.endedUnsaved.count == 1)
    }

    @Test func leftoversOfACrashedProcessAreEndedAndDoNotLookLive() async {
        sink.open = ["old-1", "old-2"]
        let controller = await makeController()
        #expect(await becomesTrue { sink.ends.count == 2 })
        #expect(sink.ends.map(\.id) == ["old-1", "old-2"])
        #expect(sink.ends.allSatisfy { $0.outcome == .cutOff && $0.dismissal == .system })
        withExtendedLifetime(controller) {}
    }

    @Test func beforeTheSystemsLimitTheActivityIsReplaced() async {
        let controller = await makeController()
        await beginRecording()
        clock.now += 7.8 * 3600
        await recorder.send(status(.recording, arriving: true))
        #expect(await becomesTrue { sink.requested.count == 2 })
        #expect(sink.ends == [.init(id: "activity-1", outcome: .continuesInApp, duration: 0, dismissal: .system)])
        withExtendedLifetime(controller) {}
    }

    /// A pause without news sends no more statuses.
    @Test func theLimitIsKeptAlsoInALongPause() async {
        let controller = await makeController(lifetime: 0.3)
        await beginRecording()
        await recorder.send(status(.paused))
        #expect(await becomesTrue { sink.updates.last?.phase == .paused })
        #expect(sink.ends.isEmpty)
        clock.now += 1
        #expect(await becomesTrue { sink.ends.count == 1 })
        #expect(sink.ends.first?.outcome == .continuesInApp && sink.requested.count == 1)
        withExtendedLifetime(controller) {}
    }

    @Test func aSecondRecordingGetsItsOwnActivity() async {
        let controller = await makeController(saved: .init(duration: 12, endReason: .stopped))
        await beginRecording()
        await recorder.send(.idle)
        var second = status(.recording, arriving: true)
        second.sessionID = CaptureSessionID()
        await recorder.send(second)
        #expect(await becomesTrue { sink.requested.count == 2 })
        #expect(sink.ends.map(\.id) == ["activity-1"])
        withExtendedLifetime(controller) {}
    }

    /// The real recorder and library with a generated signal: "Saved" depends on the
    /// library knowing the recording by the session the recorder names in its status.
    @Test func theRealRecorderAndLibraryEndAsSaved() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directories = AppDirectories(root: root, exports: root.appending(path: "Exports"))
        let library = FileRecordingLibrary(directories: directories)
        _ = try await library.start()
        let recorder = CaptureRecorder(
            directories: directories, encoders: OpusFileEncoderFactory(), library: library,
            makeSource: { SyntheticAudioSource.continuous() }
        )
        let controller = RecordingActivityController(sink: sink)
        controller.start(recorder: recorder, library: library)

        _ = try await recorder.start(RecordingOptions())
        #expect(await becomesTrue { sink.updates.contains { $0.isLive } || sink.requested.contains { $0.isLive } })
        #expect(await becomesTrue { await recorder.status().capturedDuration > 0.5 })
        let stopped = try await recorder.stop()
        #expect(await becomesTrue { !sink.ends.isEmpty })
        #expect(sink.ends.first?.outcome == .saved)
        #expect(abs((sink.ends.first?.duration ?? 0) - stopped.duration) < 0.01)
        withExtendedLifetime(controller) {}
    }
}
