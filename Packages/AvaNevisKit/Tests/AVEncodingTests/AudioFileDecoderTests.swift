import AVCore
import Foundation
import Testing
@testable import AVEncoding

@Suite struct AudioFileDecoderTests {
    let folder = try! TemporaryFolder()

    @Test(arguments: [1, 2])
    func seekingLandsOnTheExactFrame(channels: Int) throws {
        let url = folder.file("a.opus")
        try encode(Signal.sweep(frames: 480_000 * channels), to: url, channels: channels)
        let whole = try decode(url)
        let reader = try AudioFileDecoder().openReader(for: url)
        for frame in [300_001, 0, 5, 479_000, 123_457, 123_458] {
            try reader.seek(toFrame: Int64(frame))
            let count = min(4_000, 480_000 - frame)
            let samples = try reader.read(maxFrames: 4_000)
            #expect(samples.count == count * channels)
            let expected = whole[frame * channels..<(frame + count) * channels]
            // At most the last bit differs from reading through.
            #expect(zip(samples, expected).allSatisfy { abs(Int($0) - Int($1)) <= 1 }, "at frame \(frame)")
        }
        try reader.seek(toFrame: 480_000)
        #expect(try reader.read(maxFrames: 10).isEmpty)
        #expect(throws: AudioFileError.invalidSeek(frame: 480_001)) { try reader.seek(toFrame: 480_001) }
        #expect(throws: AudioFileError.invalidSeek(frame: -1)) { try reader.seek(toFrame: -1) }
        try reader.seek(toFrame: 0)
        #expect(try readAll(reader) == whole)
    }

    @Test func readSizeDoesNotChangeTheAudio() throws {
        let url = folder.file("a.opus")
        try encode(Signal.noise(frames: 60_000), to: url)
        let whole = try decode(url, chunk: 60_000)
        #expect(try decode(url, chunk: 1) == whole)
        #expect(try decode(url, chunk: 961) == whole)
        #expect(try decode(url, chunk: .max) == whole)
    }

    @Test func packetsSpanningPagesAreRead() throws {
        // Loud noise at a high bitrate gives packets of several segments.
        let url = folder.file("a.opus")
        try encode(Signal.noise(frames: 100_003), to: url, factory: OpusFileEncoderFactory(bitratePerChannel: 400_000))
        let spread = try OggFile(try Data(contentsOf: url)).repaginated(segments: 2)
        #expect(try spread.packets().longestSpan >= 2)
        let spreadURL = folder.file("b.opus")
        try spread.data.write(to: spreadURL)

        let reader = try AudioFileDecoder().openReader(for: spreadURL)
        #expect(reader.frameCount == 100_003)
        let expected = try decode(url)
        #expect(try readAll(reader) == expected)
        try reader.seek(toFrame: 50_000)
        #expect(correlation(try reader.read(maxFrames: 9_600), expected[50_000..<59_600]) > 0.999)
    }

    @Test func missingPageReadsAsSilenceAndKeepsTheTimeline() throws {
        let url = folder.file("a.opus")
        let samples = Signal.sweep(frames: 480_000)
        try encode(samples, to: url)
        var ogg = try OggFile(try Data(contentsOf: url))
        ogg.pages.remove(at: 5)
        let damaged = folder.file("b.opus")
        try ogg.data.write(to: damaged)
        let decoded = try decode(damaged)
        #expect(decoded.count == 480_000)
        #expect(decoded[160_000..<180_000].allSatisfy { $0 == 0 })
        #expect(correlation(decoded[250_000...], samples[250_000...]) > 0.99)
    }

    @Test func truncatedOpusOpensWithWhatIsLeftOrFailsClearly() throws {
        let url = folder.file("a.opus")
        let samples = Signal.sweep(frames: 240_000)
        try encode(samples, to: url)
        let data = try Data(contentsOf: url)
        var opened = 0
        // Cuts in the headers, in the page tables and in the middle of pages.
        let cuts = Array(0..<120) + Array(stride(from: 120, to: data.count, by: 997)) + [data.count - 1]
        for cut in cuts {
            let short = folder.file("cut.opus")
            try data.prefix(cut).write(to: short)
            do {
                let decoded = try decode(short)
                opened += 1
                #expect(decoded.count < samples.count)
                if decoded.count > 48_000 {
                    #expect(correlation(decoded, samples.prefix(decoded.count)) > 0.98, "cut at \(cut)")
                }
            } catch {
                #expect(error is AudioFileError, "cut at \(cut)")
            }
        }
        #expect(opened > 20)
        // Cut in the middle of the last page: all but the last second is there.
        try data.prefix(data.count - 100).write(to: folder.file("cut.opus"))
        #expect(try decode(folder.file("cut.opus")).count > 240_000 - 2 * 48_000)
    }

    @Test func corruptedBytesNeverCrash() throws {
        let url = folder.file("a.opus")
        try encode(Signal.sweep(frames: 200_000), to: url)
        let data = try Data(contentsOf: url)
        // Always the same damage, so that a failure can be repeated.
        var state: UInt32 = 1
        func next() -> Int {
            state = state &* 1_664_525 &+ 1_013_904_223
            return Int(state >> 8)
        }
        for round in 0..<150 {
            var broken = data
            // Every other round hits the headers.
            let reach = round.isMultiple(of: 2) ? broken.count : 200
            for _ in 0..<8 { broken[next() % reach] = UInt8(truncatingIfNeeded: next()) }
            let copy = folder.file("broken.opus")
            try broken.write(to: copy)
            do { _ = try decode(copy) } catch { #expect(error is AudioFileError) }
        }
    }

    @Test func otherFilesAreRefused() throws {
        let decoder = AudioFileDecoder()
        #expect(throws: AudioFileError.notFound(name: "none.opus")) { try decoder.openReader(for: folder.file("none.opus")) }
        try Data().write(to: folder.file("empty.opus"))
        try Data("not audio at all".utf8).write(to: folder.file("text.opus"))
        for name in ["empty.opus", "text.opus"] {
            #expect(throws: AudioFileError.self) { try decoder.openReader(for: folder.file(name)) }
        }
    }

    @Test func closedReadersSaySo() throws {
        try encode(Signal.silence(frames: 960), to: folder.file("a.opus"))
        try writeWAV(Signal.silence(frames: 960), format: .capture, to: folder.file("a.wav"))
        for name in ["a.opus", "a.wav"] {
            let reader = try AudioFileDecoder().openReader(for: folder.file(name))
            reader.close()
            reader.close()
            #expect(throws: AudioFileError.closed) { try reader.read(maxFrames: 1) }
            #expect(throws: AudioFileError.closed) { try reader.seek(toFrame: 0) }
        }
    }

    // MARK: WAV

    private func writeWAV(_ samples: [Int16], format: PCMFormat, to url: URL) throws {
        var data = try WAVHeader.make(format: format, frames: Int64(samples.count / format.channels))
        samples.withUnsafeBytes { data.append(contentsOf: $0) }
        try data.write(to: url)
    }

    @Test func wavIsReadExactly() throws {
        let samples = Signal.noise(frames: 20_002)
        for format in [PCMFormat(sampleRate: 48_000, channels: 1), PCMFormat(sampleRate: 44_100, channels: 2)] {
            let url = folder.file("a.wav")
            try writeWAV(samples, format: format, to: url)
            let reader = try AudioFileDecoder().openReader(for: url)
            #expect(reader.format == format)
            #expect(reader.frameCount == Int64(20_002 / format.channels))
            #expect(try readAll(reader, chunk: 777) == samples)
            try reader.seek(toFrame: 1_234)
            #expect(try reader.read(maxFrames: 3) == Array(samples[1_234 * format.channels..<1_237 * format.channels]))
        }
    }

    @Test func wavWithOtherChunksAndCutDataIsRead() throws {
        let samples = Signal.noise(frames: 1_000)
        let plain = try WAVHeader.make(format: .capture, frames: 1_000)
        // An odd-sized chunk, padded to an even one, between format and data.
        var data = Data(plain[..<36]) + Data("LIST".utf8) + Data([3, 0, 0, 0, 1, 2, 3, 0]) + Data(plain[36...])
        samples.withUnsafeBytes { data.append(contentsOf: $0) }
        try data.write(to: folder.file("a.wav"))
        #expect(try decode(folder.file("a.wav")) == samples)
        try data.dropLast(201).write(to: folder.file("a.wav"))
        #expect(try decode(folder.file("a.wav")) == Array(samples.prefix(899)))
        for cut in 0..<56 {
            try data.prefix(cut).write(to: folder.file("a.wav"))
            #expect(throws: AudioFileError.self) { try decode(folder.file("a.wav")) }
        }
    }

    // MARK: Probe

    @Test func probeReportsEverySupportedFile() async throws {
        let opus = folder.file("a.opus")
        try encode(Signal.noise(frames: 2 * 72_001), to: opus, channels: 2)
        try await AudioExporter().export(opus, to: folder.file("a.wav"), as: .wav)
        try await AudioExporter().export(opus, to: folder.file("a.m4a"), as: .m4a)
        for (name, container) in [("a.opus", AudioContainer.oggOpus), ("a.wav", .wav), ("a.m4a", .m4a)] {
            let info = try AudioFileInfo(probing: folder.file(name))
            #expect(info.container == container)
            #expect(info.sampleRate == 48_000)
            #expect(info.channels == 2)
            #expect(abs(info.duration - 72_001.0 / 48_000) < 1_024.0 / 48_000)
        }
    }
}
