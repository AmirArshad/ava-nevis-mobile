import Foundation
import Synchronization

/// How long the app was awake. iOS can freeze an app without a word, also one that it allowed to work
/// after it was left, for as long as it is not opened. No clock of the system leaves that out. So the time
/// is looked at again and again, and what lies between two looks counts for `gap` at most.
public struct AwakeTime: Sendable {
    public private(set) var passed = Duration.zero
    private let gap: Duration
    private var last: ContinuousClock.Instant

    public init(gap: Duration, now: ContinuousClock.Instant = .now) { (self.gap, last) = (gap, now) }

    public mutating func look(now: ContinuousClock.Instant = .now) {
        passed += min(max(.zero, now - last), gap)
        last = now
    }
}

/// Measures a piece of work that is not asked about in between. It looks once a second.
public final class AwakeStopwatch: Sendable {
    private final class Reading: Sendable {
        // Longer than the time between two looks: a busy device can be late.
        let time = Mutex(AwakeTime(gap: .seconds(5)))
    }

    private let reading = Reading()
    private let looks: Task<Void, Never>

    public init() {
        looks = Task.detached { [reading] in
            while (try? await Task.sleep(for: .seconds(1))) != nil { reading.time.withLock { $0.look() } }
        }
    }

    deinit { looks.cancel() }

    public var seconds: Double {
        reading.time.withLock {
            $0.look()
            return $0.passed / .seconds(1)
        }
    }
}
