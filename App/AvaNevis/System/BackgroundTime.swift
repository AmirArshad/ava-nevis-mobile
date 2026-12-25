import UIKit

/// Asks the system not to suspend the app while something short is finished. When a
/// recording is stopped from the Lock Screen the microphone closes first, and from
/// then on nothing else keeps the app running while the file is saved.
///
/// The system decides how much time there is. A save it cuts off loses nothing: the
/// capture is still on disk and is offered for recovery.
@MainActor
final class BackgroundTime {
    private var task = UIBackgroundTaskIdentifier.invalid

    init(_ name: String) {
        task = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
    }
}
