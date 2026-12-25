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
    @ObservationIgnored private let preferred: () async -> TranscriptionRequest?

    /// - Parameters:
    ///   - openModelSetup: shows the model setup screen.
    ///   - preferredRequest: the engine and language chosen in Settings, offered
    ///     first when an audio-only recording is transcribed.
    init(openModelSetup: @escaping () -> Void, preferredRequest: @escaping () async -> TranscriptionRequest? = { nil }) {
        modelSetup = openModelSetup
        preferred = preferredRequest
    }

    func openModelSetup() { modelSetup() }
    func preferredRequest() async -> TranscriptionRequest? { await preferred() }
}

/// What History shows beside or on top of its list.
enum HistoryPage: Hashable, Sendable {
    case recording(HistorySelection)
    case recentlyDeleted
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
