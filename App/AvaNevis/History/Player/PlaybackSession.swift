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
    func activate() throws
    func deactivate()
    func events() -> AsyncStream<PlaybackSessionEvent>
}

struct SystemPlaybackSession: PlaybackSession {
    func activate() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .spokenAudio)
        try session.setActive(true)
    }

    func deactivate() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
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
