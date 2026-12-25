import AVCore
import AVFAudio
import Foundation
import Testing
@testable import AVCapture

/// Measurements, not checks. They run only when asked for, one after the other, and print
/// what they find. A Mac's numbers say nothing about a phone's battery, heat or memory:
///
///     AVANEVIS_PERF=1 swift test -c release --disable-keychain -Xswiftc -enable-testing \
///         --package-path Packages/AvaNevisKit --filter CapturePerformance
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AVANEVIS_PERF"] != nil))
struct CapturePerformance {
    /// 300 commits of a second, with pieces of a minute and real flushes, at the start of a
    /// recording and after three hours of it.
    @Test(arguments: [0, 3]) func commits(afterHours hours: Int) async throws {
        let bench = Bench()
        let disk = CountingDisk()
        var configuration = CaptureConfiguration()
        configuration.tickInterval = 1_000_000_000
        let recorder = CaptureRecorder(
            directories: bench.directories, encoders: NoEncoders(), library: bench.library, makeSource: { bench.source },
            clock: bench.clock, storage: bench.storage, configuration: configuration, files: disk.operations, hook: nil
        )
        _ = try await recorder.start(RecordingOptions())
        let second = SyntheticAudioSource.samples(0..<48_000)
        func play(_ seconds: Int) async {
            for _ in 0..<seconds {
                bench.clock.advance(1)
                bench.source.send(.audio(second))
                await recorder.tick()
            }
            await recorder.settle()
        }
        disk.isReal = false
        await play(hours * 3_600)
        disk.isReal = true
        disk.reset()
        let began = ContinuousClock.now
        await play(300)
        let time = began.duration(to: .now)
        let counts = disk.counts
        #expect(counts.pieceFlushes == 300)
        let flushes = counts.pieceFlushes + counts.newPieces + 2 * counts.manifests
        print("""
            PERF commits after \(hours) h: \(time) for 300, \(time / 300) each, \(flushes) full flushes \
            (\(counts.pieceFlushes) pieces, \(counts.newPieces) new pieces, \(counts.manifests) manifests of \(counts.manifestBytes) bytes x 2)
            """)
        try await recorder.discard()
    }

    @Test(arguments: [(48_000.0, 1), (48_000, 2), (44_100, 1), (44_100, 2), (16_000, 1)])
    func conversion(rate: Double, channels: Int) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: AVAudioChannelCount(channels)))
        let frames = Int(rate / 10)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        for channel in 0..<channels {
            for frame in 0..<frames { buffer.floatChannelData![channel][frame] = 0.5 * sin(Float(frame) * 0.05) }
        }
        let converter = PCMConverter()
        let count = 10_000
        var samples = 0
        for _ in 0..<100 { samples += try converter.convert(buffer).count }
        var times: [Duration] = []
        for _ in 0..<5 {
            let began = ContinuousClock.now
            for _ in 0..<count { samples += try converter.convert(buffer).count }
            times.append(began.duration(to: .now) / count)
        }
        times.sort()
        print("PERF conversion of 100 ms at \(rate) Hz, \(channels) channels: median \(times[2]), fastest \(times[0]) per callback (\(samples))")
    }
}

/// The real disk, counted. While it is not real it takes everything and keeps nothing, so
/// that hours pass quickly.
private final class CountingDisk: @unchecked Sendable {
    struct Counts { var pieceFlushes = 0, newPieces = 0, manifests = 0, manifestBytes = 0 }
    private let lock = NSLock()
    private var real = true
    private var counted = Counts()
    private var flushed: Set<UInt64> = []

    var isReal: Bool { get { lock.withLock { real } } set { lock.withLock { real = newValue } } }
    var counts: Counts { lock.withLock { counted } }
    func reset() { lock.withLock { counted = Counts() } }

    var operations: CaptureFileOperations {
        var files = CaptureFileOperations.live
        files.write = { [self] fd, bytes in isReal ? try CaptureFileOperations.live.write(fd, bytes) : bytes.count }
        files.sync = { [self] fd in
            guard isReal else { return }
            try CaptureFileOperations.live.sync(fd)
            var info = stat()
            fstat(fd, &info)
            lock.withLock {
                counted.pieceFlushes += 1
                // The writer flushes the folder after the first flush of a new piece.
                if flushed.insert(info.st_ino).inserted { counted.newPieces += 1 }
            }
        }
        files.writeManifest = { [self] data, url in
            guard isReal else { return }
            try CaptureFileOperations.live.writeManifest(data, url)
            lock.withLock { counted.manifests += 1; counted.manifestBytes = data.count }
        }
        return files
    }
}

/// Takes the audio and keeps nothing, so that only the capture's own work is measured.
private struct NoEncoders: AudioEncoderFactory {
    let fileExtension = "none"
    func makeEncoder(at url: URL, format: PCMFormat) throws -> any IncrementalAudioEncoder { NoEncoder() }

    private final class NoEncoder: IncrementalAudioEncoder {
        func append(_ samples: UnsafeBufferPointer<Int16>) throws {}
        func finish() throws -> EncodedAudioFile { throw TestFailure() }
        func abandon() {}
    }
}
