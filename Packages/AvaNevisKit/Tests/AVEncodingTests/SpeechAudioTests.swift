import AVCore
import Foundation
import Testing
@testable import AVEncoding

@Suite struct SpeechAudioTests {
    let folder = try! TemporaryFolder()

    private func wav(_ samples: [Int16], _ format: PCMFormat) throws -> any AudioFileReader {
        let url = folder.file("\(UUID().uuidString).wav")
        var data = try WAVHeader.make(format: format, frames: Int64(samples.count / format.channels))
        samples.withUnsafeBytes { data.append(contentsOf: $0) }
        try data.write(to: url)
        return try AudioFileDecoder().openReader(for: url)
    }

    private func readAll(_ reader: SpeechAudioReader, chunk: Int) throws -> [Float] {
        var all: [Float] = []
        while case let part = try reader.read(maxFrames: chunk), !part.isEmpty { all += part }
        return all
    }

    @Test func downmixAveragesTheChannels() throws {
        #expect(PCMDownmix.mono([100, 300, -32_768, -32_768, 32_767, 32_767, 5, -5], channels: 2) == [200, -32_768, 32_767, 0])
        #expect(PCMDownmix.mono([1, 2, 3], channels: 1) == [1, 2, 3])
        #expect(PCMDownmix.mono([], channels: 2).isEmpty)
        #expect(PCMDownmix.monoFloat([16_384, 0, -32_768, -32_768], channels: 2) == [0.25, -1])

        let mono = MonoAudioReader(try wav([10, 20, 30, 40, 50, 60], PCMFormat(sampleRate: 48_000, channels: 2)))
        #expect(mono.format == .capture)
        #expect(mono.frameCount == 3)
        try mono.seek(toFrame: 1)
        #expect(try mono.read(maxFrames: 10) == [35, 55])
    }

    @Test(arguments: [48_000, 44_100, 16_000])
    func speechAudioLinesUpWithTheSource(rate: Int) throws {
        let frames = rate * 3 + 1
        let tone = Signal.sine(440, frames: frames, sampleRate: Double(rate))
        let reader = try SpeechAudioReader(try wav(Signal.interleave(tone, tone), PCMFormat(sampleRate: rate, channels: 2)))
        #expect(reader.frameCount == 48_001)
        let all = try readAll(reader, chunk: 1_000)
        #expect(all.count == 48_001)
        #expect(reader.position == 48_001)
        // One frame of shift at 440 Hz would already show in the error.
        let expected = (0..<48_001).map { Float(16_000.0 / 32_768 * sin(2 * .pi * 440 * Double($0) / 16_000)) }
        let worst = zip(all, expected).dropFirst(200).dropLast(200).map { abs($0 - $1) }.max()!
        #expect(worst < 0.01)
    }

    @Test func speechSeekGivesTheSameAudioAsReadingThrough() throws {
        let samples = Signal.sweep(frames: 480_000, top: 6_000)
        let reader = try SpeechAudioReader(try wav(samples, .capture))
        let all = try readAll(reader, chunk: 4_096)
        for frame in [100_001, 0, 700, 159_990, 160_000] {
            try reader.seek(toFrame: Int64(frame))
            #expect(reader.position == Int64(frame))
            let part = try reader.read(maxFrames: 5_000)
            #expect(part.count == min(5_000, 160_000 - frame))
            #expect(zip(part, all[frame...]).allSatisfy { abs($0 - $1) < 0.002 }, "at frame \(frame)")
        }
        #expect(throws: AudioFileError.invalidSeek(frame: 160_001)) { try reader.seek(toFrame: 160_001) }
    }

    @Test func soundAboveTheSpeechBandIsFilteredOut() throws {
        let reader = try SpeechAudioReader(try wav(Signal.sine(12_000, frames: 96_000), .capture))
        let all = try readAll(reader, chunk: 4_096)
        #expect(all.dropFirst(500).dropLast(500).allSatisfy { abs($0) < 0.001 })
    }

    @Test func emptyFileGivesNoSpeechAudio() throws {
        let reader = try SpeechAudioReader(try wav([], .capture))
        #expect(reader.frameCount == 0)
        #expect(try reader.read(maxFrames: 100).isEmpty)
    }

    /// Hands out `samples` and fails where it is told to, each time once.
    private final class Flaky: AudioFileReader {
        let format = PCMFormat.capture
        let frameCount: Int64
        private let samples: [Int16]
        private var failures: Set<Int>
        private var position = 0

        init(_ samples: [Int16], failingFrom failures: Set<Int>, frameCount: Int64? = nil) {
            self.samples = samples
            self.failures = failures
            self.frameCount = frameCount ?? Int64(samples.count)
        }

        func seek(toFrame frame: Int64) { position = Int(frame) }
        func close() {}
        func read(maxFrames: Int) throws -> [Int16] {
            if let failure = failures.first(where: { $0 <= position }) {
                failures.remove(failure)
                throw AudioFileError.readFailed(name: "flaky", errno: EIO)
            }
            defer { position = min(position + maxFrames, samples.count) }
            return Array(samples[position..<min(position + maxFrames, samples.count)])
        }
    }

    @Test func readingAgainAfterAnErrorLosesNothing() throws {
        let samples = Signal.sweep(frames: 240_000, top: 6_000)
        let expected = try readAll(try SpeechAudioReader(try wav(samples, .capture)), chunk: 8_000)
        let reader = try SpeechAudioReader(Flaky(samples, failingFrom: [0, 60_000, 150_000]))
        var all: [Float] = []
        var errors = 0
        while all.count < expected.count, errors < 10 {
            do {
                let part = try reader.read(maxFrames: 8_000)
                #expect(!part.isEmpty)
                all += part
            } catch { errors += 1 }
            #expect(reader.position == Int64(all.count))
        }
        #expect(errors == 3)
        #expect(all.count == expected.count)
        #expect(zip(all, expected).allSatisfy { abs($0 - $1) < 0.002 })
    }

    @Test func lengthThatCannotBeCountedIsRefused() {
        for frames in [Int64.max, Int64.max / 16_000 + 1, -1] {
            #expect(throws: AudioFileError.self) { try SpeechAudioReader(Flaky([], failingFrom: [], frameCount: frames)) }
        }
    }
}
