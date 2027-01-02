import SwiftUI

/// The first setup, over the whole app until it is finished or skipped.
struct SetupScreen: View {
    private let given: RecordModel?
    private let onFinished: @MainActor (RecordModel, SetupDestination?) -> Void
    @State private var state: (record: RecordModel, flow: SetupFlow)?
    @Environment(AppPreferences.self) private var preferences
    @Environment(AppServices.self) private var services
    @Environment(\.setupSystem) private var system

    /// `onFinished` runs once, after `firstLaunchDone` was set, with the model of the try-out:
    /// Record goes on with it and says what became of the recording.
    init(record: RecordModel? = nil, onFinished: @escaping @MainActor (RecordModel, SetupDestination?) -> Void) {
        given = record
        self.onFinished = onFinished
    }

    var body: some View {
        if let state {
            SetupPages(flow: state.flow, record: state.record)
        } else {
            AvaTheme.background.ignoresSafeArea().onAppear {
                let record = given ?? RecordModel(services: services, preferences: preferences, system: system)
                let flow = SetupFlow(preferences: preferences) { destination in onFinished(record, destination) }
                state = (record, flow)
            }
        }
    }
}

private struct SetupPages: View {
    @State var flow: SetupFlow
    let record: RecordModel

    var body: some View {
        Group {
            if flow.awaitsLegacyMigration {
                AvaTheme.background.ignoresSafeArea()
            } else {
                NavigationStack(path: $flow.path) {
                    SetupStepPage(step: .language)
                        .navigationDestination(for: SetupStep.self) { SetupStepPage(step: $0) }
                }
            }
        }
        .environment(flow)
        .environment(record)
        .background(AvaTheme.background)
        .interactiveDismissDisabled()
        // The recorder can be at work already: another window has the same setup.
        .task {
            await record.activate()
            flow.migrateIfNeeded(hasOpenRecording: record.display.controls != .start)
        }
        .onChange(of: record.display.controls != .start, initial: true) { _, isOpen in
            if isOpen { flow.showRecording() }
        }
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
        case .tryOut: TryOutStep()
        case .summaries: SummariesStep()
        }
    }
}
