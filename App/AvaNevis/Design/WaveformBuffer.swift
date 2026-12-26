import AVCore
import Foundation

/// Reset for each session. Only append levels of the recorder, never from a timer.
struct WaveformBuffer {
    private var levels = Array(repeating: Float.zero, count: 100)
    private var next = 0
    /// The same readings as they are drawn.
    private(set) var trace: LevelTrace

    /// - Parameter skipped: how many readings came before the first one that is appended,
    ///   for a screen that was away. The bars then stand where they would have stood.
    init(skipped: Int = 0) { trace = LevelTrace(skipped: skipped) }

    mutating func append(_ level: AudioLevel) {
        let peak = level.peak.isFinite ? min(1, max(0, level.peak)) : 0
        levels[next] = peak
        next = (next + 1) % levels.count
        trace.append(peak: peak)
    }

    var count: Int { levels.count }
    subscript(age: Int) -> Float {
        levels[(next + count - 1 - age) % count]
    }
}

/// The desktop app's trace, moved on by readings and by nothing else.
///
/// A reading describes the 50 ms that have just ended. An envelope follows it, up quickly
/// and down slowly, and leaves a bar every 66⅔ ms. Time is counted in ticks of 1/60 s,
/// three for a reading and four for a bar, so the bars never drift against the readings.
/// Without a new reading nothing here changes, and the picture stays as it is.
struct LevelTrace: Equatable {
    /// Points between two bars.
    static let pitch = 5.0
    /// Enough for a trace 2,500 points wide.
    static let limit = 512

    private static let ticksPerReading = 3
    private static let ticksPerBar = 4
    private static let tick = 1.0 / 60
    private static let attack = 0.040
    private static let release = 0.090

    /// The height of the newest reading, without the envelope.
    private(set) var latest = 0.0
    /// The height of the head, where the next bar grows.
    private(set) var envelope = 0.0
    /// Ticks since the newest bar.
    private var ticks: Int
    private var bars: [Double] = []
    /// Where the oldest bar is, once `limit` is reached.
    private var oldest = 0

    init(skipped: Int = 0) {
        ticks = Self.ticksPerReading * max(0, skipped) % Self.ticksPerBar
    }

    mutating func append(peak: Float) {
        latest = LevelCurve.height(ofPeak: Double(peak))
        let untilBar = Self.ticksPerBar - ticks
        guard untilBar <= Self.ticksPerReading else {
            advance(by: Self.ticksPerReading)
            ticks += Self.ticksPerReading
            return
        }
        advance(by: untilBar)
        commit()
        ticks = Self.ticksPerReading - untilBar
        advance(by: ticks)
    }

    var barCount: Int { bars.count }

    /// The height of a bar, 0 for the newest.
    func bar(_ age: Int) -> Double { bars[(oldest + bars.count - 1 - age) % bars.count] }

    /// How far left of the head a bar stands, in points.
    func distance(ofBar age: Int) -> Double {
        (Double(age) + Double(ticks) / Double(Self.ticksPerBar)) * Self.pitch
    }

    /// How many bars a trace of this width can show.
    static func capacity(width: Double) -> Int {
        guard width > 0, width.isFinite else { return 0 }
        return min(limit, Int((min(width, Double(limit) * pitch) / pitch).rounded(.up)) + 3)
    }

    private mutating func advance(by ticks: Int) {
        let time = latest > envelope ? Self.attack : Self.release
        envelope = latest + (envelope - latest) * exp(-Double(ticks) * Self.tick / time)
        if latest == 0, envelope < 0.005 { envelope = 0 }
    }

    private mutating func commit() {
        if bars.count < Self.limit {
            bars.append(envelope)
        } else {
            bars[oldest] = envelope
            oldest = (oldest + 1) % Self.limit
        }
    }
}
