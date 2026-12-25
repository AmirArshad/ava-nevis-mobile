import AVCore
import Foundation
import Testing
@testable import AVTranscription

@Suite struct AudioWindowTests {
    private let url = URL(fileURLWithPath: "/dev/null")

    private func sine(_ frequency: Double, rate: Int, count: Int) -> [Float] {
        (0..<count).map { Float(sin(2 * .pi * frequency * Double($0) / Double(rate))) }
    }

    @Test(arguments: [48_000, 44_100, 8_000]) func resamplingKeepsTimeAndLevel(rate: Int) {
        let resampler = Resampler(from: rate, to: 16_000)
        let input = sine(440, rate: rate, count: rate)
        let range = Int64(4_000)..<Int64(8_000)
        let needed = resampler.inputRange(for: range)
        let output = resampler.resample(Array(input[Int(needed.lowerBound)..<Int(needed.upperBound)]), inputStart: needed.lowerBound, output: range)
        let expected = sine(440, rate: 16_000, count: 16_000)[4_000..<8_000]
        let worst = zip(output, expected).map { abs($0 - $1) }.max()!
        #expect(output.count == 4_000)
        #expect(worst < 0.01)
        #expect(resampler.outputCount(forInput: Int64(rate)) == 16_000)
    }

    /// Without a common divisor every output sample has its own position between two
    /// input samples. The table of kernels stays bounded all the same.
    @Test func anOddSampleRateKeepsTimeAndLevelWithABoundedTable() {
        let rate = 47_999
        let resampler = Resampler(from: rate, to: 16_000)
        #expect(resampler.kernelCount <= 2_048)
        let input = sine(440, rate: rate, count: rate)
        let range = Int64(4_000)..<Int64(8_000)
        let needed = resampler.inputRange(for: range)
        let output = resampler.resample(Array(input[Int(needed.lowerBound)..<Int(needed.upperBound)]), inputStart: needed.lowerBound, output: range)
        let expected = sine(440, rate: 16_000, count: 16_000)[4_000..<8_000]
        #expect(zip(output, expected).map { abs($0 - $1) }.max()! < 0.01)
    }

    /// A file header can claim any rate. One in the billions would need more
    /// memory for resampling than any device has.
    @Test(arguments: [768_001, 4_294_967_295]) func anImpossibleSampleRateIsRefused(rate: Int) {
        #expect(throws: AudioSourceError.self) {
            try AudioWindowSource(url: url, decoding: FakeDecoder(format: PCMFormat(sampleRate: rate, channels: 1), seconds: 0))
        }
    }

    @Test func resamplingRemovesWhatWouldFoldBack() {
        let resampler = Resampler(from: 48_000, to: 16_000)
        let input = sine(12_000, rate: 48_000, count: 48_000)
        let range = Int64(4_000)..<Int64(8_000)
        let needed = resampler.inputRange(for: range)
        let output = resampler.resample(Array(input[Int(needed.lowerBound)..<Int(needed.upperBound)]), inputStart: needed.lowerBound, output: range)
        #expect(output.map(abs).max()! < 0.01)
    }

    @Test func windowsCutInSilenceAndCoverEverythingOnce() async throws {
        let source = try AudioWindowSource(url: url, decoding: FakeDecoder(format: PCMFormat(sampleRate: 48_000, channels: 2), seconds: 70, silences: [26.7...27.3]))
        var position: Int64 = 0
        var windows: [PlannedWindow] = []
        while let window = try await source.window(from: position) {
            #expect(window.start == position)
            #expect(window.audio.samples.count <= 32 * 16_000)
            windows.append(window)
            position = window.end
        }
        #expect(position == 70 * 16_000)
        #expect(abs(Double(windows[0].end) / 16_000 - 27) < 0.2)
        // One second of context on both sides.
        #expect(windows[0].audio.offset == 0)
        #expect(windows[0].audio.samples.count == Int(windows[0].end) + 16_000)
        #expect(windows[1].audio.offset == Double(windows[1].start - 16_000) / 16_000)
        // Without silence a cut still comes within the last six seconds.
        #expect((24.0...30.0).contains(Double(windows[1].end - windows[1].start) / 16_000))
    }

    @Test func aWindowReadAgainIsIdentical() async throws {
        let decoder = FakeDecoder(format: PCMFormat(sampleRate: 48_000, channels: 1), seconds: 40)
        let first = try AudioWindowSource(url: url, decoding: decoder)
        let cut = try #require(try await first.window(from: 0)).end
        let before = try #require(try await first.window(from: cut))
        let after = try #require(try await AudioWindowSource(url: url, decoding: decoder).window(from: cut))
        #expect(before.audio == after.audio)
        #expect(before.end == after.end)
    }

    @Test func aFileThatEndsEarlyIsAnError() async throws {
        let source = try AudioWindowSource(url: url, decoding: FakeDecoder(seconds: 40, truncatedAt: 10))
        await #expect(throws: AudioSourceError.self) { _ = try await source.window(from: 0) }
    }

    @Test func fileIdentityFollowsSizeAndContent() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        var data = Data(repeating: 1, count: 300_000)
        try data.write(to: file)
        let first = try FileIdentity.of(file)
        #expect(try FileIdentity.of(file) == first)
        data[299_999] = 2
        try data.write(to: file)
        #expect(try FileIdentity.of(file) != first)
    }
}
