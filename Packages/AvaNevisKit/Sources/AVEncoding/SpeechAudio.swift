import AVCore
import AVFAudio
import Accelerate

/// Folds interleaved frames down to one channel, the average of the two.
public enum PCMDownmix {
    public static func mono(_ samples: [Int16], channels: Int) -> [Int16] {
        guard channels > 1 else { return samples }
        let mixed = monoFloat(samples, channels: channels, scale: 1)
        return [Int16](unsafeUninitializedCapacity: mixed.count) { buffer, count in
            if let base = buffer.baseAddress { vDSP_vfixr16(mixed, 1, base, 1, vDSP_Length(mixed.count)) }
            count = mixed.count
        }
    }

    /// The same as samples between -1 and 1.
    public static func monoFloat(_ samples: [Int16], channels: Int) -> [Float] {
        monoFloat(samples, channels: channels, scale: 1 / 32_768)
    }

    private static func monoFloat(_ samples: [Int16], channels: Int, scale: Float) -> [Float] {
        precondition(channels > 0 && samples.count.isMultiple(of: channels))
        let frames = samples.count / channels
        guard frames > 0 else { return [] }
        return [Float](unsafeUninitializedCapacity: frames) { buffer, count in
            var scratch: [Float] = []
            write(samples, channels: channels, scale: scale, to: buffer.baseAddress!, scratch: &scratch)
            count = frames
        }
    }

    /// The same as `monoFloat`, into memory with room for every frame. `scratch` grows
    /// to what is needed and can be used again; one channel needs none.
    fileprivate static func write(
        _ samples: [Int16], channels: Int, scale: Float = 1 / 32_768, to output: UnsafeMutablePointer<Float>, scratch: inout [Float]
    ) {
        precondition(channels > 0 && samples.count.isMultiple(of: channels))
        let frames = samples.count / channels
        guard frames > 0 else { return }
        if channels > 1, scratch.count < frames { scratch = [Float](repeating: 0, count: frames) }
        let length = vDSP_Length(frames)
        samples.withUnsafeBufferPointer { input in
            vDSP_vflt16(input.baseAddress!, channels, output, 1, length)
            for channel in 1..<channels {
                vDSP_vflt16(input.baseAddress! + channel, channels, &scratch, 1, length)
                vDSP_vadd(output, 1, scratch, 1, output, 1, length)
            }
        }
        var factor = scale / Float(channels)
        vDSP_vsmul(output, 1, &factor, output, 1, length)
    }
}

/// Any reader as a mono one, at the same sample rate.
public final class MonoAudioReader: AudioFileReader {
    private let source: any AudioFileReader

    public init(_ source: any AudioFileReader) { self.source = source }

    public var format: PCMFormat { PCMFormat(sampleRate: source.format.sampleRate, channels: 1) }
    public var frameCount: Int64 { source.frameCount }
    public func seek(toFrame frame: Int64) throws { try source.seek(toFrame: frame) }
    public func close() { source.close() }

    public func read(maxFrames: Int) throws -> [Int16] {
        PCMDownmix.mono(try source.read(maxFrames: maxFrames), channels: source.format.channels)
    }
}

/// Any reader as what speech engines take: 16 kHz mono `Float`, -1...1.
///
/// It streams: about a tenth of a second of audio is held besides what `read`
/// returns. Frame `n` here is the sound at `n / 16000` seconds in the source,
/// after a seek too.
public final class SpeechAudioReader {
    public static let sampleRate = 16_000

    /// Total frames at 16 kHz.
    public let frameCount: Int64
    /// The frame the next `read` returns first.
    public private(set) var position: Int64 = 0

    private let feed: Feed
    private let converter: AVAudioConverter
    private let output: AVAudioPCMBuffer
    /// Converted frames in `output` that were not handed out yet.
    private var outputStart = 0
    /// Converted frames to throw away before `position`.
    private var framesToSkip: Int64 = 0
    private var ended = false
    /// Set while the source and the converter may not stand at `position`.
    private var needsSeek = false

    /// Audio converted ahead of a seek target so the filter has settled.
    private static let prerollFrames: Int64 = 1_600

    /// Takes over `source`, from its first frame.
    public init(_ source: any AudioFileReader) throws {
        let rate = source.format.sampleRate
        guard rate > 0,
              let input = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1),
              let speech = AVAudioFormat(standardFormatWithSampleRate: Double(Self.sampleRate), channels: 1),
              let converter = AVAudioConverter(from: input, to: speech),
              let output = AVAudioPCMBuffer(pcmFormat: speech, frameCapacity: 1_600),
              let buffer = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: 4_800)
        else {
            throw AudioFileError.unsupportedFormat("\(rate) Hz audio cannot be converted for speech recognition")
        }
        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        // The output lines up with the input: no delay at the start.
        converter.primeMethod = .normal
        self.converter = converter
        self.output = output
        feed = Feed(source: source, buffer: buffer)
        // Rounded up. This product is the largest number here, `seek` included.
        let (product, overflow) = source.frameCount.multipliedReportingOverflow(by: Int64(Self.sampleRate))
        let (sum, sumOverflow) = product.addingReportingOverflow(Int64(rate) - 1)
        guard source.frameCount >= 0, !overflow, !sumOverflow else {
            throw AudioFileError.unsupportedFormat("\(source.frameCount) frames are too many for speech recognition")
        }
        frameCount = sum / Int64(rate)
        try source.seek(toFrame: 0)
    }

    public func close() { feed.source.close() }

    public func seek(toFrame frame: Int64) throws {
        guard (0...frameCount).contains(frame) else { throw AudioFileError.invalidSeek(frame: frame) }
        // Start on a frame that falls exactly on a source frame.
        let rate = Int64(feed.source.format.sampleRate)
        let step = Int64(Self.sampleRate) / Self.greatestCommonDivisor(rate, Int64(Self.sampleRate))
        let start = max(0, frame - Self.prerollFrames) / step * step
        needsSeek = true
        try feed.source.seek(toFrame: min(start * rate / Int64(Self.sampleRate), feed.source.frameCount))
        converter.reset()
        feed.error = nil
        output.frameLength = 0
        outputStart = 0
        ended = false
        framesToSkip = frame - start
        position = frame
        needsSeek = false
    }

    /// Up to `maxFrames` frames, fewer only at the end. Empty at the end.
    public func read(maxFrames: Int) throws -> [Float] {
        let wanted = Int(min(Int64(max(maxFrames, 0)), frameCount - position))
        guard wanted > 0 else { return [] }
        // What was converted before an error is gone, so go back for it.
        if needsSeek { try seek(toFrame: position) }
        var result: [Float] = []
        result.reserveCapacity(wanted)
        while result.count < wanted {
            let available = Int(output.frameLength) - outputStart
            if available > 0 {
                let skipped = Int(min(framesToSkip, Int64(available)))
                framesToSkip -= Int64(skipped)
                outputStart += skipped
                let count = min(available - skipped, wanted - result.count)
                result.append(contentsOf: UnsafeBufferPointer(start: output.floatChannelData![0] + outputStart, count: count))
                outputStart += count
            } else if ended {
                // The filter may stop a few frames short of the exact length.
                result.append(contentsOf: repeatElement(0, count: wanted - result.count))
            } else {
                do { try convert() } catch {
                    needsSeek = true
                    throw error
                }
            }
        }
        position += Int64(result.count)
        return result
    }

    private func convert() throws {
        outputStart = 0
        output.frameLength = 0
        var failure: NSError?
        let feed = feed
        let status = converter.convert(to: output, error: &failure) { _, status in feed.next(status) }
        if let error = feed.error { throw error }
        switch status {
        case .haveData: break
        case .inputRanDry, .endOfStream: ended = output.frameLength == 0
        case .error: throw AudioFileError.codecFailed("sample rate conversion failed (\(failure?.code ?? 0))")
        @unknown default: ended = true
        }
    }

    private static func greatestCommonDivisor(_ a: Int64, _ b: Int64) -> Int64 {
        b == 0 ? a : greatestCommonDivisor(b, a % b)
    }

    /// Hands source audio to the converter. The converter calls it on the
    /// calling thread, inside `convert`, so nothing here is ever shared.
    private final class Feed: @unchecked Sendable {
        let source: any AudioFileReader
        let buffer: AVAudioPCMBuffer
        private var scratch: [Float] = []
        var error: (any Error)?

        init(source: any AudioFileReader, buffer: AVAudioPCMBuffer) {
            self.source = source
            self.buffer = buffer
        }

        func next(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
            do {
                let samples = try source.read(maxFrames: Int(buffer.frameCapacity))
                guard !samples.isEmpty else {
                    status.pointee = .endOfStream
                    return nil
                }
                let channels = source.format.channels
                PCMDownmix.write(samples, channels: channels, to: buffer.floatChannelData![0], scratch: &scratch)
                buffer.frameLength = AVAudioFrameCount(samples.count / channels)
                status.pointee = .haveData
                return buffer
            } catch {
                self.error = error
                status.pointee = .endOfStream
                return nil
            }
        }
    }
}
