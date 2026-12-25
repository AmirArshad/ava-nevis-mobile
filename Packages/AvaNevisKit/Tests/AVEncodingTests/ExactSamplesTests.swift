import AVCore
import AVFAudio
import AudioToolbox
import Foundation
import Testing
@testable import AVEncoding

/// Samples in memory as a file, in reads of the size asked for.
private final class MemoryReader: AudioFileReader {
    let format: PCMFormat
    let samples: [Int16]
    private var position = 0

    init(_ samples: [Int16], _ format: PCMFormat) { (self.samples, self.format) = (samples, format) }

    var frameCount: Int64 { Int64(samples.count / format.channels) }
    func seek(toFrame frame: Int64) { position = Int(frame) }
    func close() {}
    func read(maxFrames: Int) -> [Int16] {
        let end = min(position + maxFrames, Int(frameCount))
        defer { position = end }
        return Array(samples[position * format.channels..<end * format.channels])
    }
}

/// The exact samples, to the last bit. Whatever makes these paths faster must not
/// change what a speech model or a listener gets.
@Suite struct ExactSamplesTests {
    let folder = try! TemporaryFolder()

    // MARK: Folding down to one channel

    /// The rule, written out: add the channels in order, then scale once.
    private static func folded(_ samples: [Int16], channels: Int) -> [Float] {
        let scale = Float(1) / 32_768 / Float(channels)
        return stride(from: 0, to: samples.count, by: channels).map { frame in
            samples[frame..<frame + channels].reduce(Float(0)) { $0 + Float($1) } * scale
        }
    }

    private static let everyValue = (Int(Int16.min)...Int(Int16.max)).map { Int16($0) }

    @Test func everySampleValueFoldsDownExactly() {
        let all = Self.everyValue
        expectSameBits(PCMDownmix.monoFloat(all, channels: 1), Self.folded(all, channels: 1))
        // Each value beside itself, its mirror image, the ends of the range and noise.
        let others: [[Int16]] = [
            all, all.reversed(), all.map { _ in .min }, all.map { _ in .max }, Signal.noise(frames: all.count),
        ]
        for other in others {
            for pair in [Signal.interleave(all, other), Signal.interleave(other, all)] {
                expectSameBits(PCMDownmix.monoFloat(pair, channels: 2), Self.folded(pair, channels: 2))
            }
        }
    }

    @Test(arguments: [1, 2, 3, 6]) func everyLengthFoldsDownExactly(channels: Int) {
        // Longer than any vector register, so that every remainder is met.
        for frames in 0...130 {
            let samples = Signal.noise(frames: frames * channels, seed: UInt32(frames + 1)).map { $0 &* 7 }
            expectSameBits(PCMDownmix.monoFloat(samples, channels: channels), Self.folded(samples, channels: channels))
        }
    }

    // MARK: Speech audio

    /// What the converter gives for the whole file folded down by the rule above, fed
    /// in blocks of 4,800 frames.
    private static func speech(_ samples: [Int16], _ format: PCMFormat) throws -> [Float] {
        let mono = folded(samples, channels: format.channels)
        let input = try #require(AVAudioFormat(standardFormatWithSampleRate: Double(format.sampleRate), channels: 1))
        let output = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let converter = try #require(AVAudioConverter(from: input, to: output))
        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        converter.primeMethod = .normal
        var all: [Float] = []
        nonisolated(unsafe) var position = 0
        while true {
            let block = try #require(AVAudioPCMBuffer(pcmFormat: output, frameCapacity: 1_600))
            _ = converter.convert(to: block, error: nil) { _, status in
                let count = min(4_800, mono.count - position)
                guard count > 0, let buffer = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: 4_800) else {
                    status.pointee = .endOfStream
                    return nil
                }
                for index in 0..<count { buffer.floatChannelData![0][index] = mono[position + index] }
                buffer.frameLength = AVAudioFrameCount(count)
                position += count
                status.pointee = .haveData
                return buffer
            }
            if block.frameLength == 0 { break }
            all += UnsafeBufferPointer(start: block.floatChannelData![0], count: Int(block.frameLength))
        }
        let wanted = (mono.count * 16_000 + format.sampleRate - 1) / format.sampleRate
        return all.prefix(wanted) + [Float](repeating: 0, count: max(0, wanted - all.count))
    }

    /// 8 kHz goes up, 16 kHz stays, the others come down. The lengths end in the middle
    /// of a block, on its edge, one frame after it, and inside the first one.
    @Test(arguments: [8_000, 16_000, 22_050, 44_100, 48_000, 96_000], [1, 2])
    func speechAudioIsExact(rate: Int, channels: Int) throws {
        for frames in [1, 777, 4_800, 9_601, 24_001] {
            let format = PCMFormat(sampleRate: rate, channels: channels)
            let samples = Signal.noise(frames: frames * channels, seed: UInt32(frames)).map { $0 &* 3 }
            let expected = try Self.speech(samples, format)
            for chunk in [1_000, 4_801] {
                let reader = try SpeechAudioReader(MemoryReader(samples, format))
                var all: [Float] = []
                while case let part = try reader.read(maxFrames: chunk), !part.isEmpty { all += part }
                expectSameBits(all, expected)
            }
        }
    }

    // MARK: M4A

    /// Writes `samples` as the exporter should, one second at a time.
    private func writeM4A(_ samples: [Int16], _ format: PCMFormat, to url: URL) throws {
        var file: ExtAudioFileRef?
        var aac = AudioStreamBasicDescription()
        aac.mFormatID = kAudioFormatMPEG4AAC
        aac.mSampleRate = Double(format.sampleRate)
        aac.mChannelsPerFrame = UInt32(format.channels)
        try #require(ExtAudioFileCreateWithURL(url as CFURL, kAudioFileM4AType, &aac, nil, 0, &file) == noErr)
        let open = try #require(file)
        defer { ExtAudioFileDispose(open) }
        func set<Value: BitwiseCopyable>(_ property: ExtAudioFilePropertyID, _ value: Value) throws {
            var value = value
            try #require(ExtAudioFileSetProperty(open, property, UInt32(MemoryLayout<Value>.size), &value) == noErr)
        }
        #if os(iOS)
        try set(kExtAudioFileProperty_CodecManufacturer, kAppleSoftwareAudioCodecManufacturer)
        #endif
        let pcm = try #require(AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: Double(format.sampleRate), channels: AVAudioChannelCount(format.channels), interleaved: true
        ))
        try set(kExtAudioFileProperty_ClientDataFormat, pcm.streamDescription.pointee)
        var converter: AudioConverterRef?
        var size = UInt32(MemoryLayout<AudioConverterRef?>.size)
        try #require(ExtAudioFileGetProperty(open, kExtAudioFileProperty_AudioConverter, &size, &converter) == noErr)
        var bitrate = UInt32(96_000 * format.channels)
        try #require(AudioConverterSetProperty(try #require(converter), kAudioConverterEncodeBitRate, 4, &bitrate) == noErr)
        try set(kExtAudioFileProperty_ConverterConfig, nil as UnsafeRawPointer?)
        for start in stride(from: 0, to: samples.count, by: 48_000 * format.channels) {
            var piece = Array(samples[start..<min(start + 48_000 * format.channels, samples.count)])
            let frames = UInt32(piece.count / format.channels)
            let status = piece.withUnsafeMutableBytes { bytes in
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: UInt32(format.channels), mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress
                ))
                return ExtAudioFileWrite(open, frames, &list)
            }
            try #require(status == noErr)
        }
    }

    private func decodeM4A(_ url: URL) throws -> [[Float]] {
        let file = try AVAudioFile(forReading: url)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        return (0..<Int(buffer.format.channelCount)).map {
            Array(UnsafeBufferPointer(start: buffer.floatChannelData![$0], count: Int(buffer.frameLength)))
        }
    }

    /// The same frames in the same pieces give the same file. A few other samples in the
    /// last piece already give another one, so this sees what the encoder was given.
    @Test(arguments: [1, 2], [48_000, 44_100]) func m4aGetsExactlyTheFramesOfTheSource(channels: Int, rate: Int) async throws {
        /// Keeps every array it handed out, to see that nobody wrote into one.
        final class Recorder: AudioFileReader {
            let source: MemoryReader
            var handedOut: [[Int16]] = []
            var format: PCMFormat { source.format }
            var frameCount: Int64 { source.frameCount }
            init(_ source: MemoryReader) { self.source = source }
            func seek(toFrame frame: Int64) { source.seek(toFrame: frame) }
            func close() {}
            func read(maxFrames: Int) -> [Int16] {
                let samples = source.read(maxFrames: maxFrames)
                handedOut.append(samples)
                return samples
            }
        }
        struct Decoder: AudioFileDecoding {
            nonisolated(unsafe) let reader: Recorder
            func openReader(for url: URL) -> any AudioFileReader { reader }
        }

        let format = PCMFormat(sampleRate: rate, channels: channels)
        // The last piece is short and odd.
        let samples = Signal.noise(frames: 120_001 * channels)
        let recorder = Recorder(MemoryReader(samples, format))
        try await AudioExporter(decoder: Decoder(reader: recorder)).export(folder.file("x"), to: folder.file("a.m4a"), as: .m4a)
        #expect(Array(recorder.handedOut.joined()) == samples)

        try writeM4A(samples, format, to: folder.file("expected.m4a"))
        let exported = try decodeM4A(folder.file("a.m4a"))
        #expect(exported.count == channels)
        #expect(try exported == decodeM4A(folder.file("expected.m4a")))

        var changed = samples
        for index in 100_000..<100_010 { changed[index] = ~changed[index] }
        try writeM4A(changed, format, to: folder.file("changed.m4a"))
        #expect(try exported != decodeM4A(folder.file("changed.m4a")))
    }
}

private func expectSameBits(_ a: [Float], _ b: [Float], sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(a.count == b.count, sourceLocation: sourceLocation)
    let different = zip(a, b).enumerated().first { $0.element.0.bitPattern != $0.element.1.bitPattern }
    #expect(different == nil, sourceLocation: sourceLocation)
}
