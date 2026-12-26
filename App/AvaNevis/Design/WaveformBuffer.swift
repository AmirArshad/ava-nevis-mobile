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
/// Without a new reading nothing here changes. `TracePacer` says how much of it is shown.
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
    /// How many readings there were, with those skipped.
    private(set) var readings: Int
    /// Ticks since the newest bar.
    private var ticks: Int
    private var bars: [Double] = []
    /// Where the oldest bar is, once `limit` is reached.
    private var oldest = 0

    init(skipped: Int = 0) {
        readings = max(0, skipped)
        ticks = Self.ticksPerReading * readings % Self.ticksPerBar
    }

    mutating func append(peak: Float) {
        latest = LevelCurve.height(ofPeak: Double(peak))
        readings += 1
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
    /// - Parameter lag: how many readings the picture is behind. A bar that the picture has
    ///   not reached yet is right of the head.
    func distance(ofBar age: Int, lag: Double = 0) -> Double {
        (Double(age) + (Double(ticks) - lag * Double(Self.ticksPerReading)) / Double(Self.ticksPerBar)) * Self.pitch
    }

    /// The height of the head in a picture that is behind: between the bars on both sides.
    func envelope(lag: Double) -> Double {
        let back = max(0, lag) * Double(Self.ticksPerReading)
        guard back > 0, !bars.isEmpty else { return envelope }
        let sinceBar = Double(ticks)
        if back < sinceBar { return envelope + (bar(0) - envelope) * back / sinceBar }
        let place = (back - sinceBar) / Double(Self.ticksPerBar)
        let age = min(Int(place), bars.count - 1)
        let older = min(age + 1, bars.count - 1)
        return bar(age) + (bar(older) - bar(age)) * min(1, place - Double(age))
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

/// Turns readings that arrive in bursts into an even movement.
///
/// The microphone delivers 100 ms at once, so two readings arrive together ten times a
/// second. Drawn on arrival, the trace jumps by one and a half bars. This lets the picture
/// follow a little over 100 ms behind, at the speed of the audio. It never passes the newest
/// reading: when none arrives, the picture comes to rest there.
struct TracePacer {
    private static let readingsPerSecond = 20.0
    /// Readings to be behind on average. More than one is left when the next burst is due:
    /// the head then always stands between two bars whose heights no longer change.
    private static let distance = 2.25
    /// How much the speed changes for each reading too many or too few.
    private static let correction = 0.08
    /// Further behind, there is nothing to follow: a new recording, or a screen that was away.
    private static let limit = 8.0

    private var shown: Double?
    private var time: TimeInterval = 0

    /// How many readings the picture is behind at this time.
    mutating func lag(at now: TimeInterval, readings: Int) -> Double {
        let newest = Double(readings)
        defer { time = now }
        guard let shown, shown <= newest, newest - shown <= Self.limit else {
            let start = max(0, newest - Self.distance)
            self.shown = start
            return newest - start
        }
        let speed = Self.readingsPerSecond * (1 + Self.correction * (newest - shown - Self.distance))
        let next = min(newest, shown + max(0, now - time) * speed)
        self.shown = next
        return newest - next
    }
}
