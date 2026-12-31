import SwiftUI

/// The first setup, over the whole app until it is finished or skipped.
struct SetupScreen: View {
    private let onFinished: @MainActor () -> Void
    @Environment(AppPreferences.self) private var preferences
    @Environment(AppServices.self) private var services
    @Environment(SettingsDependencies.self) private var dependencies

    /// `onFinished` runs once, after `firstLaunchDone` was set.
    init(onFinished: @escaping @MainActor () -> Void) { self.onFinished = onFinished }

    var body: some View {
        SetupPages(
            flow: SetupFlow(preferences: preferences, onFinished: onFinished),
            transfers: SetupTransfersModel(services: services, dependencies: dependencies, preferences: preferences)
        )
    }
}

private struct SetupPages: View {
    @State var flow: SetupFlow
    @State var transfers: SetupTransfersModel

    var body: some View {
        NavigationStack(path: $flow.path) {
            SetupStepPage(step: .language)
                .navigationDestination(for: SetupStep.self) { SetupStepPage(step: $0) }
        }
        .environment(flow)
        .environment(transfers)
        .background(AvaTheme.background)
        .interactiveDismissDisabled()
        .task { await transfers.follow() }
    }
}

/// One step, in the first setup or opened alone from Settings.
struct SetupStepPage: View {
    let step: SetupStep

    var body: some View {
        switch step {
        case .language: LanguageStep()
        case .speech: SpeechStep()
        case .speakers: SpeakersStep()
        case .tryOut: SetupFrame(.tryOut, title: String(localized: "Try recording")) {}
        case .summaries: SetupFrame(.summaries, title: String(localized: "Summaries"), isOptional: true) {}
        }
    }
}
