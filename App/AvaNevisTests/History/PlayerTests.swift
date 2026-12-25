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
