import AVCore
import Foundation

/// The states that cannot be read from disk (a download under way, the last
/// failure) and the subscribers. One lock covers both, so a new subscriber gets
/// the current state first and then every later one, in order.
final class ModelStateBoard: @unchecked Sendable {
    private struct Entry {
        var live: ModelSetupState?
        var lastSent: ModelSetupState?
        var lastProgress: ContinuousClock.Instant?
        let subscribers = Broadcaster<ModelSetupState>()
    }

    private let lock = NSLock()
    private var entries: [ModelID: Entry] = [:]

    /// The state held in memory. `nil`: what is on disk decides.
    func live(_ model: ModelID) -> ModelSetupState? {
        lock.withLock { entries[model]?.live }
    }

    func set(_ state: ModelSetupState, for model: ModelID) {
        update(model, live: state, sending: state)
    }

    /// Forgets the state in memory and announces the one read from disk.
    func clear(_ model: ModelID, onDisk state: ModelSetupState) {
        update(model, live: nil, sending: state)
    }

    /// Progress arrives with every network packet. Subscribers hear of it ten
    /// times a second, and always of the first and the last.
    func progress(_ received: Int64, of total: Int64, for model: ModelID) {
        let state = ModelSetupState.downloading(
            receivedBytes: received, totalBytes: total, fraction: total > 0 ? Double(received) / Double(total) : 0
        )
        lock.withLock {
            var entry = entries[model] ?? Entry()
            entry.live = state
            let now = ContinuousClock.now
            var isRepeat = false
            if case .downloading = entry.lastSent, let last = entry.lastProgress {
                isRepeat = received < total && now - last < .milliseconds(100)
            }
            if !isRepeat, entry.lastSent != state {
                entry.lastSent = state
                entry.lastProgress = now
                entry.subscribers.send(state)
            }
            entries[model] = entry
        }
    }

    func stream(_ model: ModelID, onDisk state: ModelSetupState) -> AsyncStream<ModelSetupState> {
        lock.withLock {
            let entry = entries[model] ?? Entry()
            entries[model] = entry
            return entry.subscribers.stream(initial: entry.live ?? state)
        }
    }

    private func update(_ model: ModelID, live: ModelSetupState?, sending state: ModelSetupState) {
        lock.withLock {
            var entry = entries[model] ?? Entry()
            entry.live = live
            if entry.lastSent != state {
                entry.lastSent = state
                entry.subscribers.send(state)
            }
            entries[model] = entry
        }
    }
}
