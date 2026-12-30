import AVCore
import Foundation

/// What History needs from the rest of the app. The app's root owns one and
/// puts it in the environment: `.environment(historyHost)`. Without it the
/// screens still work; they then name Settings in words instead of offering a button.
///
/// A class and not a closure in the environment, so that readers are not
/// redrawn each time the root is.
@MainActor
@Observable
final class HistoryHost {
    @ObservationIgnored private let modelSetup: () -> Void

    /// - Parameter openModelSetup: shows the model setup screen.
    init(openModelSetup: @escaping () -> Void) {
        modelSetup = openModelSetup
    }

    func openModelSetup() { modelSetup() }
}

/// What History shows beside or on top of its list.
enum HistoryPage: Hashable, Sendable {
    case recording(HistorySelection)
    case recentlyDeleted
    /// The order of all model work and the downloads.
    case queue
}

/// A recording to show and, from a search hit, the place in it.
struct HistorySelection: Hashable, Sendable {
    var id: RecordingID
    var position: TimeInterval?

    init(_ id: RecordingID, at position: TimeInterval? = nil) {
        self.id = id
        self.position = position
    }
}
