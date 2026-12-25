import AVFAudio
import Foundation
import Testing
@testable import AVCapture

@Suite(.timeLimit(.minutes(5))) struct PCMConverterTests {
    private func buffer(rate: Double, channels: UInt32, frames: Range<Int>, _ value: (Int, Int) -> Float) throws -> AVAudioPCMBuffer {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames.count)))
        buffer.frameLength = AVAudioFrameCount(frames.count)
        for channel in 0..<Int(channels) {
            for (index, frame) in frames.enumerated() { buffer.floatChannelData![channel][index] = value(channel, frame) }
        }
        return buffer
    }

    @Test(arguments: [16_000.0, 24_000, 44_100, 48_000, 96_000]) func everyRateBecomes48kHzWithoutLosingTime(rate: Double) throws {
        let converter = PCMConverter()
        let block = Int(rate / 10)
        var output: [Int16] = []
        for index in 0..<20 {
            output += try converter.convert(buffer(rate: rate, channels: 1, frames: index * block..<(index + 1) * block) { _, frame in
                0.5 * sin(2 * .pi * 440 * Float(frame % Int(rate)) / Float(rate))
            })
        }
        output += try converter.flush()
        #expect(abs(output.count - 96_000) <= 100)
        // The tone keeps its height and strength: 440 Hz crosses zero upwards 440 times a second.
        let middle = output[24_000..<72_000]
        let crossings = zip(middle, middle.dropFirst()).count { $0 < 0 && $1 >= 0 }
        #expect(abs(crossings - 440) <= 1)
        #expect(abs(Int(middle.max() ?? 0) - 16_384) < 400)
    }

    @Test func allChannelsAreHeard() throws {
        // Only the second channel of an interface has a microphone on it.
        let output = try PCMConverter().convert(buffer(rate: 48_000, channels: 2, frames: 0..<4_800) { channel, _ in channel == 1 ? 0.5 : 0 })
        #expect(output.count == 4_800)
        #expect(output.allSatisfy { abs(Int($0) - 8_192) <= 1 })
    }

    /// Apple documents the rate and the channel count of the input node's format, not
    /// its sample type.
    @Test(arguments: [AVAudioCommonFormat.pcmFormatInt16, .pcmFormatInt32], [true, false])
    func integerSamplesAreMixedToo(type: AVAudioCommonFormat, interleaved: Bool) throws {
        for channels in [1, 2, 4] {
            let layout = try #require(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)))
            let format = AVAudioFormat(commonFormat: type, sampleRate: 48_000, interleaved: interleaved, channelLayout: layout)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
            buffer.frameLength = 4_800
            // Half of full height on the last channel, silence on the others.
            for channel in 0..<channels {
                for frame in 0..<4_800 {
                    let at = frame * buffer.stride
                    let isLast = channel == channels - 1
                    if let data = buffer.int16ChannelData { data[channel][at] = isLast ? 1 << 14 : 0 }
                    if let data = buffer.int32ChannelData { data[channel][at] = isLast ? 1 << 30 : 0 }
                }
            }
            let converter = PCMConverter()
            let output = try converter.convert(buffer) + converter.flush()
            #expect(output.count == 4_800)
            #expect(output.allSatisfy { abs(Int($0) - 16_384 / channels) <= 1 })
        }
    }

    @Test func loudAudioIsCutOffNotWrappedAround() throws {
        let output = try PCMConverter().convert(buffer(rate: 48_000, channels: 1, frames: 0..<3) { _, frame in [2, -2, .nan][frame] })
        #expect(output == [32_767, -32_768, 0])
    }

    @Test func theFormatMayChangeOnTheWay() throws {
        let converter = PCMConverter()
        var count = 0
        for (rate, channels) in [(48_000.0, UInt32(1)), (16_000, 1), (44_100, 2), (48_000, 1)] {
            count += try converter.convert(buffer(rate: rate, channels: channels, frames: 0..<Int(rate)) { _, _ in 0.25 }).count
        }
        count += try converter.flush().count
        #expect(abs(count - 4 * 48_000) <= 200)
    }
}
