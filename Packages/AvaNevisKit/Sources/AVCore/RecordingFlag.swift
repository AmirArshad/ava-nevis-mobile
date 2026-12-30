import Synchronization

/// Says that a recording is on, from before its microphone opens until it is over. The recorder sets
/// it, and the gate of the heavy models lets nobody pass while it is set.
///
/// A lock and no actor: a recording must never wait, neither for a model nor for whoever writes to
/// disk, and it is known everywhere at once.
public final class RecordingFlag: Sendable {
    private struct State {
        var isOn = false
        var listeners: [@Sendable () -> Void] = []
    }

    private let state = Mutex(State())

    public init() {}

    public var isOn: Bool { state.withLock { $0.isOn } }

    public func set(_ isOn: Bool) {
        let listeners = state.withLock { state in
            defer { state.isOn = isOn }
            return state.isOn && !isOn ? state.listeners : []
        }
        for listener in listeners { listener() }
    }

    /// Called each time a recording is over, also one that failed to start. Must not wait: the
    /// recorder does.
    public func whenOver(_ listener: @escaping @Sendable () -> Void) { state.withLock { $0.listeners.append(listener) } }
}
