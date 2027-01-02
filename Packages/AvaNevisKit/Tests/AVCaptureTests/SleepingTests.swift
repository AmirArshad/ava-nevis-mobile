import AVCore
import Foundation
import Testing
@testable import AVCapture

/// When the recorder wakes. Here it ticks by itself, on the manual clock, and two sleep on
/// that clock: the ticker and the watch for a hung write.
@Suite(.timeLimit(.minutes(5))) struct SleepingTests {
    /// The watch and the storage check are put far away, so that only the deadlines of a
    /// phase and what changes wake the ticker.
    private func recorder(
        _ bench: Bench, source: (any AudioSource)? = nil, configure: (inout CaptureConfiguration) -> Void = { _ in }
    ) -> CaptureRecorder {
        bench.recorder(source: source) {
            $0.tickInterval = 0.25
            $0.watchdogInterval = 100_000
            $0.storageCheckInterval = 100_000
            configure(&$0)
        }
    }

    /// Lets time pass, a tick at a time, until both sleep long: nothing is under way.
    private func nap(_ bench: Bench) async throws {
        try await until("a long sleep") {
            let wakes = bench.clock.wakes
            if wakes.count == 2, wakes[0] > 100 { return true }
            bench.clock.advance(0.25)
            return false
        }
    }

    /// Whether the next one wakes within `soon`. The clock's sums are not exact.
    private func isDue(_ bench: Bench, within soon: TimeInterval = 0.25) -> Bool {
        (bench.clock.wakes.first ?? .infinity) <= soon + 0.001
    }

    /// Waits until the ticker is due within `soon`, and then lets `seconds` pass at once.
    private func pass(_ bench: Bench, _ seconds: TimeInterval, whenDueWithin soon: TimeInterval = 0.25) async throws {
        try await until("a short sleep") { isDue(bench, within: soon) }
        bench.clock.advance(seconds)
    }

    private func interrupt(_ recorder: CaptureRecorder, _ bench: Bench, _ interrupted: Bool) async throws {
        if interrupted { bench.source.send(.interruptionBegan) } else { try await recorder.pause() }
    }

    @Test func aQuietInterruptionSleepsUntilItsLimit() async throws {
        let bench = Bench()
        let recorder = recorder(bench)
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        bench.source.send(.interruptionBegan)
        try await nap(bench)
        bench.clock.advance(30 * 60)
        try await until("the end") { await recorder.status() == .idle }
        #expect(bench.library.saved.first?.capture.endReason == .interruptionNotResumed)
        #expect(isPattern(bench.library.saved.first?.samples, seconds: 1))
    }

    /// The room is still looked at, and a mark is still repeated a second later.
    @Test func aQuietPauseWakesForTheStorageAndAfterAMark() async throws {
        let bench = Bench()
        let recorder = recorder(bench) { $0.storageCheckInterval = 200 }
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        try await recorder.pause()
        try await nap(bench)
        bench.storage.set(0)
        bench.clock.advance(200)
        try await until("the warning") { await recorder.status().warnings == [.storageCritical] }

        try await nap(bench)
        var said = await recorder.statusStream().makeAsyncIterator()
        #expect(await said.next()?.markers.count == 0)
        await recorder.addMarker()
        #expect(await said.next()?.markers.count == 1)
        try await pass(bench, 1, whenDueWithin: 1)
        #expect(await said.next()?.markers.count == 1)
        try await recorder.discard()
    }

    /// The system says that the interruption is over, or the service that would say so is
    /// gone, while the ticker sleeps long. The first try fails.
    @Test(arguments: [true, false]) func theMicrophoneComesBackAfterALongSleep(reset: Bool) async throws {
        let bench = Bench()
        let recorder = recorder(bench)
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        bench.source.send(.interruptionBegan)
        try await nap(bench)
        bench.source.failNextOpens([.unavailable("not yet")])
        bench.source.send(reset ? .mediaServicesReset : .interruptionEnded(shouldResume: true))
        try await until("recording again") {
            bench.clock.advance(0.25)
            return await recorder.status().phase == .recording
        }
        #expect(bench.source.openCount == 2)
        // Recording is watched every tick.
        try await until("a short sleep") { isDue(bench) }
        try await recorder.discard()
    }

    /// The user comes back to the app while the ticker sleeps long. The tries that follow wake
    /// it, and when they are used up it sleeps long again.
    @Test(arguments: [true, false]) func theTriesAfterAReturnWakeTheTickerUntilTheyEnd(callEnds: Bool) async throws {
        let bench = Bench()
        let recorder = recorder(bench)
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        bench.source.send(.interruptionBegan)
        try await nap(bench)
        bench.source.failNextOpens(Array(repeating: .unavailable("a call"), count: callEnds ? 1 : 1000))
        await recorder.applicationDidBecomeActive()
        if callEnds {
            try await until("recording again") {
                bench.clock.advance(0.25)
                return await recorder.status().phase == .recording
            }
        } else {
            try await nap(bench)
            #expect(await recorder.status().phase == .interrupted)
        }
        #expect(bench.source.openCount == (callEnds ? 2 : 1))
        try await recorder.discard()
    }

    @Test(arguments: [true, false]) func aResumeThatHangsAfterALongSleepIsGivenUp(interrupted: Bool) async throws {
        let bench = Bench()
        let source = GatedSource(bench.source)
        let recorder = recorder(bench, source: source)
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        try await interrupt(recorder, bench, interrupted)
        try await nap(bench)
        let opening = source.holdNextOpen()
        defer { opening.open() }
        let resume = Task { await failure { () async throws(RecorderError) in try await recorder.resume() } }
        try await until("the microphone opens") { opening.isReached }
        try await pass(bench, 16)
        guard case .startFailed = await resume.value else { Issue.record("not given up"); return }
        #expect(await recorder.status().phase == (interrupted ? .interrupted : .paused))
        opening.open()
        try await recorder.discard()
    }

    /// An event that arrives inside an `open` waits for the next tick. A Resume that is given
    /// up must not leave it waiting for a long sleep to end.
    @Test func anEventHeldByAHangingResumeIsTakenAtTheNextTick() async throws {
        let bench = Bench()
        let source = GatedSource(bench.source)
        let recorder = recorder(bench, source: source)
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        try await recorder.pause()
        try await nap(bench)
        let opening = source.holdNextOpen()
        defer { opening.open() }
        let resume = Task { await failure { () async throws(RecorderError) in try await recorder.resume() } }
        try await until("the microphone opens") { opening.isReached }
        let headset = AudioInputDescriptor(name: "Headset", portType: "HeadsetMicrophone")
        bench.source.send(.inputChanged(headset, needsReopen: false))
        try await pass(bench, 16)
        _ = await resume.value
        try await until("the new input") {
            bench.clock.advance(0.25)
            return await recorder.status().input == headset
        }
        opening.open()
        try await recorder.discard()
    }

    @Test func aPauseDuringALongSleepIsAnnouncedWhenTheMicrophoneDoesNotClose() async throws {
        let bench = Bench()
        let source = GatedSource(bench.source)
        let recorder = recorder(bench, source: source)
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        bench.source.send(.interruptionBegan)
        try await nap(bench)
        let closing = source.holdNextClose()
        defer { closing.open() }
        var said = await recorder.statusStream().makeAsyncIterator()
        #expect(await said.next()?.phase == .interrupted)
        let pause = Task { try await recorder.pause() }
        try await until("the microphone closes") { closing.isReached }
        // Before the pause stops waiting for the microphone, which announces it too.
        try await pass(bench, 1.5)
        #expect(await said.next()?.phase == .paused)
        closing.open()
        try await pause.value
        try await recorder.discard()
    }

    /// With no write in flight the watch sleeps its whole limit, while the ticker goes on.
    @Test func withoutAWriteTheWatchSleepsItsWholeLimit() async throws {
        let bench = Bench()
        let recorder = recorder(bench)
        _ = try await recorder.start(RecordingOptions())
        try await until("both asleep") { bench.clock.wakes == [0.25, 100_000] }
        try await recorder.discard()
    }

    /// A write begins right after the watch has looked, and half a second later than that. It
    /// is reported when it is as old as the limit: the watch then sleeps only what is left.
    @Test func aWriteThatBeginsAfterTheWatchLookedIsReportedInTime() async throws {
        let bench = Bench()
        let hang = DispatchSemaphore(value: 0)
        // A test that fails half way must not leave the recorder's queue blocked.
        defer { hang.signal() }
        let isHanging = Hung()
        var files = bench.disk.operations
        let write = files.write
        files.write = { fd, bytes in
            if isHanging.once() { hang.wait() }
            return try write(fd, bytes)
        }
        let recorder = bench.recorder(files: files) {
            $0.tickInterval = 0.25
            $0.watchdogInterval = 2
        }
        _ = try await recorder.start(RecordingOptions())
        try await until("the watch has looked") { bench.clock.wakes.contains(2) }
        bench.clock.advance(0.5)
        bench.source.deliver(seconds: 0.1)
        try await until("the hanging write") { isHanging.isSet }
        bench.clock.advance(1.5)
        try await until("the watch looks again in time") { bench.clock.wakes.contains(0.5) }
        #expect(await recorder.status().warnings.isEmpty)
        bench.clock.advance(0.5)
        try await until("the warning") { await recorder.status().warnings == [.storageSlow] }
        hang.signal()
        try await recorder.discard()
    }

    @Test func theWatchMayWaitUntilTheWriteInFlightCanBeHung() {
        let board = StatusBoard()
        // Nothing is written: a write that begins now is not hung for the whole limit.
        #expect(board.check(at: 10, limit: 2) == 2)
        board.writeBegins(at: 10.25)
        #expect(board.check(at: 12, limit: 2) == 0.25)
        #expect(board.whileWriting?.warnings.isEmpty == true)
        #expect(board.check(at: 12.25, limit: 2) == 2)
        #expect(board.whileWriting?.warnings == [.storageSlow])
        // Said once, and the next write is looked for as before.
        #expect(board.check(at: 20, limit: 2) == 2)
        _ = board.writeEnded()
        board.writeBegins(at: 21)
        #expect(board.check(at: 22, limit: 2) == 1)
    }
}

/// Whether a write has come to the disk that hangs.
private final class Hung: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    /// True the first time only.
    func once() -> Bool { lock.withLock { defer { value = true }; return !value } }
}
