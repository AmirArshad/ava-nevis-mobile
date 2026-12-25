import AVCore
import Foundation
import Testing
@testable import AVEncoding

/// Three hours of 48 kHz audio. Skipped unless `AVANEVIS_PERF` is set; only a release
/// build says anything:
///
///     AVANEVIS_PERF=1 swift test -c release --no-parallel --disable-keychain --filter Performance
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AVANEVIS_PERF"] != nil))
struct EncodingPerformance {
    static let seconds = 10_800

    /// Hands out the same second of noise again and again, so that nearly all the time
    /// measured is spent behind the reader.
    private final class Loop: AudioFileReader {
        let format: PCMFormat
        let frameCount: Int64
        private let second: [Int16]
        private var position: Int64 = 0

        init(channels: Int) {
            format = PCMFormat(sampleRate: 48_000, channels: channels)
            frameCount = Int64(EncodingPerformance.seconds * 48_000)
            second = Signal.noise(frames: 48_000 * channels)
        }

        func seek(toFrame frame: Int64) { position = frame }
        func close() {}
        func read(maxFrames: Int) -> [Int16] {
            let start = Int(position % 48_000)
            let count = min(maxFrames, 48_000 - start, Int(frameCount - position))
            position += Int64(count)
            return Array(second[start * format.channels..<(start + count) * format.channels])
        }
    }

    private struct LoopDecoder: AudioFileDecoding {
        var channels: Int
        func openReader(for url: URL) -> any AudioFileReader { Loop(channels: channels) }
    }

    @Test(arguments: [1, 2]) func foldDownThreeHours(channels: Int) {
        let block = Signal.noise(frames: 4_800 * channels)
        var sum: Float = 0
        let time = ContinuousClock().measure {
            for _ in 0..<Self.seconds * 10 { sum += PCMDownmix.monoFloat(block, channels: channels)[7] }
        }
        print("PERF fold down, \(channels) channel(s): \(time) (\(sum))")
    }

    @Test(arguments: [1, 2]) func readThreeHoursOfSpeechAudio(channels: Int) throws {
        let reader = try SpeechAudioReader(Loop(channels: channels))
        var frames = 0
        let time = try ContinuousClock().measure {
            while case let part = try reader.read(maxFrames: 16_000), !part.isEmpty { frames += part.count }
        }
        #expect(frames == Self.seconds * 16_000)
        print("PERF speech reader, \(channels) channel(s): \(time)")
    }

    @Test(arguments: [1, 2]) func exportThreeHoursAsM4A(channels: Int) async throws {
        let folder = try TemporaryFolder()
        let clock = ContinuousClock()
        let start = clock.now
        try await AudioExporter(decoder: LoopDecoder(channels: channels)).export(folder.file("x"), to: folder.file("a.m4a"), as: .m4a)
        print("PERF M4A export, \(channels) channel(s): \(clock.now - start)")
    }
}
