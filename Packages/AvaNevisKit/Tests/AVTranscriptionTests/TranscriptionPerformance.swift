import AVCore
import AVFAudio
import Foundation
import Testing
@testable import AVTranscription

/// Three hours of speech: 360 windows. Skipped unless `AVANEVIS_PERF` is set; only a
/// release build says anything:
///
///     AVANEVIS_PERF=1 swift test -c release --no-parallel --disable-keychain --filter Performance
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AVANEVIS_PERF"] != nil))
struct TranscriptionPerformance {
    private static let windows = 360

    /// The queue's own work on the pieces: 100 words a window, which is fast speech.
    @Test func assembleThreeHours() {
        let heard = (0..<Self.windows).map { window in
            (0..<100).map { index in
                let start = Double(window) * 30 + Double(index) * 0.3
                return TimedPiece(start: start, end: start + 0.25, text: "word\(index)")
            }
        }
        let binding = CheckpointBinding(audio: "a", engine: .parakeetV3, identity: EngineModelIdentity(model: "m"))
        var checkpoint = Checkpoint()
        var pieces = 0
        let time = ContinuousClock().measure {
            for (index, following) in heard.enumerated() {
                let added = PieceAssembly.join(previous: checkpoint.tail, lookahead: [], following: following, seam: Double(index) * 30)
                checkpoint.append(WindowRecord(
                    index: index, start: Int64(index) * 480_000, end: Int64(index + 1) * 480_000,
                    pieces: added, lookahead: [], binding: binding, compute: EngineCompute()
                ))
            }
            pieces = checkpoint.pieces.count
        }
        #expect(pieces == Self.windows * 100)
        print("PERF assemble \(Self.windows) windows: \(time)")
    }

    @Test(arguments: [(AVAudioCommonFormat.pcmFormatFloat32, 16_000.0), (.pcmFormatInt16, 16_000), (.pcmFormatFloat32, 48_000)])
    func convertThreeHoursForAppleSpeech(common: AVAudioCommonFormat, rate: Double) throws {
        let format = try #require(AVAudioFormat(commonFormat: common, sampleRate: rate, channels: 1, interleaved: false))
        let samples = (0..<512_000).map { Float(sin(Double($0) * 0.05)) }
        var frames = 0
        let time = try ContinuousClock().measure {
            for _ in 0..<Self.windows { frames += Int(try AppleSpeechEngine.buffer(samples, format: format).frameLength) }
        }
        #expect(frames > 0)
        print("PERF convert \(Self.windows) windows to \(format.commonFormat.rawValue) at \(rate): \(time)")
    }

    @Test(arguments: [1, 2], [false, true]) func readThreeHoursOfWindows(channels: Int, evenedOut: Bool) async throws {
        let decoder = FakeDecoder(format: PCMFormat(sampleRate: 48_000, channels: channels), seconds: 10_800)
        let source = try AudioWindowSource(url: URL(fileURLWithPath: "/nowhere"), decoding: decoder)
        let clock = ContinuousClock()
        let start = clock.now
        var position: Int64 = 0
        while let window = try await source.window(from: position, evenedOut: evenedOut) { position = window.end }
        print("PERF read three hours of windows, \(channels) channel(s), evened out \(evenedOut): \(clock.now - start)")
    }

    /// Everything but the model, checkpoints on disk included.
    @Test func wholeJobOfThreeHours() async throws {
        let world = try World(seconds: 10_800, silences: [], words: [])
        world.words = (0..<36_000).map { SpokenWord(start: Double($0) * 0.3, end: Double($0) * 0.3 + 0.25, text: "word\($0 % 100)") }
        try await world.add()
        let queue = await world.launch(hearsEvenedSound: true)
        let clock = ContinuousClock()
        let start = clock.now
        try await queue.enqueue(World.id, request: World.request)
        while await queue.jobState(for: World.id) != .completed { try await Task.sleep(for: .milliseconds(5)) }
        print("PERF whole job, \(await world.engine.offsets.count) windows: \(clock.now - start)")
    }
}
