import AVCore
import Foundation
import Testing
@testable import AVCapture

@Suite(.timeLimit(.minutes(5))) struct InterruptionTests {
    @Test func aPauseStopsTheTimerAndMarksAGap() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1.5)
        try await recorder.pause()
        #expect(!bench.source.isDelivering)
        var status = await recorder.status()
        #expect(status.phase == .paused && !status.audioArriving && near(status.capturedDuration, 1.5))
        await bench.pass(recorder, seconds: 60)
        status = await recorder.status()
        #expect(near(status.capturedDuration, 1.5))
        #expect(status.warnings.isEmpty)
        #expect(await failure { () async throws(RecorderError) in try await recorder.pause() } == .invalidState(.paused))
        try await recorder.resume()
        #expect(await failure { () async throws(RecorderError) in try await recorder.resume() } == .invalidState(.recording))
        await bench.record(recorder, seconds: 1)
        try await recorder.pause()
        await bench.pass(recorder, seconds: 5)
        try await recorder.resume()
        await bench.record(recorder, seconds: 1)
        _ = try await recorder.stop()

        let entry = try #require(bench.library.saved.first)
        #expect(isPattern(entry.samples, seconds: 3.5))
        let gaps = entry.capture.gaps
        #expect(gaps.map(\.reason) == [.userPause, .userPause])
        #expect(near(gaps.first?.position, 1.5) && near(gaps.first?.duration, 60))
        #expect(near(gaps.last?.position, 2.5) && near(gaps.last?.duration, 5))
    }

    @Test func stopWhilePausedSavesWithoutATrailingGap() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        try await recorder.pause()
        await bench.pass(recorder, seconds: 9)
        #expect(try await recorder.stop().endReason == .stopped)
        #expect(bench.library.saved.first?.capture.gaps == [])
    }

    @Test func aResumeThatFailsStaysPausedAndCanBeRepeated() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        try await recorder.pause()
        bench.source.failNextOpens([.unavailable("busy")])
        #expect(await failure { () async throws(RecorderError) in try await recorder.resume() } == .startFailed("busy"))
        #expect(await recorder.status().phase == .paused)
        try await recorder.resume()
        await bench.record(recorder, seconds: 1)
        _ = try await recorder.stop()
        #expect(isPattern(bench.library.saved.first?.samples, seconds: 2))
    }

    @Test func anInterruptionPausesTellsAndResumes() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        var events = await recorder.eventStream().makeAsyncIterator()
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1.5)
        bench.source.send(.interruptionBegan)
        await recorder.settle()
        #expect(await events.next() == .interrupted)
        let status = await recorder.status()
        #expect(status.phase == .interrupted && !status.audioArriving)
        // Everything heard so far is on disk at once: the app may be suspended now.
        #expect(try near(bench.manifest(id).duration, 1.5))

        await bench.pass(recorder, seconds: 90)
        #expect(await recorder.status().phase == .interrupted)
        bench.source.send(.interruptionEnded(shouldResume: true))
        await recorder.settle()
        #expect(await recorder.status().phase == .recording)
        #expect(await recorder.status().audioArriving == false)
        await bench.record(recorder, seconds: 1)
        guard case .resumedAfterInterruption(let gap) = await events.next() else { Issue.record("not told"); return }
        #expect(near(gap, 90))
        _ = try await recorder.stop()
        let entry = try #require(bench.library.saved.first)
        #expect(isPattern(entry.samples, seconds: 2.5))
        #expect(entry.capture.gaps.count == 1 && entry.capture.gaps.first?.reason == .interruption)
        #expect(near(entry.capture.gaps.first?.position, 1.5) && near(entry.capture.gaps.first?.duration, 90))
        #expect(entry.capture.endReason == .stopped)
    }

    /// The microphone delivers its last audio while it closes. When the new phase is
    /// announced, that is on disk: the app may be suspended right after.
    @Test(arguments: [true, false]) func theLastAudioIsOnDiskBeforeThePhaseIsAnnounced(pause: Bool) async throws {
        let bench = Bench()
        let source = ClosingSource(bench.source)
        let recorder = bench.recorder(source: source)
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1.5)
        source.whileClosing = { bench.clock.advance(0.3); bench.source.deliver(seconds: 0.3) }
        let phase: RecorderPhase = pause ? .paused : .interrupted
        let stream = await recorder.statusStream()
        let onDisk = Task { () -> TimeInterval? in
            for await status in stream where status.phase == phase { return status.capturedDuration }
            return nil
        }
        if pause { try await recorder.pause() } else { bench.source.send(.interruptionBegan) }
        await recorder.settle()
        #expect(near(await onDisk.value, 1.8))
        #expect(try near(bench.manifest(id).duration, 1.8))
        #expect(await recorder.status().phase == phase)
    }

    /// Every status wakes the screens and the Live Activity. A pause is told, repeated once,
    /// and then nothing is sent until something changes, which is sent at once.
    @Test(arguments: [true, false]) func aLongPauseIsNotToldAgainAndAgain(pause: Bool) async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        let sent = Statuses(await recorder.statusStream())
        if pause { try await recorder.pause() } else { bench.source.send(.interruptionBegan) }
        await recorder.settle()
        for _ in 0..<(25 * 60 * 4) { await bench.pass(recorder, seconds: 0.25) }
        let phase: RecorderPhase = pause ? .paused : .interrupted
        #expect(await recorder.status().phase == phase)
        // Asked last, so that everything before it has arrived.
        await recorder.addMarker()
        try await until("the marker") { sent.all.last?.markers.count == 1 }
        #expect(sent.all.count { $0.phase == phase && $0.markers.isEmpty } == 2)

        // Less room, and then hardly any: told when it is found.
        for (bytes, warnings) in [(50_000_000_000, []), (1_000_000, [RecorderWarning.storageCritical])] as [(Int64, Set<RecorderWarning>)] {
            bench.storage.set(bytes)
            await bench.pass(recorder, seconds: 10)
            try await until("the room") { sent.all.last?.storage?.freeBytes == bytes }
            #expect(sent.all.last?.warnings == warnings)
        }
        try await recorder.discard()
        try await until("the end") { sent.all.last?.phase == .idle }
    }

    /// Everything a stream has delivered.
    private final class Statuses: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [RecorderStatus] = []
        private var task: Task<Void, Never>?
        var all: [RecorderStatus] { lock.withLock { seen } }

        init(_ stream: AsyncStream<RecorderStatus>) {
            task = Task { [weak self] in
                for await status in stream { self?.add(status) }
            }
        }

        deinit { task?.cancel() }
        private func add(_ status: RecorderStatus) { lock.withLock { seen.append(status) } }
    }

    /// The same when the user marks a moment while the microphone still closes.
    @Test func aMarkerDoesNotAnnounceThePauseEarly() async throws {
        let bench = Bench()
        let source = GatedSource(bench.source)
        let recorder = bench.recorder(source: source)
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1.5)
        let closing = source.holdNextClose()
        let stream = await recorder.statusStream()
        let announced = Task { () -> RecorderStatus? in
            for await status in stream where status.phase == .paused { return status }
            return nil
        }
        let pause = Task { try await recorder.pause() }
        try await until("the microphone closes") { closing.isReached }
        await recorder.addMarker()
        bench.clock.advance(0.3)
        bench.source.deliver(seconds: 0.3)
        closing.open()
        try await pause.value
        let status = try #require(await announced.value)
        #expect(near(status.capturedDuration, 1.8))
        #expect(status.markers.count == 1 && near(status.markers.first, 1.5))
        #expect(try near(bench.manifest(id).duration, 1.8))
    }

    /// The user taps Resume and the audio service does not answer. Resume does not wait
    /// for ever, and what the microphone picks up when it opens after all is not
    /// recorded: the screen has said "paused" all the time.
    @Test(arguments: [true, false]) func aResumeThatHangsIsGivenUp(interrupted: Bool) async throws {
        let bench = Bench()
        let source = GatedSource(bench.source)
        let recorder = bench.recorder(source: source)
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        if interrupted { bench.source.send(.interruptionBegan); await recorder.settle() } else { try await recorder.pause() }
        let phase: RecorderPhase = interrupted ? .interrupted : .paused

        let opening = source.holdNextOpen(then: { bench.source.send(.audio([Int16](repeating: 7, count: 4_800))) })
        let answer = Answer()
        let resume = Task { answer.error = await failure { () async throws(RecorderError) in try await recorder.resume() } }
        try await until("the microphone opens") { opening.isReached }
        bench.clock.advance(14)
        await recorder.tick()
        #expect(answer.error == nil)
        bench.clock.advance(1)
        await recorder.tick()
        try await until("an answer to Resume") { answer.error != nil }
        guard case .startFailed = answer.error else { Issue.record("\(String(describing: answer.error))"); return }
        #expect(await recorder.status().phase == phase)

        opening.open()
        await resume.value
        await recorder.settle()
        #expect(!bench.source.isDelivering)
        #expect(await recorder.status().phase == phase)

        // The next attempt works.
        try await recorder.resume()
        await bench.record(recorder, seconds: 1)
        _ = try await recorder.stop()
        let entry = try #require(bench.library.saved.first)
        #expect(isPattern(entry.samples, seconds: 2))
        #expect(entry.capture.gaps.map(\.reason) == [interrupted ? .interruption : .userPause])
        #expect(near(entry.capture.gaps.first?.duration, 15))
    }

    enum EndOfAResume: CaseIterable, Sendable { case stop, pause }

    /// The user taps Resume, and Pause or Stop before the microphone is open. The screen has
    /// never said that the recording goes on, so what is picked up meanwhile is not recorded.
    @Test(arguments: [true, false], EndOfAResume.allCases)
    func whatAnAbandonedResumePicksUpIsNotRecorded(interrupted: Bool, end: EndOfAResume) async throws {
        // Pause is refused while it is paused already.
        if !interrupted, end == .pause { return }
        let bench = Bench()
        let source = GatedSource(bench.source)
        let recorder = bench.recorder(source: source)
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        if interrupted { bench.source.send(.interruptionBegan); await recorder.settle() } else { try await recorder.pause() }
        bench.clock.advance(5)

        let opening = source.holdNextOpen(then: { bench.source.send(.audio([Int16](repeating: 7, count: 4_800))) })
        let resume = Task { _ = await failure { () async throws(RecorderError) in try await recorder.resume() } }
        try await until("the microphone opens") { opening.isReached }
        let ending = Task {
            switch end {
            case .stop: _ = try await recorder.stop()
            case .pause: try await recorder.pause()
            }
        }
        try await until("the end of Resume") { await recorder.status().phase == (end == .stop ? .stopping : .paused) || resume.isCancelled }
        opening.open()
        try await ending.value
        await resume.value
        await recorder.settle()
        if end == .pause {
            bench.clock.advance(5)
            try await recorder.resume()
            await bench.record(recorder, seconds: 1)
            _ = try await recorder.stop()
        }
        let entry = try #require(bench.library.saved.first)
        #expect(isPattern(entry.samples, seconds: end == .stop ? 1 : 2))
        #expect(entry.capture.gaps.map(\.reason) == (end == .stop ? [] : [.interruption]))
        if end == .pause { #expect(near(entry.capture.gaps.first?.duration, 10)) }
    }

    /// A route change opens the microphone again while the recording goes on. What is heard
    /// then was recorded for the user to see, also when Pause comes in between.
    @Test func whatARebuiltMicrophonePicksUpBeforeAPauseIsKept() async throws {
        let bench = Bench()
        let source = GatedSource(bench.source)
        let recorder = bench.recorder(source: source)
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        let opening = source.holdNextOpen(then: { bench.source.send(.audio([Int16](repeating: 7, count: 4_800))) })
        bench.source.send(.inputChanged(nil, needsReopen: true))
        try await until("the microphone opens") { opening.isReached }
        let pause = Task { try await recorder.pause() }
        try await Task.sleep(for: .milliseconds(20))
        opening.open()
        try await pause.value
        _ = try await recorder.stop()
        #expect(bench.library.saved.first?.samples.count == 52_800)
    }

    /// The microphone's jobs run one after the other, also across recordings. While an
    /// earlier one still closes, the next recording has not begun, so the late end of
    /// that closing cannot touch it.
    @Test func aRecordingWaitsForTheMicrophoneOfTheOneBefore() async throws {
        let bench = Bench()
        let source = GatedSource(bench.source)
        let recorder = bench.recorder(source: source)
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        let closing = source.holdNextClose()
        let time = Task { while !Task.isCancelled { bench.clock.advance(1); try? await Task.sleep(for: .milliseconds(1)) } }
        try await recorder.pause()
        _ = try await recorder.stop()
        time.cancel()
        await time.value

        let start = Task { try await recorder.start(RecordingOptions()) }
        try await until("the second start") { await recorder.status().phase == .starting }
        #expect(bench.source.openCount == 1)
        closing.open()
        _ = try await start.value
        #expect(bench.source.openCount == 2)
        await bench.record(recorder, seconds: 1)
        try await recorder.pause()
        _ = try await recorder.stop()
        let second = SyntheticAudioSource.samples(48_000..<96_000)
        #expect(bench.library.saved.count == 2 && bench.library.saved.contains { $0.samples == second })
    }

    /// A microphone that hangs while closing must not hide the interruption.
    @Test func anInterruptionIsAnnouncedWhenTheMicrophoneDoesNotClose() async throws {
        let bench = Bench()
        let source = HangingSource(hangsOnOpen: false)
        let recorder = bench.recorder(source: source)
        var events = await recorder.eventStream().makeAsyncIterator()
        _ = try await recorder.start(RecordingOptions())
        source.inner.deliver(seconds: 1)
        source.inner.send(.interruptionBegan)
        try await until("the interruption") { await recorder.tick(); return await recorder.status().phase == .interrupted }
        #expect(await recorder.status().audioArriving == false)
        bench.clock.advance(1)
        await recorder.tick()
        #expect(await events.next() == .interrupted)
    }

    @Test func aRefusedReopeningIsTriedAgain() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        bench.source.send(.interruptionBegan)
        bench.source.failNextOpens([.unavailable("in background"), .unavailable("in background")])
        bench.source.send(.interruptionEnded(shouldResume: true))
        await recorder.settle()
        #expect(await recorder.status().phase == .interrupted)
        await bench.pass(recorder, seconds: 5)
        #expect(await recorder.status().phase == .interrupted)
        await bench.pass(recorder, seconds: 5)
        #expect(await recorder.status().phase == .recording)
        await bench.record(recorder, seconds: 1)
        _ = try await recorder.stop()
        #expect(isPattern(bench.library.saved.first?.samples, seconds: 2))
    }

    @Test func withoutTheSystemsAdviceItWaitsForTheUser() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        bench.source.send(.interruptionBegan)
        bench.source.send(.interruptionEnded(shouldResume: false))
        await bench.pass(recorder, seconds: 30)
        #expect(await recorder.status().phase == .interrupted)
        #expect(bench.source.openCount == 1)
        await recorder.applicationDidBecomeActive()
        await recorder.settle()
        #expect(await recorder.status().phase == .recording)
    }

    /// The one try at the return comes just before the call ends, and the system never says
    /// that it is over.
    @Test func aTryThatFailsAtTheReturnIsRepeated() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        bench.source.send(.interruptionBegan)
        await recorder.settle()
        bench.source.failNextOpens([.unavailable("a call")])
        await recorder.applicationDidBecomeActive()
        await recorder.settle()
        #expect(await recorder.status().phase == .interrupted)
        await bench.pass(recorder, seconds: 4)
        #expect(await recorder.status().phase == .interrupted)
        await bench.pass(recorder, seconds: 1.1)
        #expect(await recorder.status().phase == .recording)
        await bench.record(recorder, seconds: 1)
        _ = try await recorder.stop()
        #expect(isPattern(bench.library.saved.first?.samples, seconds: 2))
        #expect(bench.library.saved.first?.capture.gaps.map(\.reason) == [.interruption])
    }

    /// The user looks at the app during a long call: six tries in half a minute, and no more.
    /// Looking again when the call is over brings the recording back.
    @Test(arguments: [5, 6]) func theTriesAfterAReturnEnd(failures: Int) async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        bench.source.send(.interruptionBegan)
        await recorder.settle()
        // After these the microphone would open, so another try would show.
        bench.source.failNextOpens(Array(repeating: .unavailable("a call"), count: failures))
        await recorder.applicationDidBecomeActive()
        await recorder.settle()
        // Each a little late, as in real life.
        for _ in 0..<60 { await bench.pass(recorder, seconds: 5.1) }
        #expect(await recorder.status().phase == (failures < 6 ? .recording : .interrupted))
        #expect(bench.source.openCount == (failures < 6 ? 2 : 1))
        if failures == 6 {
            await recorder.applicationDidBecomeActive()
            await recorder.settle()
            #expect(await recorder.status().phase == .recording)
        }
        try await recorder.discard()
    }

    /// What the system has allowed stays allowed when the app comes to the screen.
    @Test(arguments: [true, false]) func openingTheAppKeepsTheRepeatedTries(reset: Bool) async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        bench.source.send(.interruptionBegan)
        await recorder.settle()
        bench.source.failNextOpens(Array(repeating: .unavailable("not yet"), count: 3))
        bench.source.send(reset ? .mediaServicesReset : .interruptionEnded(shouldResume: true))
        await bench.pass(recorder, seconds: 0)
        await recorder.applicationDidBecomeActive()
        await recorder.settle()
        await bench.pass(recorder, seconds: 5)
        #expect(await recorder.status().phase == .interrupted)
        await bench.pass(recorder, seconds: 5)
        #expect(await recorder.status().phase == .recording)
    }

    @Test(arguments: [true, false]) func anInterruptionThatNeverEndsSavesAndEndsEarly(saveWorks: Bool) async throws {
        let bench = Bench()
        if !saveWorks { bench.library.failNext() }
        let recorder = bench.recorder()
        var events = await recorder.eventStream().makeAsyncIterator()
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1.5)
        bench.source.send(.interruptionBegan)
        await bench.pass(recorder, seconds: 29 * 60)
        #expect(await recorder.status().phase == .interrupted)
        await bench.pass(recorder, seconds: 61)
        #expect(await events.next() == .interrupted)
        let end = await events.next()
        if saveWorks {
            let entry = try #require(bench.library.saved.first)
            #expect(end == .endedEarly(StoppedRecording(recordingID: entry.id, duration: 1.5, endReason: .interruptionNotResumed)))
            #expect(isPattern(entry.samples, seconds: 1.5))
            #expect(entry.capture.endReason == .interruptionNotResumed)
            #expect(entry.capture.gaps.isEmpty)
        } else {
            guard case .endedEarlyUnsaved(id, .interruptionNotResumed, let technical)? = end else { Issue.record("\(String(describing: end))"); return }
            #expect(technical?.isEmpty == false)
            #expect(await recorder.recoverableCaptures().map(\.id) == [id])
            #expect(try await recorder.recover(id).endReason == .interruptionNotResumed)
        }
        #expect(await recorder.status() == .idle)
    }

    /// The app was suspended for hours and gets everything at once.
    @Test func anEndReportedMuchTooLateDoesNotStartTheMicrophoneAgain() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        var events = await recorder.eventStream().makeAsyncIterator()
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        bench.source.send(.interruptionBegan)
        await recorder.settle()
        bench.clock.advance(3 * 3600)
        bench.source.send(.interruptionEnded(shouldResume: true))
        await recorder.settle()
        #expect(await events.next() == .interrupted)
        guard case .endedEarly = await events.next() else { Issue.record("not ended"); return }
        #expect(bench.source.openCount == 1)
    }

    @Test func aRouteChangeKeepsRecordingOnTheNewInput() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        var events = await recorder.eventStream().makeAsyncIterator()
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        let headset = AudioInputDescriptor(name: "Headset", portType: "HeadsetMicrophone")
        bench.source.send(.inputChanged(headset, needsReopen: false))
        await bench.record(recorder, seconds: 1)
        #expect(await recorder.status().input == headset)
        #expect(await recorder.status().gaps.isEmpty)
        #expect(bench.source.openCount == 1)

        // Rebuilt without a real loss: no gap.
        bench.source.send(.inputChanged(headset, needsReopen: true))
        await recorder.settle()
        #expect(bench.source.openCount == 2)
        await bench.record(recorder, seconds: 1)
        #expect(await recorder.status().gaps.isEmpty)

        // Rebuilt with 0.8 s missing.
        bench.source.send(.inputChanged(headset, needsReopen: true))
        await recorder.settle()
        bench.clock.advance(0.8)
        await bench.record(recorder, seconds: 1)
        _ = try await recorder.stop()
        let entry = try #require(bench.library.saved.first)
        #expect(isPattern(entry.samples, seconds: 4))
        #expect(entry.capture.input == headset)
        #expect(entry.capture.gaps.map(\.reason) == [.routeChange])
        #expect(near(entry.capture.gaps.first?.position, 3) && near(entry.capture.gaps.first?.duration, 0.8))
        // A route change is nothing the user has to be told about.
        bench.source.send(.interruptionBegan)
        let last = Task { await events.next() }
        last.cancel()
        #expect(await last.value == nil)
    }

    /// The real microphone delivers its first buffers before `open` has returned,
    /// and the rest of the old engine's audio while it is being replaced.
    @Test func audioThatArrivesWhileOpeningIsPlacedCorrectly() async throws {
        let bench = Bench()
        let source = EagerSource(bench.source)
        let recorder = bench.recorder(source: source)
        var events = await recorder.eventStream().makeAsyncIterator()
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)

        source.whileOpening = { bench.clock.advance(0.1); bench.source.deliver(seconds: 0.1) }
        bench.source.send(.interruptionBegan)
        await bench.pass(recorder, seconds: 60)
        bench.source.send(.interruptionEnded(shouldResume: true))
        await recorder.settle()
        #expect(await events.next() == .interrupted)
        guard case .resumedAfterInterruption(let gap) = await events.next() else { Issue.record("not told"); return }
        #expect(near(gap, 60))

        // The tail of the old engine, then half a second without sound.
        source.whileOpening = { bench.clock.advance(0.1); bench.source.deliver(seconds: 0.1); bench.clock.advance(0.5) }
        bench.source.send(.inputChanged(nil, needsReopen: true))
        await recorder.settle()
        await bench.record(recorder, seconds: 1)

        // Interrupted again before it was even open.
        try await recorder.pause()
        source.whileOpening = { bench.source.send(.interruptionBegan) }
        try await recorder.resume()
        await recorder.settle()
        #expect(await recorder.status().phase == .interrupted)
        #expect(!bench.source.isDelivering)

        _ = try await recorder.stop()
        let entry = try #require(bench.library.saved.first)
        #expect(isPattern(entry.samples, seconds: 2.2))
        #expect(entry.capture.gaps.map(\.reason) == [.interruption, .routeChange])
        #expect(near(entry.capture.gaps.last?.position, 1.2) && near(entry.capture.gaps.last?.duration, 0.5))
    }

    @Test func aMediaServicesResetRebuildsAndContinues() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        bench.source.send(.mediaServicesReset)
        await recorder.settle()
        #expect(bench.source.openCount == 2)
        bench.clock.advance(0.2)
        await bench.record(recorder, seconds: 1)
        _ = try await recorder.stop()
        let entry = try #require(bench.library.saved.first)
        #expect(isPattern(entry.samples, seconds: 2))
        #expect(entry.capture.gaps.count == 1 && near(entry.capture.gaps.first?.duration, 0.2))
    }

    /// The service that would have said that the interruption is over is gone.
    @Test func aMediaServicesResetEndsAnInterruptionButNotAPause() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        bench.source.send(.interruptionBegan)
        await bench.pass(recorder, seconds: 10)
        #expect(await recorder.status().phase == .interrupted)
        bench.source.send(.mediaServicesReset)
        await bench.pass(recorder, seconds: 1)
        #expect(await recorder.status().phase == .recording)
        await bench.record(recorder, seconds: 1)

        try await recorder.pause()
        bench.source.send(.mediaServicesReset)
        await bench.pass(recorder, seconds: 10)
        #expect(await recorder.status().phase == .paused)
        #expect(bench.source.openCount == 2)
        _ = try await recorder.stop()
        let entry = try #require(bench.library.saved.first)
        #expect(isPattern(entry.samples, seconds: 2))
        #expect(entry.capture.gaps.map(\.reason) == [.interruption] && near(entry.capture.gaps.first?.duration, 11))
    }

    @Test func aLostMicrophoneIsReopenedOrTheRecordingEnds() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        var events = await recorder.eventStream().makeAsyncIterator()
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        bench.source.send(.failed("gone"))
        await recorder.settle()
        #expect(await recorder.status().phase == .recording)
        await bench.record(recorder, seconds: 1)

        bench.source.failNextOpens(Array(repeating: .unavailable("gone"), count: 100))
        bench.source.send(.failed("gone"))
        await recorder.settle()
        #expect(await recorder.status().phase == .interrupted)
        for _ in 0..<5 { await bench.pass(recorder, seconds: 5) }
        #expect(await events.next() == .interrupted)
        guard case .resumedAfterInterruption = await events.next() else { Issue.record("not resumed"); return }
        #expect(await events.next() == .interrupted)
        guard case .endedEarly(let recording) = await events.next() else { Issue.record("not ended"); return }
        #expect(recording.endReason == .inputLost)
        #expect(isPattern(bench.library.saved.first?.samples, seconds: 2))
    }

    @Test func aStalledMicrophoneWarnsAndTheRecordingGoesOn() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        await bench.pass(recorder, seconds: 1.5)
        #expect(await recorder.status().audioArriving)
        await bench.pass(recorder, seconds: 1)
        var status = await recorder.status()
        #expect(status.phase == .recording && !status.audioArriving && status.warnings == [.noAudioArriving])
        await bench.pass(recorder, seconds: 7.5)
        await bench.record(recorder, seconds: 1)
        status = await recorder.status()
        #expect(status.audioArriving && status.warnings.isEmpty)
        #expect(status.gaps.map(\.reason) == [.unknown])
        #expect(near(status.gaps.first?.duration, 10))
    }

    @Test func aMicrophoneThatDeliversNothingFromTheStartWarns() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        _ = try await recorder.start(RecordingOptions())
        #expect(await recorder.status().audioArriving == false)
        await bench.pass(recorder, seconds: 2)
        #expect(await recorder.status().warnings == [.noAudioArriving])
    }

    @Test func pausingDuringAnInterruptionLeavesTheResumeToTheUser() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        bench.source.send(.interruptionBegan)
        await recorder.settle()
        try await recorder.pause()
        bench.source.send(.interruptionEnded(shouldResume: true))
        await bench.pass(recorder, seconds: 3600)
        #expect(await recorder.status().phase == .paused)
        try await recorder.resume()
        await bench.record(recorder, seconds: 1)
        let gaps = await recorder.status().gaps
        #expect(gaps.map(\.reason) == [.interruption] && near(gaps.first?.duration, 3600))
    }

    /// Everything that was sent until the recording ends, which a full disk brings about.
    private func eventsToTheEnd(
        _ events: AsyncStream<RecorderEvent>, _ bench: Bench, _ recorder: CaptureRecorder
    ) async -> [RecorderEvent] {
        bench.disk.failAllWrites(ENOSPC)
        await bench.record(recorder, seconds: 2)
        var sent: [RecorderEvent] = []
        for await event in events {
            if case .endedEarly = event { break }
            sent.append(event)
        }
        return sent
    }

    /// Also when the microphone reopened by itself and nothing has arrived from it yet.
    @Test(arguments: [false, true]) func aResumeAfterTheUsersPauseIsNotAnInterruptionThatEnded(reopened: Bool) async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        let events = await recorder.eventStream()
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        bench.source.send(.interruptionBegan)
        await recorder.settle()
        if reopened {
            await bench.pass(recorder, seconds: 5)
            bench.source.send(.interruptionEnded(shouldResume: true))
            await recorder.settle()
            #expect(await recorder.status().phase == .recording)
        }
        try await recorder.pause()
        await bench.pass(recorder, seconds: 5)
        try await recorder.resume()
        await bench.record(recorder, seconds: 1)
        #expect(await eventsToTheEnd(events, bench, recorder) == [.interrupted, .interruptionEndedByPause])
    }

    /// The pause comes while the interrupted microphone still closes: nobody has been told
    /// yet, and "it resumes by itself" would be wrong now.
    @Test func aPauseBeforeTheInterruptionIsToldLeavesItUntold() async throws {
        let bench = Bench()
        let source = GatedSource(bench.source)
        let recorder = bench.recorder(source: source)
        let events = await recorder.eventStream()
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        let closing = source.holdNextClose()
        bench.source.send(.interruptionBegan)
        try await until("the microphone closes") { closing.isReached }
        let pause = Task { try await recorder.pause() }
        try await until("the pause is taken") { await recorder.status().phase == .paused }
        closing.open()
        try await pause.value
        await bench.pass(recorder, seconds: 5)
        try await recorder.resume()
        await bench.record(recorder, seconds: 1)
        #expect(try bench.manifest(id).gaps.map(\.reason) == [.interruption])
        #expect(await eventsToTheEnd(events, bench, recorder) == [])
    }

    enum EndByUser: CaseIterable, Sendable { case stop, discard }

    private func end(_ recorder: CaptureRecorder, by end: EndByUser) async throws {
        if end == .stop { _ = try await recorder.stop() } else { try await recorder.discard() }
    }

    /// What was told about the interruption stops being true, so that the notification goes.
    @Test(arguments: EndByUser.allCases)
    func stopAndDiscardEndAToldInterruption(_ how: EndByUser) async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        let events = await recorder.eventStream()
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        bench.source.send(.interruptionBegan)
        await recorder.settle()
        try await end(recorder, by: how)
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        #expect(await eventsToTheEnd(events, bench, recorder) == [.interrupted, .interruptionEndedByPause])
    }

    /// Nobody has heard of it yet, and after the user's Stop nobody must.
    @Test(arguments: EndByUser.allCases)
    func stopAndDiscardLeaveAnUntoldInterruptionUntold(_ how: EndByUser) async throws {
        let bench = Bench()
        let source = GatedSource(bench.source)
        let recorder = bench.recorder(source: source)
        let events = await recorder.eventStream()
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        let closing = source.holdNextClose()
        bench.source.send(.interruptionBegan)
        try await until("the microphone closes") { closing.isReached }
        let ending = Task { try await end(recorder, by: how) }
        try await until("the end is taken") { [.stopping, .cancelling].contains(await recorder.status().phase) }
        closing.open()
        try await ending.value
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        #expect(await eventsToTheEnd(events, bench, recorder) == [])
    }

    @Test func aMarkFromOutsideIsMadeOnlyWhileRecording() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        #expect(await recorder.markIfRecording() == .notMarked(.idle))
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        guard case .marked(let position) = await recorder.markIfRecording() else { Issue.record("not marked"); return }
        #expect(near(position, 1))
        try await recorder.pause()
        #expect(await recorder.markIfRecording() == .notMarked(.paused))
        try await recorder.resume()
        await bench.record(recorder, seconds: 1)
        // The call is in, but the recorder has not taken it from the queue yet.
        bench.source.send(.interruptionBegan)
        #expect(await recorder.markIfRecording() == .notMarked(.interrupted))
        #expect(try bench.manifest(id).markers == [position])
    }

    /// Writing the marker finds the disk full. It is confirmed when what is saved has it.
    @Test(arguments: [true, false]) func aMarkOnAFullDiskIsConfirmedOnlyWhenItIsSaved(hasAudio: Bool) async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        let events = await recorder.eventStream()
        _ = try await recorder.start(RecordingOptions())
        if hasAudio { await bench.record(recorder, seconds: 1) }
        bench.disk.failManifests([ENOSPC])
        let result = await recorder.markIfRecording()
        for await event in events {
            if case .endedEarly = event { break }
            if case .endedEarlyUnsaved = event { break }
        }
        if hasAudio {
            let saved = try #require(bench.library.saved.first)
            #expect(result == .marked(try #require(saved.capture.markers.first)))
        } else {
            #expect(result == .endedUnsaved)
            #expect(bench.library.saved.isEmpty)
        }
    }

    /// Audio is dropped only when the disk hangs for a minute, and then it shows.
    @Test func theQueueIsBoundedAndKeepsTheOrder() {
        let clock = ManualClock()
        let inbox = AudioInbox(clock: clock, sampleLimit: 10)
        for value in 0..<4 { inbox.deliver(.audio([Int16](repeating: Int16(value), count: 4))) }
        inbox.deliver(.interruptionBegan)
        var heard: [Int16] = []
        var interruptions = 0
        while let item = inbox.next() {
            if case .audio(let samples) = item.event { heard += samples } else { interruptions += 1 }
        }
        #expect(heard == [0, 0, 0, 0, 1, 1, 1, 1])
        #expect(interruptions == 1)
    }

    /// Two threads deliver at the same time: the audio thread, and the one that hears
    /// of an interruption. The queue's order and its times must agree.
    @Test func arrivalTimesFollowTheOrderOfTheQueue() async throws {
        let clock = InterposingClock()
        let inbox = AudioInbox(clock: clock)
        let second = DispatchSemaphore(value: 0)
        // The other thread comes right after the first one has read the clock.
        clock.afterFirstReading = {
            Thread.detachNewThread { inbox.deliver(.interruptionBegan); second.signal() }
            _ = second.wait(timeout: .now() + 0.2)
        }
        inbox.deliver(.audio([1]))
        var arrivals: [TimeInterval] = []
        try await until("both deliveries") {
            while let item = inbox.next() { arrivals.append(item.arrival) }
            return arrivals.count == 2
        }
        #expect(arrivals == [1, 2])
    }
}

private final class Answer: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: RecorderError?
    var error: RecorderError? { get { lock.withLock { stored } } set { lock.withLock { stored = newValue } } }
}

/// Counts its readings, and lets something happen right after the first.
private final class InterposingClock: CaptureClock, @unchecked Sendable {
    private let lock = NSLock()
    private var readings: TimeInterval = 0
    var afterFirstReading: () -> Void = {}
    func date() -> Date { ManualClock.start }
    func seconds() -> TimeInterval {
        let reading = lock.withLock { readings += 1; return readings }
        if reading == 1 { afterFirstReading() }
        return reading
    }
    func sleep(for seconds: TimeInterval) async throws {}
}

/// Does something in the middle of `open`, after the source is open.
private final class EagerSource: AudioSource, @unchecked Sendable {
    let inner: SyntheticAudioSource
    var whileOpening: () -> Void = {}
    init(_ inner: SyntheticAudioSource) { self.inner = inner }

    func open(deliver: @escaping @Sendable (AudioSourceEvent) -> Void) async throws(AudioSourceError) -> AudioInputDescriptor? {
        let input = try await inner.open(deliver: deliver)
        whileOpening()
        whileOpening = {}
        return input
    }
    func close() async { await inner.close() }
    func shutDown() async { await inner.shutDown() }
}

/// Does something in the middle of `close`, before the source is closed.
private final class ClosingSource: AudioSource, @unchecked Sendable {
    let inner: SyntheticAudioSource
    var whileClosing: () -> Void = {}
    init(_ inner: SyntheticAudioSource) { self.inner = inner }

    func open(deliver: @escaping @Sendable (AudioSourceEvent) -> Void) async throws(AudioSourceError) -> AudioInputDescriptor? {
        try await inner.open(deliver: deliver)
    }
    func close() async {
        whileClosing()
        whileClosing = {}
        await inner.close()
    }
    func shutDown() async { await inner.shutDown() }
}

@Suite(.timeLimit(.minutes(5))) struct StorageTests {
    @Test func aFullDeviceRefusesTheStart() async throws {
        let bench = Bench()
        bench.storage.set(200_000_000)
        let recorder = bench.recorder()
        #expect(await failure { () async throws(RecorderError) in try await recorder.start(RecordingOptions()) } == .storageFull)
        #expect(await recorder.status() == .idle)
        #expect(bench.source.openCount == 0)
        // Not knowing is no reason to refuse.
        bench.storage.set(nil)
        _ = try await recorder.start(RecordingOptions())
        #expect(await recorder.status().storage == nil)
    }

    @Test func storageIsEstimatedAndWarnedAboutButNeverEndsARecording() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        _ = try await recorder.start(RecordingOptions())
        #expect(await recorder.status().warnings.isEmpty)
        // 112,000 bytes per second: 96,000 raw and 16,000 encoded.
        bench.storage.set(200_000_000 + 112_000 * 3600)
        await bench.record(recorder, seconds: 10.1)
        var status = await recorder.status()
        #expect(near(status.storage?.remainingRecordingTime, 3600))
        #expect(status.warnings == [.storageLow])
        bench.storage.set(200_000_000 + 112_000 * 600)
        await bench.record(recorder, seconds: 10.1)
        #expect(await recorder.status().warnings == [.storageCritical])
        bench.storage.set(0)
        await bench.record(recorder, seconds: 10.1)
        status = await recorder.status()
        #expect(status.phase == .recording && status.storage?.remainingRecordingTime == 0)
        bench.storage.set(100_000_000_000)
        await bench.record(recorder, seconds: 10.1)
        #expect(await recorder.status().warnings.isEmpty)
    }

    @Test func aFullDiskEndsTheRecordingAndSavesWhatWasCommitted() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        var events = await recorder.eventStream().makeAsyncIterator()
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 3)
        let committed = await recorder.status().capturedDuration
        let attempts = bench.disk.writeAttempts
        bench.disk.failAllWrites(ENOSPC)
        await bench.record(recorder, seconds: 3)
        guard case .endedEarly(let recording) = await events.next() else { Issue.record("not ended"); return }
        #expect(recording.endReason == .storageFull)
        #expect(near(recording.duration, committed))
        #expect(isPattern(bench.library.saved.first?.samples, seconds: committed))
        // One failed write, no second try.
        #expect(bench.disk.writeAttempts == attempts + 1)
        #expect(await recorder.status() == .idle)
    }

    @Test func aFullDiskAtTheManifestAlsoEndsTheRecording() async throws {
        let bench = Bench()
        // A new piece each second, so that there is a manifest to write.
        let recorder = bench.recorder(configure: { $0.pieceDuration = 1 })
        var events = await recorder.eventStream().makeAsyncIterator()
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        bench.disk.failManifests([ENOSPC])
        await bench.record(recorder, seconds: 2)
        guard case .endedEarly(let recording) = await events.next() else { Issue.record("not ended"); return }
        #expect(recording.endReason == .storageFull)
        // The audio of that commit was on disk already and counts.
        #expect(isPattern(bench.library.saved.first?.samples, seconds: recording.duration))
        #expect(recording.duration > 1)
    }

    /// A marker writes the manifest between two commits. The audio that waits in memory
    /// may still fit into the open piece.
    @Test func aFullDiskAtAMarkerKeepsTheAudioThatWaits() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        var events = await recorder.eventStream().makeAsyncIterator()
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1.5)
        #expect(try bench.manifest(id).duration < 1.5)
        bench.disk.failManifests([ENOSPC])
        await recorder.addMarker()
        guard case .endedEarly(let recording) = await events.next() else { Issue.record("not ended"); return }
        #expect(recording.endReason == .storageFull)
        #expect(isPattern(bench.library.saved.first?.samples, seconds: 1.5))
        #expect(bench.library.saved.first?.capture.markers.count == 1)
    }

    @Test func aFailedWriteClosesThePieceAndLosesNothing() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 2)
        bench.disk.failWrites([EIO])
        await bench.record(recorder, seconds: 2)
        let status = await recorder.status()
        #expect(status.phase == .recording && status.warnings == [.writeFailed])
        #expect(try bench.manifest(id).pieces.map(\.state) == [.closed, .open])

        // The same is true for a crash at this point.
        let copy = Bench()
        try FileManager.default.createDirectory(at: copy.root, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: bench.directories.captures, to: copy.directories.captures)
        let committed = await recorder.status().capturedDuration
        _ = try await copy.recorder().recover(id)
        #expect(isPattern(copy.library.saved.first?.samples, seconds: committed))

        _ = try await recorder.stop()
        #expect(isPattern(bench.library.saved.first?.samples, seconds: 4))
    }

    @Test func aDiskThatKeepsFailingEndsTheRecordingWithoutALoop() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        var events = await recorder.eventStream().makeAsyncIterator()
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 2)
        let committed = await recorder.status().capturedDuration
        let attempts = bench.disk.writeAttempts
        bench.disk.failAllWrites(EIO)
        await bench.record(recorder, seconds: 5)
        guard case .endedEarly(let recording) = await events.next() else { Issue.record("not ended"); return }
        #expect(near(recording.duration, committed))
        #expect(bench.disk.writeAttempts == attempts + 2)
        #expect(isPattern(bench.library.saved.first?.samples, seconds: committed))
    }

    /// Much audio in one write, as after a slow disk, and then ordinary seconds again,
    /// one of them through a failed write: every sample once.
    @Test func aLongStretchInOneWriteAndWhatFollowsAreAllThere() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        let id = try await recorder.start(RecordingOptions())
        bench.clock.advance(10)
        bench.source.deliver(seconds: 10)
        await recorder.settle()
        await bench.record(recorder, seconds: 2)
        bench.disk.failWrites([EIO])
        await bench.record(recorder, seconds: 2)
        #expect(await recorder.status().phase == .recording)
        _ = try await recorder.stop()
        #expect(!bench.exists(id))
        #expect(isPattern(bench.library.saved.first?.samples, seconds: 14))
    }

    @Test func aFailedManifestIsWrittenWithTheNextCommit() async throws {
        let bench = Bench()
        let recorder = bench.recorder(configure: { $0.pieceDuration = 1 })
        let id = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        bench.disk.failManifests([EIO])
        await bench.record(recorder, seconds: 4)
        #expect(await recorder.status().warnings == [.writeFailed])
        #expect(try near(bench.manifest(id).duration, await recorder.status().capturedDuration))
        _ = try await recorder.stop()
        #expect(isPattern(bench.library.saved.first?.samples, seconds: 5))
    }
}
