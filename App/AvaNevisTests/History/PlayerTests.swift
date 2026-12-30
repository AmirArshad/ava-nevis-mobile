import AVCapture
import AVCore
import AVFAudio
import Foundation
import Testing
@testable import AvaNevis

@Suite struct PlaybackTimelineTests {
    private let timeline = PlaybackTimeline(sampleRate: 48_000, frameCount: 480_000)

    @Test func seeksStayInsideTheFile() {
        #expect(timeline.frame(at: -3) == 0)
        #expect(timeline.frame(at: 2.5) == 120_000)
        #expect(timeline.frame(at: 11) == 480_000)
        #expect(timeline.frame(at: .infinity) == 480_000)
        #expect(timeline.frame(at: .nan) == 0)
        #expect(PlaybackTimeline.empty.frame(at: 5) == 0)
    }

    @Test func thePositionNeverPassesWhatWasQueued() {
        #expect(timeline.position(anchor: 1000, played: 500, queuedEnd: 9000) == 1500)
        #expect(timeline.position(anchor: 1000, played: -20, queuedEnd: 9000) == 1000)
        #expect(timeline.position(anchor: 1000, played: 50_000, queuedEnd: 9000) == 9000)
    }

    @Test func fasterPlaybackKeepsMoreReady() {
        let buffering = PlaybackBuffering(chunk: 0.25, ahead: 2)
        #expect(buffering.wantsMore(queuedFrames: 95_999, sampleRate: 48_000, rate: 1))
        #expect(!buffering.wantsMore(queuedFrames: 96_000, sampleRate: 48_000, rate: 1))
        #expect(buffering.wantsMore(queuedFrames: 96_000, sampleRate: 48_000, rate: 2))
        #expect(PlaybackRate.clamp(9) == 2)
        #expect(PlaybackRate.clamp(.nan) == 1)
    }

    @Test func systemNoticesAreRead() {
        let began: [AnyHashable: Any] = [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        #expect(PlaybackSessionEvent(interruption: began) == .interrupted)
        let ended: [AnyHashable: Any] = [
            AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
            AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue,
        ]
        #expect(PlaybackSessionEvent(interruption: ended) == .interruptionEnded(shouldResume: true))
        func route(_ reason: AVAudioSession.RouteChangeReason) -> [AnyHashable: Any] { [AVAudioSessionRouteChangeReasonKey: reason.rawValue] }
        #expect(PlaybackSessionEvent(routeChange: route(.oldDeviceUnavailable)) == .outputRemoved)
        #expect(PlaybackSessionEvent(routeChange: route(.newDeviceAvailable)) == nil)
    }
}

@Suite struct PlaybackSessionTests {
    private final class Changes: @unchecked Sendable {
        private let lock = NSLock()
        private var _made: [Bool] = []
        var made: [Bool] { lock.withLock { _made } }
        func add(_ isActive: Bool) { lock.withLock { _made.append(isActive) } }
    }

    @Test func aRecordingKeepsThePlayerAwayFromTheSession() throws {
        let gate = AudioSessionGate()
        let changes = Changes()
        let session = SystemPlaybackSession(gate: gate) { changes.add($0) }
        try session.activate()
        #expect(changes.made == [true])

        gate.recordingBegins()
        #expect(throws: PlaybackFailure.recordingInProgress) { try session.activate() }
        session.deactivate()
        #expect(changes.made == [true], "neither changed nor closed under the recording")

        gate.recordingEnded()
        try session.activate()
        session.deactivate()
        #expect(changes.made == [true, true, false])
    }

    @Test func aFailureOfTheSystemIsPassedOn() {
        let session = SystemPlaybackSession(gate: AudioSessionGate()) { _ in throw PlaybackFailure.outputUnavailable }
        #expect(throws: PlaybackFailure.outputUnavailable) { try session.activate() }
        session.deactivate()
    }

    /// Interleaved 16-bit samples become one float channel each.
    @Test func samplesReachTheirChannels() throws {
        let stereo = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buffer = try #require(SystemPlaybackOutput.buffer([0, 16_384, -32_768, 32_767, 8_192, -8_192], format: stereo))
        #expect(buffer.frameLength == 3)
        let data = try #require(buffer.floatChannelData)
        #expect((0..<3).map { data[0][$0] } == [0, -1, 0.25])
        #expect((0..<3).map { data[1][$0] } == [0.5, 32_767 / 32_768, -0.25])

        let mono = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let single = try #require(SystemPlaybackOutput.buffer([1, 2, 3], format: mono))
        #expect(single.frameLength == 3)
        #expect((0..<3).map { single.floatChannelData![0][$0] * 32_768 } == [1, 2, 3])
    }
}

/// 1000 frames a second, buffers of 100 frames, half a second ahead.
@MainActor @Suite struct AudioPlayerEngineTests {
    private let output = OutputDouble()
    private let session = SessionDouble()
    private let recorder = RecorderDouble()
    private let file = URL(filePath: "/recording.opus")

    private func engine(_ decoder: CountingDecoder = CountingDecoder(frameCount: 2000)) -> AudioPlayerEngine {
        let output = output
        return AudioPlayerEngine(decoder: decoder, recorder: recorder, session: session,
                                 buffering: PlaybackBuffering(chunk: 0.1, ahead: 0.5), tick: .milliseconds(5)) { output }
    }

    private func now(_ engine: AudioPlayerEngine) async -> PlaybackSnapshot {
        for await snapshot in await engine.snapshots() { return snapshot }
        return PlaybackSnapshot()
    }

    @Test func playsInOrderWithBoundedBuffering() async throws {
        let engine = engine()
        try await engine.load(file)
        await engine.perform(.play)
        #expect(output.isRunning)
        #expect(output.queuedSamples == (0..<500).map { Int16($0) })
        output.play()
        #expect(await eventually { output.queuedSamples == (100..<600).map { Int16($0) } })
        #expect(await eventually { await now(engine).position == 0.1 })
    }

    @Test func seekingStartsAtTheExactFrameAndIgnoresOldBuffers() async throws {
        let engine = engine()
        try await engine.load(file)
        await engine.perform(.play)
        await engine.perform(.seek(1.234, number: 1))
        #expect(output.queuedSamples.first == 1234)
        #expect(output.queuedSamples.count == 500)
        // The dropped buffers report back; they must not count as played.
        try await Task.sleep(for: .milliseconds(20))
        #expect(output.queuedSamples.count == 500)
        #expect(await now(engine).position == 1.234)
        #expect(await now(engine).seek == 1)
        await engine.perform(.skip(-15))
        #expect(output.queuedSamples.first == 0)
    }

    @Test func pausingKeepsThePlaceAndGivesTheSessionBack() async throws {
        let engine = engine()
        try await engine.load(file)
        await engine.perform(.play)
        output.play(buffers: 3)
        await engine.perform(.pause)
        #expect(!output.isRunning)
        #expect(await now(engine).position == 0.3)
        #expect(session.calls == ["activate", "deactivate"])
        await engine.perform(.play)
        #expect(output.queuedSamples.first == 300)
    }

    @Test func theEndIsTheEndAndPlayStartsOver() async throws {
        let engine = engine(CountingDecoder(frameCount: 250))
        try await engine.load(file)
        await engine.perform(.play)
        #expect(output.queuedSamples.count == 250)
        output.play(buffers: 3)
        #expect(await eventually { await now(engine).phase == .ended })
        #expect(await now(engine).position == 0.25)
        #expect(session.calls == ["activate", "deactivate"])
        await engine.perform(.play)
        #expect(output.queuedSamples.first == 0)
        await engine.perform(.seek(99, number: 1))
        #expect(await now(engine).phase == .ended)
    }

    @Test func runningDryStartsAgainWhereTheSoundStopped() async throws {
        let engine = engine()
        try await engine.load(file)
        await engine.perform(.play)
        output.idle(frames: 5000)
        #expect(await now(engine).position <= 0.5)
        output.play(buffers: 5)
        #expect(await eventually { output.queuedSamples.first == 500 && output.playedFrames == 0 })
    }

    @Test func speedReachesTheOutput() async throws {
        let engine = engine()
        try await engine.load(file, rate: 1.5)
        await engine.perform(.play)
        #expect(output.rate == 1.5)
        #expect(output.queuedSamples.count == 800)
        await engine.perform(.rate(2))
        #expect(output.rate == 2)
        #expect(output.queuedSamples.count == 1000)
    }

    @Test func refusesWhileRecording() async throws {
        await recorder.set(.paused)
        let engine = engine()
        try await engine.load(file)
        await engine.perform(.play)
        #expect(await now(engine).problem == .recordingInProgress)
        #expect(!output.isRunning)
        #expect(session.calls.isEmpty)
    }

    @Test func aRecordingThatStartsStopsPlaybackAndKeepsItsSession() async throws {
        let engine = engine()
        try await engine.load(file)
        let watcher = Task { await engine.watchRecorder() }
        defer { watcher.cancel() }
        await engine.perform(.play)
        await recorder.set(.starting)
        #expect(await eventually { await now(engine).problem == .recordingInProgress })
        #expect(!output.isRunning)
        #expect(session.calls == ["activate"])
        await recorder.set(.idle)
        #expect(await eventually { await now(engine).problem == nil })
        #expect(!output.isRunning)
    }

    @Test func aRefusalGoesWhenTheMicrophoneLetsGoAfterTheRecorderSaidIdle() async throws {
        let engine = engine()
        try await engine.load(file)
        session.hold(true)
        await engine.perform(.play)
        try await Task.sleep(for: .milliseconds(30))
        #expect(await now(engine).problem == .recordingInProgress)
        session.hold(false)
        #expect(await eventually { await now(engine).problem == nil })
        #expect(!output.isRunning)
    }

    @Test func anAnswerFromBeforeTheRecordingEndedLeavesNoRefusal() async throws {
        let engine = engine()
        try await engine.load(file)
        await recorder.set(.recording)
        await recorder.holdStatus()
        let play = Task { await engine.perform(.play) }
        #expect(await eventually { await recorder.waiting == 1 })
        await recorder.set(.idle)
        await recorder.releaseStatus()
        await play.value
        #expect(await eventually { await now(engine).problem == nil })
    }

    @Test func interruptionsResumeOnlyWhenAskedTo() async throws {
        let engine = engine()
        try await engine.load(file)
        await engine.perform(.play)
        await engine.handle(.interrupted)
        #expect(!output.isRunning)
        await engine.handle(.interruptionEnded(shouldResume: true))
        #expect(output.isRunning)
        await engine.handle(.interrupted)
        await engine.perform(.pause)
        await engine.handle(.interruptionEnded(shouldResume: true))
        #expect(!output.isRunning)
        await engine.perform(.play)
        await engine.handle(.outputRemoved)
        #expect(!output.isRunning)
    }

    @Test func nothingResumesAfterTheMediaServicesWereReset() async throws {
        let engine = engine()
        try await engine.load(file)
        await engine.perform(.play)
        await engine.handle(.interrupted)
        await engine.handle(.servicesReset)
        await engine.handle(.interruptionEnded(shouldResume: true))
        #expect(!output.isRunning)
    }

    @Test func aSessionThatWasRefusedIsNotGivenBack() async throws {
        let engine = engine()
        try await engine.load(file)
        session.refuse(PlaybackFailure.outputUnavailable)
        await engine.perform(.play)
        #expect(await now(engine).phase == .paused)
        #expect(await now(engine).problem == .outputUnavailable)
        #expect(session.calls == ["activate"], "it was never taken, so it may be somebody else's")
    }

    @Test func aRecordingThatStartsWhilePlayWaitsKeepsTheSession() async throws {
        let engine = engine()
        try await engine.load(file)
        let watcher = Task { await engine.watchRecorder() }
        defer { watcher.cancel() }
        await recorder.holdStatus()
        let play = Task { await engine.perform(.play) }
        #expect(await eventually { await recorder.waiting == 1 })
        await recorder.set(.starting)
        #expect(await eventually { await now(engine).problem == .recordingInProgress })
        await recorder.releaseStatus()
        await play.value
        #expect(session.calls.isEmpty)
        #expect(await now(engine).phase == .paused)
        #expect(await now(engine).problem == .recordingInProgress)
    }

    @Test(arguments: [true, false])
    func aStopWhilePlayWaitsWins(byUser: Bool) async throws {
        let engine = engine()
        try await engine.load(file)
        await recorder.holdStatus()
        let play = Task { await engine.perform(.play) }
        #expect(await eventually { await recorder.waiting == 1 })
        if byUser { await engine.perform(.pause) } else { await engine.handle(.outputRemoved) }
        await recorder.releaseStatus()
        await play.value
        #expect(!output.isRunning)
        #expect(await now(engine).phase == .paused)
    }

    @Test func aPauseDuringAnInterruptionLastsBeyondIt() async throws {
        let engine = engine()
        try await engine.load(file)
        await engine.perform(.play)
        await recorder.holdStatus()
        let interruption = Task { await engine.handle(.interrupted) }
        #expect(await eventually { await recorder.waiting == 1 })
        let pause = Task { await engine.perform(.pause) }
        #expect(await eventually { await recorder.waiting == 2 })
        await recorder.releaseStatus()
        await interruption.value
        await pause.value
        await engine.handle(.interruptionEnded(shouldResume: true))
        #expect(!output.isRunning)
    }

    @Test func aHardwareChangeGoesOnFromWhereItWas() async throws {
        let engine = engine()
        try await engine.load(file)
        await engine.perform(.play)
        output.play(buffers: 3)
        output.changeHardware()
        #expect(await eventually { output.isRunning && output.queuedSamples.first == 300 })
        #expect(await now(engine).phase == .playing)
    }

    @Test func aHardwareChangeAtTheEndEndsPlayback() async throws {
        let engine = engine(CountingDecoder(frameCount: 250))
        try await engine.load(file)
        await engine.perform(.play)
        // Everything was heard, but the last buffer has not reported back.
        output.idle(frames: 250)
        output.changeHardware()
        #expect(await eventually(within: .seconds(2)) { await now(engine).phase == .ended })
        #expect(await now(engine).position == 0.25)
        #expect(session.calls == ["activate", "deactivate"])
    }

    @Test func aFileWithNothingToPlayEndsAtOnce() async throws {
        let engine = engine(CountingDecoder(frameCount: 0))
        try await engine.load(file)
        await engine.perform(.play)
        #expect(await now(engine).phase == .ended)
        #expect(!output.isRunning)
    }

    @Test func damagedAudioStopsWithAReason() async throws {
        let engine = engine(CountingDecoder(frameCount: 2000, failsAt: 600))
        try await engine.load(file)
        await engine.perform(.play)
        output.play(buffers: 2)
        #expect(await eventually { await now(engine).problem == .unreadable("broken") })
        #expect(!output.isRunning)
    }

    @Test func theModelIgnoresPositionsFromBeforeAJump() {
        let model = PlayerModel { AudioPlayerEngine(decoder: CountingDecoder(frameCount: 1), recorder: RecorderDouble()) }
        model.show([TranscriptSegment(start: 0, end: 5, text: "a"), TranscriptSegment(start: 5, end: 9, text: "b")])
        model.apply(PlaybackSnapshot(position: 0, duration: 9))
        #expect(model.cursor == nil)
        model.seek(to: 6)
        #expect(model.cursor?.index == 1)
        model.apply(PlaybackSnapshot(phase: .playing, position: 1, duration: 9, seek: 0))
        #expect(model.position == 6)
        model.apply(PlaybackSnapshot(phase: .playing, position: 6.1, duration: 9, seek: 1))
        #expect(model.position == 6.1)
        model.seek(to: 99)
        #expect(model.position == 9)
    }
}
