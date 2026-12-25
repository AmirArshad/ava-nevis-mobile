import AVTranscription
import UIKit

/// Something that can give memory back when the system runs short of it.
protocol MemoryPressureHandling: Sendable {
    func handleMemoryPressure() async
}

extension TranscriptionQueue: MemoryPressureHandling {}

/// Passes the system's memory warning on. Without it a loaded model stays in memory
/// until the system ends the app, and with it a running recording.
@MainActor
final class MemoryWarnings {
    private let center: NotificationCenter
    private let observer: any NSObjectProtocol

    init(center: NotificationCenter = .default, handler: any MemoryPressureHandling) {
        self.center = center
        observer = center.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil
        ) { _ in
            Task { await handler.handleMemoryPressure() }
        }
    }

    isolated deinit { center.removeObserver(observer) }
}
