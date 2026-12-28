import AVCore
import AVIntents
import AppIntents
import Foundation
import Testing
@testable import AvaNevis

@MainActor
@Suite struct AppRecordingActionsTests {
    private actor Queue {
        private(set) var ids: [RecordingID] = []
        func add(_ recording: StoppedRecording) { ids.append(recording.recordingID) }
    }

    private let recorder = SystemRecorderDouble()
    private let requests = RecordingStartRequests()
    private let queue = Queue()

    private var actions: AppRecordingActions {
        AppRecordingActions(
            recorder: recorder, requests: requests,
            queueTranscription: { [queue] in await queue.add($0) },
            limits: .init(take: .milliseconds(150), start: .milliseconds(150), step: .milliseconds(5))
        )
    }

    private func recording(audio: Bool) -> RecorderStatus {
        RecorderStatus(phase: .recording, sessionID: CaptureSessionID(), capturedDuration: 3, audioArriving: audio)
    }

    @Test func aStartGoesToTheRecordScreenAndNeverToTheRecorder() async {
        async let outcome = actions.requestStart(audioOnly: true)
        #expect(await becomesTrue { requests.pending != nil })
        #expect(requests.take()?.audioOnly == true)
        await recorder.send(recording(audio: true))
        #expect(await outcome == .recording)
        #expect(await recorder.calls.isEmpty)
    }

    @Test func aRequestNobodyTakesIsWithdrawn() async {
        #expect(await actions.requestStart(audioOnly: nil) == .notShown)
        #expect(requests.pending == nil)
        #expect(requests.take() == nil)
    }

    @Test func theReminderOrThePermissionIsNotCalledRecording() async {
        async let outcome = actions.requestStart(audioOnly: nil)
        #expect(await becomesTrue { requests.take() != nil })
        #expect(await outcome == .waitingInApp)
    }

    @Test func anOpenMicrophoneWithoutAudioIsNotCalledRecording() async {
        async let outcome = actions.requestStart(audioOnly: nil)
        #expect(await becomesTrue { requests.take() != nil })
        await recorder.send(recording(audio: false))
        #expect(await outcome == .openWithoutAudio)
    }

    @Test func anOpenSessionIsLeftAlone() async {
        await recorder.send(RecorderStatus(phase: .paused, sessionID: CaptureSessionID()))
        #expect(await actions.requestStart(audioOnly: nil) == .alreadyOpen(.paused))
        #expect(requests.pending == nil)
    }

    @Test func stopSavesAndQueuesOnce() async throws {
        let stopped = try await actions.stop()
        #expect(await recorder.calls == ["stop"])
        #expect(await queue.ids == [stopped.recordingID])
    }

    @Test func aFailedStopQueuesNothingAndDiscardsNothing() async {
        await recorder.set(stop: .failure(.saveFailed("disk")))
        await #expect(throws: RecorderError.saveFailed("disk")) { try await actions.stop() }
        #expect(await recorder.calls == ["stop"])
        #expect(await queue.ids.isEmpty)
    }

    /// Every command in every state, on the real implementation.
    @Test(arguments: [RecorderPhase.idle, .starting, .recording, .paused, .interrupted, .stopping, .cancelling])
    func noCommandEverDiscardsOrStartsTheRecorder(_ phase: RecorderPhase) async {
        await recorder.send(RecorderStatus(phase: phase, sessionID: phase == .idle ? nil : CaptureSessionID()))
        let commands = RecordingCommands(actions)
        _ = await commands.start(audioOnly: nil)
        _ = try? await commands.pause()
        _ = try? await commands.resume {}
        _ = await commands.mark()
        _ = try? await commands.toggle {}
        _ = try? await commands.stop()
        let calls = await recorder.calls
        #expect(!calls.contains { $0.hasPrefix("discard") || $0 == "start" }, "\(calls)")
    }

    @Test func aMarkIsConfirmedOnlyWhenTheRecorderKeptIt() async {
        #expect(await actions.mark() == .notMarked(.idle))
        await recorder.send(recording(audio: true))
        #expect(await actions.mark() == .marked(3))
    }

    @Test func theShortcutsFitTheSystemsLimit() {
        #expect((1...10).contains(AvaNevisShortcuts.appShortcuts.count))
    }
}
