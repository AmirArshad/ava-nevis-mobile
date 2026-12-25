import AVCore
import Foundation

/// Turns seconds into frames and back for one audio file. Everything the player
/// knows about position goes through here.
struct PlaybackTimeline: Hashable, Sendable {
    var sampleRate: Int
    var frameCount: Int64

    static let empty = PlaybackTimeline(sampleRate: PCMFormat.capture.sampleRate, frameCount: 0)

    var duration: TimeInterval { seconds(at: frameCount) }

    func seconds(at frame: Int64) -> TimeInterval { Double(frame) / Double(sampleRate) }

    func clamp(_ frame: Int64) -> Int64 { min(max(frame, 0), frameCount) }

    /// The nearest frame inside the file. A value that is not a number is the start.
    func frame(at seconds: TimeInterval) -> Int64 {
        guard !seconds.isNaN else { return 0 }
        // Clamped before the conversion: a huge value would trap in `Int64`.
        return clamp(Int64((min(max(seconds, 0), duration) * Double(sampleRate)).rounded()))
    }

    /// Where playback is, from what the output has played since it was started
    /// at `anchor`. The output's clock runs on when it has nothing to play, so
    /// the position never passes the audio that was handed over.
    func position(anchor: Int64, played: Int64, queuedEnd: Int64) -> Int64 {
        clamp(min(anchor + max(played, 0), queuedEnd))
    }
}

/// How much decoded audio waits in front of the output.
struct PlaybackBuffering: Hashable, Sendable {
    /// Length of one buffer.
    var chunk: TimeInterval = 0.25
    /// Audio kept ready, in seconds of listening. Faster playback needs more frames for it.
    var ahead: TimeInterval = 2

    func chunkFrames(sampleRate: Int) -> Int { max(1, Int(chunk * Double(sampleRate))) }

    func wantsMore(queuedFrames: Int64, sampleRate: Int, rate: Double) -> Bool {
        Double(queuedFrames) < ahead * max(rate, 1) * Double(sampleRate)
    }
}

enum PlaybackRate {
    static let choices: [Double] = [0.75, 1, 1.25, 1.5, 1.75, 2]

    static func clamp(_ rate: Double) -> Double {
        rate.isFinite ? min(max(rate, choices[0]), choices[choices.count - 1]) : 1
    }
}
