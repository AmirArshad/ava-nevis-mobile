import AVCore
import Foundation

/// The last status, readable and sendable without the recorder's queue.
///
/// The recorder writes to disk on its own queue. When the disk hangs, nothing runs
/// there any more, also not the recorder's own watchdog. So the recorder notes here
/// when a write begins and ends, and a task outside the recorder calls `check`.
final class StatusBoard: @unchecked Sendable {
    private let lock = NSLock()
    private let subscribers = Broadcaster<RecorderStatus>()
    private var last = RecorderStatus.idle
    private var writingSince: TimeInterval?
    private var isStalled = false

    func publish(_ status: RecorderStatus) {
        // Sent under the lock, so that the newest status is also the last one sent.
        lock.withLock {
            last = status
            subscribers.send(shown)
        }
    }

    /// Whether this is what was published last.
    func isLast(_ status: RecorderStatus) -> Bool { lock.withLock { last == status } }

    func writeBegins(at time: TimeInterval) { lock.withLock { writingSince = time } }

    /// The caller publishes afterwards when this answers true: writes flow again.
    func writeEnded() -> Bool {
        lock.withLock {
            writingSince = nil
            defer { isStalled = false }
            return isStalled
        }
    }

    /// Reports a write that has taken `limit` as hung. Answers how long the next look can
    /// wait: until the write in flight is that old, and with none the whole limit, because a
    /// write that begins after this look is not that old any sooner.
    func check(at time: TimeInterval, limit: TimeInterval) -> TimeInterval {
        lock.withLock {
            guard let since = writingSince, !isStalled else { return limit }
            guard time - since >= limit else { return since + limit - time }
            isStalled = true
            subscribers.send(shown)
            return limit
        }
    }

    /// The last status while a write keeps the recorder from answering, else `nil`.
    var whileWriting: RecorderStatus? { lock.withLock { writingSince == nil ? nil : shown } }

    func stream(initial: RecorderStatus?) -> AsyncStream<RecorderStatus> {
        lock.withLock { subscribers.stream(initial: initial ?? shown) }
    }

    /// Audio that does not reach the disk is not being recorded.
    private var shown: RecorderStatus {
        guard isStalled else { return last }
        var status = last
        status.audioArriving = false
        status.warnings.insert(.storageSlow)
        return status
    }
}
