import AVCore
import AVIntents
import Foundation
import SwiftUI
import Testing
@testable import AvaNevis

/// A start from Siri, a shortcut, the Action Button or Control Center may open the
/// microphone only when nothing covers the Record screen.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct RecordingStartRequestsTests {
    @Observable final class Cover {
        var access = RecordingStartAccess.open
        @ObservationIgnored var now = ContinuousClock.now
    }

    private let cover = Cover()
    private let requests: RecordingStartRequests
    private let recorder = SystemRecorderDouble()

    init() {
        requests = RecordingStartRequests(now: { [cover] in cover.now }, access: { [cover] in cover.access })
    }

    private func actions(take: Duration = .milliseconds(150), start: Duration = .milliseconds(150)) -> AppRecordingActions {
        AppRecordingActions(
            recorder: recorder, requests: requests, queueTranscription: { _ in },
            limits: .init(take: take, start: start, step: .milliseconds(5))
        )
    }

    @Test func theCoversDecideInThisOrder() {
        #expect(RecordingStartAccess.current(isLoaded: true, firstLaunchDone: true, isLocked: false) == .open)
        #expect(RecordingStartAccess.current(isLoaded: false, firstLaunchDone: true, isLocked: false) == .loading)
        #expect(RecordingStartAccess.current(isLoaded: true, firstLaunchDone: true, isLocked: true) == .locked)
        #expect(RecordingStartAccess.current(isLoaded: false, firstLaunchDone: true, isLocked: true) == .locked)
        #expect(RecordingStartAccess.current(isLoaded: true, firstLaunchDone: false, isLocked: false) == .needsSetup)
    }

    // MARK: Locked

    @Test func aStartWhileLockedAnswersAtOnceAndWaitsForTheUnlock() async {
        cover.access = .locked
        #expect(await actions(take: .seconds(60)).requestStart(audioOnly: true) == .waitsForUnlock)
        #expect(requests.ready == nil)
        #expect(requests.take() == nil)

        cover.now += .seconds(59)
        cover.access = .open
        #expect(requests.take()?.audioOnly == true)
        #expect(requests.take() == nil)
    }

    @Test func aLateUnlockStartsNothing() async {
        cover.access = .locked
        _ = await actions().requestStart(audioOnly: nil)
        cover.now += RecordingStartRequests.unlockLimit
        cover.access = .open
        #expect(requests.ready == nil)
        #expect(requests.take() == nil)
        // What expired does not stand in the way of a new start.
        async let outcome = actions().requestStart(audioOnly: false)
        #expect(await becomesTrue { requests.take()?.audioOnly == false })
        _ = await outcome
    }

    @Test func leavingTheAppDropsTheWaitingStart() async {
        let script = SettingsScript { $0.appLockEnabled = true }
        let lock = script.dependencies.appLock
        let requests = RecordingStartRequests(access: { lock.isLocked ? .locked : .open })
        lock.onLeavingApp = { requests.userLeftApp() }
        let window = NSObject()
        guard case .waitsForUnlock = requests.submit(audioOnly: nil) else { return #expect(Bool(false)) }
        // The app comes to the front because of the intent. That is not leaving.
        lock.windowEntered(ObjectIdentifier(window))
        #expect(requests.pending != nil)
        lock.windowLeft(ObjectIdentifier(window))
        #expect(requests.pending == nil)
    }

    /// The app locks when it comes to the front, and the intent may run before that.
    @Test func aLockThatComesAfterTheRequestHoldsItToo() async {
        cover.access = .loading
        async let outcome = actions(take: .seconds(30)).requestStart(audioOnly: nil)
        #expect(await becomesTrue { requests.pending != nil })
        cover.access = .locked
        #expect(await outcome == .waitsForUnlock)
        cover.access = .open
        #expect(requests.take() != nil)
    }

    @Test func theNewestStartCountsWhileLocked() async {
        cover.access = .locked
        #expect(await actions().requestStart(audioOnly: false) == .waitsForUnlock)
        #expect(await actions().requestStart(audioOnly: true) == .waitsForUnlock)
        cover.access = .open
        #expect(requests.take()?.audioOnly == true)
        #expect(requests.take() == nil)
    }

    /// The recorder has no lock, and nothing outside asks for one.
    @Test func aRunningRecordingIsControlledFromOutsideWhileLocked() async throws {
        cover.access = .locked
        await recorder.send(RecorderStatus(phase: .recording, sessionID: CaptureSessionID(), capturedDuration: 3, audioArriving: true))
        let commands = RecordingCommands(actions())
        #expect(await commands.mark() == .marked(3))
        #expect(try await commands.pause() == .paused)
        await recorder.send(RecorderStatus(phase: .paused, sessionID: CaptureSessionID()))
        #expect(try await commands.resume {} == .resumed)
        #expect(try await commands.stop() == .saved(65))
        #expect(await recorder.calls == ["mark", "pause", "resume", "stop"])
    }

    @Test func aToggleWhileLockedStopsButDoesNotStart() async throws {
        cover.access = .locked
        let commands = RecordingCommands(actions())
        #expect(try await commands.toggle {} == .startWaitsForUnlock)
        #expect(requests.take() == nil)
        await recorder.send(RecorderStatus(phase: .recording, sessionID: CaptureSessionID(), audioArriving: true))
        #expect(try await commands.toggle {} == .saved(65))
    }

    // MARK: First launch and loading

    @Test func aStartDuringFirstLaunchIsRefusedForGood() async {
        cover.access = .needsSetup
        #expect(await actions(take: .seconds(60)).requestStart(audioOnly: nil) == .needsSetup)
        cover.access = .open
        #expect(requests.pending == nil)
        #expect(requests.take() == nil)
    }

    @Test func aStartWaitsUntilTheAppHasLoaded() async {
        cover.access = .loading
        async let outcome = actions(take: .seconds(30)).requestStart(audioOnly: nil)
        #expect(await becomesTrue { requests.pending != nil })
        #expect(requests.take() == nil)
        cover.access = .open
        #expect(requests.take() != nil)
        #expect(await outcome == .waitingInApp)
    }

    // MARK: Two at once

    @Test func aSecondStartDoesNotReplaceTheFirst() async {
        // Long limits: the other suites can keep the main actor busy for a while.
        async let first = actions(take: .seconds(30), start: .seconds(30)).requestStart(audioOnly: true)
        #expect(await becomesTrue { requests.pending != nil })
        #expect(await actions().requestStart(audioOnly: false) == .alreadyStarting)

        #expect(requests.isUnderWay)
        let request = requests.take()
        #expect(request?.audioOnly == true)
        #expect(requests.isUnderWay, "until the Record screen has answered")
        // Taken, but the recorder has not begun yet.
        #expect(await actions().requestStart(audioOnly: false) == .alreadyStarting)
        await recorder.send(RecorderStatus(phase: .recording, sessionID: CaptureSessionID(), audioArriving: true))
        #expect(await first == .recording)
    }

    @Test func aRequestTheScreenDeclinedIsNotReportedAsRecording() async throws {
        async let outcome = actions(take: .seconds(30)).requestStart(audioOnly: true)
        #expect(await becomesTrue { requests.pending != nil })
        let request = try #require(requests.take())
        requests.finish(request, .declined)
        await recorder.send(RecorderStatus(phase: .recording, sessionID: CaptureSessionID(), audioArriving: true))
        #expect(await outcome == .alreadyOpen(.recording))
    }

    /// The recorder opened one for the request, and another one is open now.
    @Test func onlyItsOwnSessionIsReportedAsRecording() async throws {
        for isOwn in [true, false] {
            await recorder.send(.idle)
            async let outcome = actions(take: .seconds(30), start: .seconds(30)).requestStart(audioOnly: nil)
            #expect(await becomesTrue { requests.pending != nil })
            let request = try #require(requests.take())
            let own = CaptureSessionID()
            requests.finish(request, .started(own))
            await recorder.send(RecorderStatus(phase: .recording, sessionID: isOwn ? own : CaptureSessionID(), audioArriving: true))
            #expect(await outcome == (isOwn ? .recording : .alreadyOpen(.recording)))
        }
    }

    // MARK: On the real Record screen

    private func actions(_ bench: RecordBench) -> AppRecordingActions {
        // Long limits: only the cancel can end the wait.
        AppRecordingActions(
            recorder: bench.recorder, requests: requests, queueTranscription: { _ in },
            limits: .init(take: .seconds(30), start: .seconds(30), step: .milliseconds(5))
        )
    }

    /// Cancelled while the waveform is made ready, or while the microphone opens.
    @Test(arguments: [true, false]) func aCancelledStartIsNotReportedAsAccepted(beforeTheRecorder: Bool) async throws {
        let bench = RecordBench()
        await bench.follow()
        if beforeTheRecorder {
            await bench.recorder.holdRecentLevels()
        } else {
            await bench.recorder.holdStart()
            // As the real recorder answers a start that was discarded.
            await bench.recorder.fail(start: .superseded)
        }
        async let outcome = actions(bench).requestStart(audioOnly: nil)
        #expect(await becomesTrue { requests.pending != nil })
        let request = try #require(requests.take())
        let model = bench.model
        let screen = Task { requests.finish(request, await model.startFromOutside(audioOnly: nil)) }
        #expect(await eventually { await bench.recorder.isHolding })
        await model.cancelStart()
        // What the waveform waits for may stay away.
        if !beforeTheRecorder { await bench.recorder.release() }
        #expect(await outcome == .notShown)
        #expect(!requests.isUnderWay)
        #expect(await bench.recorder.status().phase == .idle)
        await bench.recorder.release()
        await screen.value
    }

    /// Another window's recording was first, and the recorder refuses this one.
    @Test func aStartThatTheRecorderRefusesIsDeclined() async {
        let bench = RecordBench()
        await bench.follow()
        await bench.recorder.isTaken(by: CaptureSessionID())
        #expect(await bench.model.startFromOutside(audioOnly: nil) == .declined)
    }

    /// The user starts one by hand right after the cancel, while the first still waited.
    @Test func aRecordingByHandIsNotTakenForTheCancelledStart() async throws {
        let bench = RecordBench()
        await bench.follow()
        await bench.recorder.holdRecentLevels()
        async let outcome = actions(bench).requestStart(audioOnly: nil)
        #expect(await becomesTrue { requests.pending != nil })
        let request = try #require(requests.take())
        let model = bench.model
        let first = Task { requests.finish(request, await model.startFromOutside(audioOnly: nil)) }
        #expect(await eventually { await bench.recorder.isHolding })
        await model.cancelStart()
        await model.startTapped()
        #expect(model.display.controls == .session)
        // Asked between the two it is not recording, and after them another one is.
        let answer = await outcome
        #expect(answer == .notShown || answer == .alreadyOpen(.recording), "\(answer)")
        await bench.recorder.release()
        await first.value
    }

    private func show(_ bench: RecordBench) throws -> UIWindow {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(
            rootView: RecordScreen(model: bench.model)
                .environment(NeedsAttentionModel(services: bench.services))
                .environment(bench.services).environment(bench.preferences).environment(requests)
                .environment(\.scenePhase, .active)
        )
        window.isHidden = false
        return window
    }

    @Test func theRecordScreenStartsOnlyAfterTheUnlock() async throws {
        let bench = RecordBench()
        cover.access = .locked
        guard case .waitsForUnlock = requests.submit(audioOnly: true) else { return #expect(Bool(false)) }
        let window = try show(bench)
        defer { window.isHidden = true }
        // The screen is up and has done its first work.
        #expect(await eventually { await bench.recorder.isFollowed })
        #expect(await bench.recorder.calls.isEmpty)

        cover.access = .open
        #expect(await eventually { await bench.recorder.calls == ["start"] })
        #expect(await bench.recorder.startOptions.map(\.audioOnly) == [true])
    }

    /// A new screen has not heard from the recorder yet.
    @Test func aStartFromOutsideAsksTheRecorderFirst() async {
        let bench = RecordBench()
        await bench.recorder.set(RecorderStatus(phase: .recording, sessionID: CaptureSessionID(), audioArriving: true))
        #expect(await bench.model.startFromOutside(audioOnly: nil) == .declined)
        #expect(await bench.recorder.calls.isEmpty)
        #expect(bench.model.notice == nil)
    }

    @Test func aStartFromOutsideDoesNotChangeAStartThatWaitsForTheUser() async {
        let bench = RecordBench(reminderSeen: false)
        #expect(await bench.model.startFromOutside(audioOnly: true) == .waiting)
        #expect(bench.model.startStep == .reminder)
        #expect(await bench.model.startFromOutside(audioOnly: false) == .declined)
        await bench.model.acceptReminder()
        #expect(await bench.recorder.startOptions.map(\.audioOnly) == [true])
    }
}
