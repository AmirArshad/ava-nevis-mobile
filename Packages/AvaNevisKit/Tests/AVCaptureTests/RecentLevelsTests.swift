import AVCore
import Foundation
import Testing
@testable import AVCapture

@Suite(.timeLimit(.minutes(5))) struct RecentLevelsTests {
    /// Takes what a stream holds already. The recorder sends before `record` returns, so
    /// only the count says when to stop.
    private func take(_ count: Int, from stream: AsyncStream<AudioLevel>) async -> [AudioLevel] {
        var levels: [AudioLevel] = []
        guard count > 0 else { return [] }
        for await level in stream {
            levels.append(level)
            if levels.count == count { break }
        }
        return levels
    }

    /// Whether anybody follows the stream makes no difference.
    @Test(arguments: [true, false]) func theLastLevelsAreKept(followed: Bool) async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        #expect(await recorder.recentLevels() == RecentAudioLevels())
        _ = try await recorder.start(RecordingOptions())
        // What the stream must send, computed from the sound itself.
        var expected: [AudioLevel] = []
        var meter = LevelMeter()
        meter.add(pattern(seconds: 9)) { expected.append($0) }

        let stream = followed ? await recorder.levelStream() : nil
        for second in 1...9 {
            await bench.record(recorder, seconds: 1)
            let sent = expected.prefix(20 * second)
            let recent = await recorder.recentLevels()
            #expect(recent.total == 20 * second)
            #expect(recent.levels == sent.suffix(RecentAudioLevels.kept))
            if let stream { #expect(await take(20, from: stream) == sent.suffix(20)) }
        }
        #expect(await recorder.status().audioArriving)
        try await recorder.discard()
    }

    /// The count goes on over a pause and into the next recording, and nothing is added
    /// while no audio is recorded.
    @Test func theCountGoesOnOverPausesAndRecordings() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        try await recorder.pause()
        let paused = await recorder.recentLevels()
        await bench.pass(recorder, seconds: 60)
        #expect(await recorder.recentLevels() == paused)
        try await recorder.resume()
        await bench.record(recorder, seconds: 1)
        try await recorder.discard()
        _ = try await recorder.start(RecordingOptions())
        await bench.record(recorder, seconds: 1)
        try await recorder.discard()
        #expect(await recorder.recentLevels().total == 60)
        // The app knows the recorder only by its protocol.
        let known: any Recorder = recorder
        #expect(await known.recentLevels() == recorder.recentLevels())
        #expect(await known.followLevels().recent.total == 60)
    }

    /// Readers come and go while audio arrives. Each one's snapshot and stream together are
    /// one piece of what was sent: nothing twice, nothing missing in between.
    @Test func theStreamGoesOnWhereTheLatestLevelsEnd() async throws {
        let bench = Bench()
        let recorder = bench.recorder()
        _ = try await recorder.start(RecordingOptions())
        var expected: [AudioLevel] = []
        var meter = LevelMeter()
        meter.add(pattern(seconds: 20)) { expected.append($0) }

        let sound = Task { await bench.record(recorder, seconds: 20) }
        for _ in 0..<40 {
            let (recent, stream) = await recorder.followLevels()
            let came = await take(min(10, expected.count - recent.total), from: stream)
            let first = recent.total - recent.levels.count
            #expect(recent.levels.count == min(recent.total, RecentAudioLevels.kept))
            #expect(recent.levels + came == Array(expected[first..<(recent.total + came.count)]))
        }
        await sound.value
        #expect(await recorder.recentLevels().total == expected.count)
        try await recorder.discard()
    }

    /// The disk hangs in a write, and with it the recorder's queue. Whoever asks for the
    /// levels, or begins to follow them, gets an answer at once, and it is exact.
    @Test func aHangingDiskDoesNotKeepTheLevels() async throws {
        let bench = Bench()
        let hang = DispatchSemaphore(value: 0)
        defer { hang.signal() }
        let hangs = Gate(), answered = Gate()
        var files = bench.disk.operations
        let write = files.write
        files.write = { fd, bytes in
            if bench.disk.armOnce() { Task { await hangs.pass() }; hang.wait() }
            return try write(fd, bytes)
        }
        var configuration = CaptureConfiguration()
        configuration.tickInterval = 1_000_000_000
        let recorder = CaptureRecorder(
            directories: bench.directories, encoders: bench.encoders, library: bench.library, makeSource: { bench.source },
            clock: bench.clock, storage: bench.storage, configuration: configuration, files: files, hook: nil
        )
        _ = try await recorder.start(RecordingOptions())
        var expected: [AudioLevel] = []
        var meter = LevelMeter()
        meter.add(pattern(seconds: 0.2)) { expected.append($0) }

        bench.source.deliver(seconds: 0.1)
        try await until("the hanging write") { hangs.isReached }
        let asked = Task {
            let answer = (recent: await recorder.recentLevels(), followed: await recorder.followLevels())
            await answered.pass()
            return answer
        }
        try await until("an answer while the disk hangs") { answered.isReached }
        // This arrives behind the hanging write.
        bench.source.deliver(seconds: 0.1)
        hang.signal()
        answered.open()
        let (recent, (kept, stream)) = await asked.value
        #expect(recent == RecentAudioLevels(levels: Array(expected.prefix(2)), total: 2) && kept == recent)
        #expect(await take(2, from: stream) == expected.suffix(2))
        #expect(await recorder.recentLevels() == RecentAudioLevels(levels: expected, total: 4))
        try await recorder.discard()
    }
}
