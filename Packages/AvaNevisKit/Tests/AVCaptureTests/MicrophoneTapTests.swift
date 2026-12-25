import AVCore
import AVFAudio
import Foundation
import Testing
@testable import AVCapture

private func buffer(
    _ type: AVAudioCommonFormat = .pcmFormatFloat32, rate: Double = 48_000, channels: AVAudioChannelCount = 1,
    interleaved: Bool = false, frames: Int, _ value: (_ channel: Int, _ frame: Int) -> Float
) throws -> AVAudioPCMBuffer {
    let format = try #require(AVAudioFormat(commonFormat: type, sampleRate: rate, channels: channels, interleaved: interleaved))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(1, frames))))
    buffer.frameLength = AVAudioFrameCount(frames)
    for channel in 0..<Int(channels) {
        for frame in 0..<frames {
            let at = frame * buffer.stride, value = value(channel, frame)
            if let data = buffer.floatChannelData { data[channel][at] = value }
            if let data = buffer.int16ChannelData { data[channel][at] = Int16(max(-32_768, min(32_767, value * 32_768))) }
            if let data = buffer.int32ChannelData { data[channel][at] = Int32(max(-1, min(0.999_999, value)) * 2_147_483_648) }
        }
    }
    return buffer
}

@Suite(.timeLimit(.minutes(5))) struct ConvertedSamplesTests {
    struct Input: CustomTestStringConvertible {
        var type: AVAudioCommonFormat, rate: Double, channels: AVAudioChannelCount, interleaved: Bool
        var testDescription: String { "type \(type.rawValue), \(rate) Hz, \(channels) channels\(interleaved ? ", interleaved" : "")" }

        static let all = [AVAudioCommonFormat.pcmFormatFloat32, .pcmFormatInt16, .pcmFormatInt32].flatMap { type in
            [16_000.0, 24_000, 44_100, 48_000, 96_000].flatMap { rate in
                [(1, false), (2, false), (2, true)].map { Input(type: type, rate: rate, channels: $0.0, interleaved: $0.1) }
            }
        }
    }

    /// Noise and a tone, too loud now and then. `seed` goes on from buffer to buffer.
    private func sound(_ input: Input, frames: Int, seed: inout UInt64) throws -> AVAudioPCMBuffer {
        var state = seed
        defer { seed = state }
        return try buffer(input.type, rate: input.rate, channels: input.channels, interleaved: input.interleaved, frames: frames) { channel, frame in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let noise = Float(Int32(truncatingIfNeeded: state >> 32)) / 2_147_483_648
            return 0.8 * sin(Float(frame) * 0.05 * Float(channel + 1)) + 0.4 * noise
        }
    }

    /// The callbacks are not all of one length, as after a change of the hardware's block.
    @Test(arguments: Input.all) func areTheSameBitForBit(_ input: Input) throws {
        let converter = PCMConverter(), plain = PlainConverter()
        var seed: UInt64 = 7
        for tenths in [1.0, 1, 0.2, 1, 2.5, 0, 0.01, 1, 1] {
            let sound = try sound(input, frames: Int(input.rate / 10 * tenths), seed: &seed)
            #expect(try converter.convert(sound) == plain.convert(sound))
        }
        #expect(try converter.flush() == plain.flush())
        // And afresh after a flush.
        let sound = try sound(input, frames: 1_000, seed: &seed)
        #expect(try converter.convert(sound) == plain.convert(sound))
        #expect(try converter.flush() == plain.flush())
    }

    /// Every format follows every other one, longer and shorter, in one converter.
    @Test func areTheSameWhenTheFormatChanges() throws {
        let converter = PCMConverter(), plain = PlainConverter()
        var seed: UInt64 = 11
        for step in 0..<400 {
            let input = Input.all[(step * 7 + step / 45) % Input.all.count]
            let sound = try sound(input, frames: 100 + (step * 613) % 3_000, seed: &seed)
            #expect(try converter.convert(sound) == plain.convert(sound))
        }
        #expect(try converter.flush() == plain.flush())
    }

    /// What was handed over earlier does not change with the next buffer.
    @Test func belongToTheCaller() throws {
        let converter = PCMConverter()
        let first = try converter.convert(buffer(channels: 2, frames: 480) { _, _ in 0.25 })
        let second = try converter.convert(buffer(channels: 2, frames: 480) { _, _ in 0.5 })
        #expect(first == [Int16](repeating: 8_192, count: 480))
        #expect(second == [Int16](repeating: 16_384, count: 480))
    }
}

@Suite(.timeLimit(.minutes(5))) struct MicrophoneTapTests {
    /// Everything that was delivered, in order.
    private final class Heard: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [AudioSourceEvent] = []
        func add(_ event: AudioSourceEvent) { lock.withLock { events.append(event) } }
        var count: Int { lock.withLock { events.count } }
        var audio: [[Int16]] { lock.withLock { events.compactMap { if case .audio(let samples) = $0 { samples } else { nil } } } }
        var failures: Int { lock.withLock { events.count { if case .failed = $0 { true } else { false } } } }
    }

    private final class Done: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    /// At this rate the converter keeps some audio back until the end.
    private func resampled() throws -> AVAudioPCMBuffer {
        try buffer(rate: 44_100, frames: 4_410) { _, frame in sin(Float(frame) * 0.05) }
    }

    /// The microphone is closed, or replaced after a route change, while a callback is
    /// handing its audio over. Closing waits for it: that audio comes first, then what the
    /// converter held back, and then nothing.
    @Test func closingWaitsForTheCallbackThatRuns() async throws {
        let plain = PCMConverter()
        let expected = [try plain.convert(resampled()), try plain.flush()]
        #expect(!expected[1].isEmpty)

        let heard = Heard(), closed = Done(), returned = Done()
        let handsOver = Gate()
        let goOn = DispatchSemaphore(value: 0)
        let tap = MicrophoneTap { event in
            if heard.count == 0 { Task { await handsOver.pass() }; goOn.wait() }
            heard.add(event)
        }
        nonisolated(unsafe) let sound = try resampled()
        Thread.detachNewThread { tap.take(sound); returned.set() }
        try await until("the callback") { handsOver.isReached }
        Thread.detachNewThread { tap.finish(); closed.set() }
        try await Task.sleep(for: .milliseconds(100))
        #expect(!closed.isSet && heard.count == 0)
        goOn.signal()
        try await until("the end") { closed.isSet && returned.isSet }
        #expect(heard.audio == expected)
        tap.take(sound)
        tap.finish()
        #expect(heard.count == 2)
    }

    /// The other way round: a callback that comes while the tap closes is too late.
    @Test func aCallbackWhileClosingDeliversNothing() async throws {
        let heard = Heard(), closed = Done(), returned = Done()
        let closes = Gate()
        let goOn = DispatchSemaphore(value: 0)
        let tap = MicrophoneTap { event in
            if heard.count == 1 { Task { await closes.pass() }; goOn.wait() }
            heard.add(event)
        }
        nonisolated(unsafe) let sound = try resampled()
        tap.take(sound)
        Thread.detachNewThread { tap.finish(); closed.set() }
        try await until("the closing") { closes.isReached }
        Thread.detachNewThread { tap.take(sound); returned.set() }
        try await Task.sleep(for: .milliseconds(50))
        goOn.signal()
        try await until("the end") { closed.isSet && returned.isSet }
        #expect(heard.count == 2)
    }

    /// Closed again and again at any moment of a callback, each time by the next tap on
    /// the same inbox. The audio stays in order, and nothing comes after the closing.
    @Test func tapsThatFollowEachOtherKeepTheOrder() async throws {
        let inbox = AudioInbox(clock: ManualClock(), sampleLimit: .max)
        for round in 0..<200 {
            let tap = MicrophoneTap { inbox.deliver($0) }
            let stop = Done(), ended = Done()
            nonisolated(unsafe) let sound = try buffer(frames: 64) { _, _ in Float(round + 1) / 32_768 }
            Thread.detachNewThread {
                for _ in 0..<5_000 where !stop.isSet { tap.take(sound) }
                ended.set()
            }
            if round % 2 == 0 { try await Task.sleep(for: .microseconds(100)) }
            tap.finish()
            // The next one starts while the old thread still calls the closed tap.
            let next = MicrophoneTap { inbox.deliver($0) }
            nonisolated(unsafe) let marker = try buffer(frames: 1) { _, _ in -Float(round + 1) / 32_768 }
            next.take(marker)
            next.finish()
            stop.set()
            try await until("the thread's end") { ended.isSet }

            var ends = 0
            while let item = inbox.next() {
                guard case .audio(let samples) = item.event else { Issue.record("not audio"); return }
                if samples == [Int16(-round - 1)] { ends += 1 } else {
                    #expect(samples == [Int16](repeating: Int16(round + 1), count: 64) && ends == 0)
                }
            }
            #expect(ends == 1)
        }
    }

    /// The reader is slower than the audio thread and the inbox overflows again and again.
    /// Each item says exactly how much is missing right before it.
    @Test func whatFindsNoRoomIsCountedAtItsPlace() async throws {
        let inbox = AudioInbox(clock: ManualClock(), sampleLimit: 3 * 480)
        let tap = MicrophoneTap { inbox.deliver($0) }
        let ended = Done(), overflowed = Done()
        nonisolated(unsafe) let sounds = try (1...2_000).map { number in
            try buffer(channels: 2, frames: 480) { _, _ in Float(number) / 32_768 }
        }
        Thread.detachNewThread {
            for (index, sound) in sounds.enumerated() {
                tap.take(sound)
                if index == 10 { overflowed.set() }
            }
            tap.finish()
            ended.set()
        }
        var last = 0, dropped = 0
        func read() {
            while let item = inbox.next() {
                guard case .audio(let samples) = item.event, let number = samples.first.map(Int.init) else { Issue.record("not audio"); return }
                #expect(samples == [Int16](repeating: Int16(number), count: 480))
                #expect(item.dropped == (number - last - 1) * 480)
                dropped += item.dropped
                last = number
            }
        }
        try await until("the first overflow") { overflowed.isSet }
        while !ended.isSet {
            read()
            try await Task.sleep(for: .microseconds(200))
        }
        read()
        #expect(inbox.takeTrailingDrop() == (2_000 - last) * 480)
        #expect(last > 0 && (dropped > 0 || last == 3))
    }

    /// Audio of a kind that cannot be converted is reported once, and ends the delivery.
    @Test func aFormatThatCannotBeConvertedIsReportedOnce() throws {
        let heard = Heard()
        let tap = MicrophoneTap { heard.add($0) }
        tap.take(try resampled())
        tap.take(try buffer(.pcmFormatFloat64, channels: 2, frames: 480) { _, _ in 0 })
        tap.take(try resampled())
        tap.finish()
        #expect(heard.audio.count == 1 && heard.failures == 1 && heard.count == 2)
    }
}

/// The converter as it was first written, plainly: a new array, format and buffer for each
/// call. `PCMConverter` must give the same samples, bit for bit and call for call.
private final class PlainConverter {
    private let output: AVAudioFormat
    private var converter: AVAudioConverter?

    init() {
        output = AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: Double(PCMFormat.capture.sampleRate),
            channels: AVAudioChannelCount(PCMFormat.capture.channels), interleaved: true
        )!
    }

    struct UnsupportedFormat: Error {}

    func convert(_ buffer: AVAudioPCMBuffer) throws -> [Int16] {
        guard buffer.frameLength > 0 else { return [] }
        let mono = try mixToMono(buffer)
        var samples: [Int16] = []
        if mono.format.sampleRate == output.sampleRate, let source = mono.floatChannelData?[0] {
            samples += try flush()
            for frame in 0..<Int(mono.frameLength) {
                let value = (source[frame * mono.stride] * 32_768).rounded()
                samples.append(value.isNaN ? 0 : Int16(max(-32_768, min(32_767, value))))
            }
            return samples
        }
        if converter?.inputFormat != mono.format {
            samples += try flush()
            converter = AVAudioConverter(from: mono.format, to: output)
        }
        return try samples + run(mono)
    }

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

    private func mixToMono(_ buffer: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
        let channels = Int(buffer.format.channelCount)
        if channels == 1 { return buffer }
        guard let format = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32, sampleRate: buffer.format.sampleRate, channels: 1, interleaved: false
              ),
              let mono = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: buffer.frameLength),
              let target = mono.floatChannelData?[0]
        else { throw UnsupportedFormat() }
        mono.frameLength = buffer.frameLength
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
