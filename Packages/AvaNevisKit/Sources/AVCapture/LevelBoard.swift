import AVCore
import Foundation

/// The last levels and those who follow them, readable without the recorder's queue: a
/// reader gets its answer also while a write hangs. See `StatusBoard`.
///
/// The recorder fills it when it takes audio from its inbox. The audio thread never comes
/// here.
final class LevelBoard: @unchecked Sendable {
    private let lock = NSLock()
    private let subscribers = Broadcaster<AudioLevel>()
    /// Room that is taken once. The next level goes to `total % ring.count`.
    private var ring = [AudioLevel](repeating: .silence, count: RecentAudioLevels.kept)
    private var total = 0

    func send(_ level: AudioLevel) {
        // Sent under the lock, so that a reader who begins to follow finds each level
        // either kept already or in the stream.
        lock.withLock {
            ring[total % ring.count] = level
            total += 1
            subscribers.send(level)
        }
    }

    var recent: RecentAudioLevels { lock.withLock { kept } }

    func stream() -> AsyncStream<AudioLevel> { subscribers.stream() }

    func follow() -> (recent: RecentAudioLevels, stream: AsyncStream<AudioLevel>) {
        lock.withLock { (kept, subscribers.stream()) }
    }

    private var kept: RecentAudioLevels {
        guard total > ring.count else { return RecentAudioLevels(levels: Array(ring[..<total]), total: total) }
        let oldest = total % ring.count
        return RecentAudioLevels(levels: Array(ring[oldest...] + ring[..<oldest]), total: total)
    }
}
