import AVCore
import AVFAudio

/// Turns the microphone's buffers into 48 kHz mono 16 bit.
///
/// The format may change from one buffer to the next, as it does when a headset
/// is connected. Used from one thread at a time.
///
/// It runs on the audio thread, so what can be kept from one buffer to the next is kept.
final class PCMConverter {
    private let output: AVAudioFormat
    private var converter: AVAudioConverter?
    /// The mix of the last buffer. The system's converter is done with it when `run` has
    /// returned, so the next buffer may overwrite it.
    private var mixed: AVAudioPCMBuffer?

    init() {
        output = AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: Double(PCMFormat.capture.sampleRate),
            channels: AVAudioChannelCount(PCMFormat.capture.channels), interleaved: true
        )!
    }

    struct UnsupportedFormat: Error {}

    /// When the rate has to change, the system's converter keeps some audio back; it
    /// comes with the next buffers or with `flush`. At 48 kHz, the usual rate of the
    /// built-in microphone, every frame comes out at once.
    func convert(_ buffer: AVAudioPCMBuffer) throws -> [Int16] {
        guard buffer.frameLength > 0 else { return [] }
        let mono = try mixToMono(buffer)
        if mono.format.sampleRate == output.sampleRate, let source = mono.floatChannelData?[0] {
            var samples = try flush()
            samples.reserveCapacity(samples.count + Int(mono.frameLength))
            for frame in 0..<Int(mono.frameLength) {
                let value = (source[frame * mono.stride] * 32_768).rounded()
                samples.append(value.isNaN ? 0 : Int16(max(-32_768, min(32_767, value))))
            }
            return samples
        }
        guard converter?.inputFormat != mono.format else { return try run(mono) }
        let rest = try flush()
        converter = AVAudioConverter(from: mono.format, to: output)
        return try rest + run(mono)
    }

    /// What the converter still holds. It starts afresh afterwards.
    func flush() throws -> [Int16] {
        guard converter != nil else { return [] }
        defer { converter = nil }
        return try run(nil)
    }

    private func run(_ input: AVAudioPCMBuffer?) throws -> [Int16] {
        guard let converter else { throw UnsupportedFormat() }
        let ratio = output.sampleRate / converter.inputFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(input?.frameLength ?? 0) * ratio) + 4096
        guard let result = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { throw UnsupportedFormat() }
        var samples: [Int16] = []
        // The block is called on this thread, inside `convert`.
        nonisolated(unsafe) var next = input
        while true {
            var failure: NSError?
            let status = converter.convert(to: result, error: &failure) { _, state in
                if let buffer = next {
                    next = nil
                    state.pointee = .haveData
                    return buffer
                }
                state.pointee = input == nil ? .endOfStream : .noDataNow
                return nil
            }
            if let failure { throw failure }
            if result.frameLength > 0, let data = result.int16ChannelData {
                samples += UnsafeBufferPointer(start: data[0], count: Int(result.frameLength))
            }
            guard status == .haveData, result.frameLength > 0 else { return samples }
        }
    }

    /// Averages the channels. Letting the converter do it would keep only the first
    /// channel, which is silent on some audio interfaces.
    private func mixToMono(_ buffer: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
        let channels = Int(buffer.format.channelCount)
        if channels == 1 { return buffer }
        if mixed?.format.sampleRate != buffer.format.sampleRate || (mixed?.frameCapacity ?? 0) < buffer.frameLength {
            mixed = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: buffer.format.sampleRate, channels: 1, interleaved: false
            ).flatMap { AVAudioPCMBuffer(pcmFormat: $0, frameCapacity: buffer.frameLength) }
        }
        guard let mono = mixed, let target = mono.floatChannelData?[0] else { throw UnsupportedFormat() }
        mono.frameLength = buffer.frameLength
        // Apple documents the rate and the channel count of what the input node delivers,
        // not the sample type. Giving up on whole numbers would end the recording.
        if let source = buffer.floatChannelData {
            mix(buffer, into: target) { source[$0][$1] }
        } else if let source = buffer.int16ChannelData {
            mix(buffer, into: target) { Float(source[$0][$1]) / 32_768 }
        } else if let source = buffer.int32ChannelData {
            mix(buffer, into: target) { Float(source[$0][$1]) / 2_147_483_648 }
        } else {
            throw UnsupportedFormat()
        }
        return mono
    }

    private func mix(_ buffer: AVAudioPCMBuffer, into target: UnsafeMutablePointer<Float>, _ sample: (_ channel: Int, _ at: Int) -> Float) {
        let channels = Int(buffer.format.channelCount), stride = buffer.stride
        for frame in 0..<Int(buffer.frameLength) {
            var sum: Float = 0
            for channel in 0..<channels { sum += sample(channel, frame * stride) }
            target[frame] = sum / Float(channels)
        }
    }
}
