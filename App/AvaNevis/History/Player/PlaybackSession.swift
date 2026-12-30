import AVCapture
import AVFAudio
import Foundation

enum PlaybackSessionEvent: Hashable, Sendable {
    /// A call, an alarm or another app took the audio.
    case interrupted
    case interruptionEnded(shouldResume: Bool)
    /// Headphones or another output went away.
    case outputRemoved
    /// The system's audio service restarted. Everything built on it is dead.
    case servicesReset
}

extension PlaybackSessionEvent {
    init?(interruption info: [AnyHashable: Any]?) {
        guard let raw = info?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw)
        else { return nil }
        switch type {
        case .began: self = .interrupted
        case .ended:
            let options = AVAudioSession.InterruptionOptions(rawValue: info?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
            self = .interruptionEnded(shouldResume: options.contains(.shouldResume))
        @unknown default: return nil
        }
    }

    init?(routeChange info: [AnyHashable: Any]?) {
        guard let raw = info?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable
        else { return nil }
        self = .outputRemoved
    }
}

/// The app's audio session as playback uses it: taken when playback starts and
/// given back when it stops, so that it never stands in the way of a recording.
protocol PlaybackSession: Sendable {
    /// Throws `PlaybackFailure.recordingInProgress` when a recording has the session.
    func activate() throws
    /// Does nothing when a recording has taken the session since.
    func deactivate()
    var isHeldByRecording: Bool { get }
    func events() -> AsyncStream<PlaybackSessionEvent>
}

struct SystemPlaybackSession: PlaybackSession {
    var gate = AudioSessionGate.shared
    /// Takes the session, or gives it back.
    var setActive: @Sendable (Bool) throws -> Void = { isActive in
        let session = AVAudioSession.sharedInstance()
        if isActive {
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)
        } else {
            try session.setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    func activate() throws {
        guard try gate.ifNotRecording({ try setActive(true) }) else { throw PlaybackFailure.recordingInProgress }
    }

    var isHeldByRecording: Bool { !gate.ifNotRecording {} }

    func deactivate() {
        _ = try? gate.ifNotRecording { try setActive(false) }
    }

    func events() -> AsyncStream<PlaybackSessionEvent> {
        AsyncStream { continuation in
            let center = NotificationCenter.default
            nonisolated(unsafe) let observers = [
                center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) {
                    if let event = PlaybackSessionEvent(interruption: $0.userInfo) { continuation.yield(event) }
                },
                center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) {
                    if let event = PlaybackSessionEvent(routeChange: $0.userInfo) { continuation.yield(event) }
                },
                center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil) { _ in
                    continuation.yield(.servicesReset)
                },
            ]
            continuation.onTermination = { _ in observers.forEach(center.removeObserver) }
        }
    }
}
