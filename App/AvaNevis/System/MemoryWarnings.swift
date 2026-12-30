import AVLibrary
import AVWork
import UIKit

/// Something that can give memory back when the system runs short of it.
protocol MemoryPressureHandling: Sendable {
    func handleMemoryPressure() async
}

extension WorkQueue: MemoryPressureHandling {
    func handleMemoryPressure() async { await memoryWarning() }
}

extension FileRecordingLibrary: MemoryPressureHandling {
    func handleMemoryPressure() { releaseCaches() }
}

/// Passes the system's memory warning on. Without it a loaded model stays in memory
/// until the system ends the app, and with it a running recording.
@MainActor
final class MemoryWarnings {
    private let center: NotificationCenter
    private let observer: any NSObjectProtocol

    /// Each handler is told on its own: none waits for another.
    init(center: NotificationCenter = .default, handlers: [any MemoryPressureHandling]) {
        self.center = center
        observer = center.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil
        ) { _ in
            for handler in handlers {
                Task { await handler.handleMemoryPressure() }
            }
        }
    }

    isolated deinit { center.removeObserver(observer) }
}
