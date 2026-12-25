import AVCore
import AVFAudio
import Foundation

/// Where decoded audio goes. Used by one `AudioPlayerEngine` only.
protocol PlaybackOutput: AnyObject {
    func prepare(_ format: PCMFormat) throws
    /// Queues interleaved frames behind what is already queued. `played` is
    /// called once, from any thread, when they were heard or dropped.
    func schedule(_ samples: [Int16], played: @escaping @Sendable () -> Void) throws
    /// Starts or goes on with what is queued.
    func start() throws
    /// Drops everything queued. The next `start` counts frames from zero.
    func reset()
    /// `reset`, and lets go of the audio hardware.
    func stop()
    /// Source frames played since the first `start` after a `reset`. `nil`
    /// while the system does not say.
    var playedFrames: Int64? { get }
    func setRate(_ rate: Double)
    /// Called when the system stopped the output because the hardware changed.
    func onHardwareChange(_ handler: @escaping @Sendable () -> Void)
}

/// `AVAudioEngine` with a player node and a pitch-correcting speed unit.
final class SystemPlaybackOutput: PlaybackOutput {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let speed = AVAudioUnitTimePitch()
    private var format: AVAudioFormat?
    private var observer: (any NSObjectProtocol)?

    init() {
        engine.attach(player)
        engine.attach(speed)
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    func prepare(_ format: PCMFormat) throws {
        guard let audio = AVAudioFormat(
            standardFormatWithSampleRate: Double(format.sampleRate), channels: AVAudioChannelCount(format.channels)
        ) else { throw PlaybackFailure.outputUnavailable }
        self.format = audio
        engine.connect(player, to: speed, format: audio)
        engine.connect(speed, to: engine.mainMixerNode, format: audio)
    }

    func schedule(_ samples: [Int16], played: @escaping @Sendable () -> Void) throws {
        guard let format, let buffer = Self.buffer(samples, format: format) else { throw PlaybackFailure.outputUnavailable }
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in played() }
    }

    static func buffer(_ samples: [Int16], format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let channels = Int(format.channelCount)
        let frames = samples.count / channels
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let data = buffer.floatChannelData
        else { return nil }
        buffer.frameLength = AVAudioFrameCount(frames)
        for channel in 0..<channels {
            for frame in 0..<frames {
                data[channel][frame] = Float(samples[frame * channels + channel]) / 32_768
            }
        }
        return buffer
    }

    func start() throws {
        if !engine.isRunning {
            engine.prepare()
            try engine.start()
        }
        // Playing a node of an engine that does not run raises an Objective-C exception.
        guard engine.isRunning else { throw PlaybackFailure.outputUnavailable }
        player.play()
    }

    func reset() { player.stop() }

    func stop() {
        player.stop()
        engine.stop()
    }

    var playedFrames: Int64? {
        guard let format, engine.isRunning, let rendered = player.lastRenderTime,
              let time = player.playerTime(forNodeTime: rendered), time.isSampleTimeValid, time.sampleRate > 0
        else { return nil }
        return Int64(Double(time.sampleTime) * format.sampleRate / time.sampleRate)
    }

    func setRate(_ rate: Double) { speed.rate = Float(rate) }

    func onHardwareChange(_ handler: @escaping @Sendable () -> Void) {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { _ in handler() }
    }
}
