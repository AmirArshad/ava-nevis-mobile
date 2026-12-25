import AVCore
import Foundation

/// Hands out levels as `Recorder` promises: the last ones are kept, a new stream goes
/// on exactly after them, and it is known how many listen right now.
final class LevelFeed: @unchecked Sendable {
    private let lock = NSLock()
    private var kept = RecentAudioLevels()
    private var listeners: [UUID: AsyncStream<AudioLevel>.Continuation] = [:]
    private var _reads = 0

    /// Streams somebody is listening to.
    var followers: Int { lock.withLock { listeners.count } }
    /// How often somebody only looked.
    var reads: Int { lock.withLock { _reads } }

    func send(_ level: AudioLevel) {
        lock.withLock {
            kept.levels.append(level)
            if kept.levels.count > RecentAudioLevels.kept { kept.levels.removeFirst() }
            kept.total += 1
            listeners.values.forEach { $0.yield(level) }
        }
    }

    func recent() -> RecentAudioLevels {
        lock.withLock {
            _reads += 1
            return kept
        }
    }

    func follow() -> (recent: RecentAudioLevels, stream: AsyncStream<AudioLevel>) {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: AudioLevel.self)
        continuation.onTermination = { [weak self] _ in self?.forget(id) }
        return lock.withLock {
            listeners[id] = continuation
            return (kept, stream)
        }
    }

    private func forget(_ id: UUID) { lock.withLock { listeners[id] = nil } }
}
