import AVCore
import AVModels
import SwiftUI

/// Where a tap on a notification about model work or downloads leads.
enum NotificationDestination: Hashable, Sendable {
    case recording(RecordingID)
    case library
    case queue
    case model(ModelID)
    /// A list of models, which is in Settings.
    case models(ModelList)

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

/// The pages of Settings that list models.
enum ModelList: String, Hashable, Sendable {
    /// No page has them all: Settings itself.
    case all
    case transcription, speakers, summaries

    static func holding(_ models: [ModelID]) -> ModelList {
        let lists = Set(models.map { model -> ModelList in
            if SpeakerModels.all.contains(model) { return .speakers }
            return ModelCatalogue.summaryModels.contains(model) ? .summaries : .transcription
        })
        return lists.count == 1 ? lists.first ?? .all : .all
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

    /// Waits until nothing is open over the app's pages, then hands the tap out. Going there
    /// would take a sheet or a question away, with what was typed in it. `nil`: there is no tap
    /// to act on, or the wait was cancelled, and the tap stays.
    ///
    /// `resolved` can take a while. A later tap, a sheet or another window that came meanwhile counts,
    /// so each tap is handed out once, and only while it is still the one to act on.
    func takeWhenClear(
        resolved: @MainActor (NotificationDestination) async -> NotificationDestination = { $0 },
        isCovered: @MainActor () -> Bool = NotificationRoutes.isSomethingOpen,
        pause: @MainActor () async throws -> Void = { try await Task.sleep(for: .milliseconds(300)) }
    ) async -> NotificationDestination? {
        while let tap = ready {
            if !isCovered() {
                let page = await resolved(tap)
                guard !Task.isCancelled else { return nil }
                if tap == ready, !isCovered() {
                    pending = nil
                    return page
                }
                if tap != ready { continue }
            }
            do { try await pause() } catch { return nil }
        }
        return nil
    }

    /// A sheet, an alert, a dialog or a picker of the system, in a window on screen. The lock's
    /// own window is above.
    static func isSomethingOpen() -> Bool {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { [.foregroundActive, .foregroundInactive].contains($0.activationState) }.flatMap(\.windows)
            .contains { !$0.isHidden && $0.windowLevel == .normal && $0.rootViewController?.presentedViewController != nil }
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
