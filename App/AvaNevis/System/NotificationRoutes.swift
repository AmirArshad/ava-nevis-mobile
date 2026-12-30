import AVCore
import AVModels
import SwiftUI

/// Where a tap on a notification about model work or downloads leads.
enum NotificationDestination: Hashable, Sendable {
    case recording(RecordingID)
    case library
    case queue
    case model(ModelID)
    /// The list of models, which is in Settings.
    case models

    /// What is gone since the notification was posted leads to Library. Ask only once the app
    /// is open: the library and the lock come first.
    func resolved(library: any RecordingLibrary, models: any ModelSetupService) async -> NotificationDestination {
        switch self {
        case .recording(let id):
            return (try? await library.recording(id)) != nil ? self : .library
        case .model(let id):
            return await models.models().contains { $0.id == id } ? self : .library
        case .library, .queue, .models:
            return self
        }
    }
}

/// The tap that waits to be acted on. While the app is starting or locked it waits.
@MainActor
@Observable
final class NotificationRoutes {
    /// The one the system's taps and the root view meet at.
    static let shared = NotificationRoutes()

    private var pending: NotificationDestination?
    @ObservationIgnored var access: @MainActor () -> RecordingStartAccess

    init(access: @escaping @MainActor () -> RecordingStartAccess = { .loading }) { self.access = access }

    /// The latest tap counts.
    func tapped(_ destination: NotificationDestination) { pending = destination }

    /// The tap that may be acted on now. Read in a view body, it follows the lock and the start
    /// of the app.
    var ready: NotificationDestination? { access() == .open ? pending : nil }

    /// Hands it out once, so that of two windows only one goes there.
    func take() -> NotificationDestination? {
        guard let ready else { return nil }
        pending = nil
        return ready
    }
}

/// The page of one downloaded model, in a sheet.
struct NotifiedModelPage: View {
    let model: ModelID

    var body: some View {
        if SpeakerModels.all.contains(model) || ModelCatalogue.summaryModels.contains(model) {
            ModelChoicePage(model: model)
        } else if model == ModelCatalogue.parakeetV3 {
            SpeechAssetScreen(asset: .parakeet)
        } else {
            SpeechAssetScreen(asset: .tinyASR(model), languages: TinyASRLanguage.offered.filter { $0.model == model }.map(\.language))
        }
    }
}
