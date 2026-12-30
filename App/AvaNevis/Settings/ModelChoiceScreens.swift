import AVCore
import AVModels
import SwiftUI

/// Which model writes summaries. Pushed from Settings, and in a sheet from a recording.
/// Opening it or a row never downloads anything.
struct SummaryModelScreen: View {
    var fit = SummaryModelFit.thisDevice
    @Environment(AppServices.self) private var services
    @Environment(SettingsDependencies.self) private var dependencies: SettingsDependencies?
    @Environment(AppPreferences.self) private var preferences: AppPreferences?

    var body: some View {
        if let dependencies, let preferences {
            SummaryModelList(fit: fit, rows: (fit == .fits ? ModelCatalogue.summaryModels : []).map {
                ModelSetupModel(model: $0, services: services, dependencies: dependencies, preferences: preferences)
            })
        }
    }
}

private struct SummaryModelList: View {
    let fit: SummaryModelFit
    @State var rows: [ModelSetupModel]
    /// Why the system's model cannot be chosen, once that is known.
    @State private var appleProblem: SummaryAvailability?
    @State private var isAppleKnown = false
    @Environment(AppServices.self) private var services
    @Environment(AppPreferences.self) private var preferences
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Form {
            Section {
                apple
                ForEach(rows, id: \.model) { row in
                    ChoiceRow(model: row, name: SummaryModels.name(.downloaded(row.model)), detail: SummaryModels.detail(.downloaded(row.model))) {
                        ModelChoicePage(model: row.model)
                    }
                }
                if let explanation = SummaryModels.explanation(fit) {
                    Text(verbatim: explanation).foregroundStyle(AvaTheme.secondary)
                }
            } footer: {
                Text("Nothing is downloaded until you agree to it.").foregroundStyle(AvaTheme.secondary)
            }
            .listRowBackground(AvaTheme.surface)
        }
        .settingsForm()
        .navigationTitle("Summary model")
        .navigationBarTitleDisplayMode(.inline)
        .task { await ModelChoices.adopt(preferences, models: services.models) }
        // Again after a visit to Settings.
        .task(id: scenePhase) {
            isAppleKnown = false
            let problem = await SummaryModels.appleProblem(services.summaryService)
            guard !Task.isCancelled else { return }
            appleProblem = problem
            isAppleKnown = true
        }
    }

    @ViewBuilder private var apple: some View {
        let status = ChoiceStatus.apple(isKnown: isAppleKnown, problem: appleProblem, isChosen: preferences.summaryWriter == .apple)
        if let appleProblem, let reason = SummaryWording.unavailable(appleProblem) {
            ModelRow(name: SummaryModels.name(.apple), isTall: true) {
                StatusLine(text: reason, tone: .warning).font(AvaTheme.metadata)
            }
            if appleProblem == .turnedOff { SettingsButton() }
        } else {
            Button { ModelChoices.choose(.apple, preferences) } label: {
                ModelRow(name: SummaryModels.name(.apple), detail: SummaryModels.detail(.apple)) {
                    if let status { ChoiceStatusLine(status: status) }
                }
            }
            .disabled(!isAppleKnown || appleProblem != nil)
            .accessibilityAddTraits(status == .chosen ? .isSelected : [])
        }
    }
}

/// A downloadable model in a chooser: its row opens its setup.
struct ChoiceRow<Page: View>: View {
    let model: ModelSetupModel
    let name: String
    var detail: String?
    @ViewBuilder let page: () -> Page

    var body: some View {
        NavigationLink {
            page()
        } label: {
            ModelRow(name: name, detail: detail, isTall: model.state?.needsWidth == true) {
                ChoiceStatusLine(status: status)
            }
        }
        .modelRowLink(isTall: model.state?.needsWidth == true)
        .accessibilityAddTraits(status == .chosen ? .isSelected : [])
        .task { await model.observe() }
    }

    private var status: ChoiceStatus {
        ChoiceStatus(
            state: model.state, isPartly: model.presentation?.title != nil && model.state == .notInstalled,
            isChosen: model.isChosen
        )
    }
}

struct ChoiceStatusLine: View {
    let status: ChoiceStatus

    var body: some View {
        Group {
            switch status {
            case .chosen: MarkLine.inUse
            case .chosenNeedsSetup: MarkLine.downloadNeeded
            case .ready:
                MarkLine.onDevice(spoken: String(localized: "Installed on this \(SettingsDependencies.deviceName), not in use"))
            case .notSetUp: MarkLine.notDownloaded
            case .partly: MarkLine.partly
            case .state(let state): ModelStatus(state: state)
            case .checking: StatusLine(text: String(localized: "Checking"), symbol: "hourglass")
            }
        }
        .font(AvaTheme.metadata)
    }
}

/// The setup of one summary or speaker model.
struct ModelChoicePage: View {
    let model: ModelID
    @Environment(AppServices.self) private var services
    @Environment(SettingsDependencies.self) private var dependencies: SettingsDependencies?
    @Environment(AppPreferences.self) private var preferences: AppPreferences?

    var body: some View {
        SetupPage {
            if let dependencies, let preferences {
                DownloadSetup(model: ModelSetupModel(model: model, services: services, dependencies: dependencies, preferences: preferences))
            }
        }
        .navigationTitle(SpeakerModels.all.contains(model) ? SpeakerModels.name(model) : SummaryModels.name(.downloaded(model)))
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// The models that find speakers. In Settings, and in a sheet from a transcript.
struct SpeakerSetupScreen: View {
    @Environment(AppServices.self) private var services
    @Environment(SettingsDependencies.self) private var dependencies: SettingsDependencies?
    @Environment(AppPreferences.self) private var preferences: AppPreferences?

    var body: some View {
        if let dependencies, let preferences {
            SpeakerModelList(rows: SpeakerModels.all.map {
                ModelSetupModel(model: $0, services: services, dependencies: dependencies, preferences: preferences)
            })
        }
    }
}

private struct SpeakerModelList: View {
    @State var rows: [ModelSetupModel]
    @Environment(AppServices.self) private var services
    @Environment(AppPreferences.self) private var preferences

    private var isReady: Bool { rows.first { $0.isChosen }?.state?.isUsable == true }

    var body: some View {
        @Bindable var preferences = preferences
        Form {
            Section {
                ForEach(rows, id: \.model) { row in
                    ChoiceRow(model: row, name: SpeakerModels.name(row.model), detail: row.speakerDetail) { ModelChoicePage(model: row.model) }
                }
            } header: {
                if !isReady {
                    Text("Once set up, speakers are found on this \(SettingsDependencies.deviceName) after each new transcription.")
                        .foregroundStyle(AvaTheme.secondary)
                        .textCase(nil)
                }
            } footer: {
                Text("Nothing is downloaded until you agree to it.").foregroundStyle(AvaTheme.secondary)
            }
            .listRowBackground(AvaTheme.surface)
            if rows.contains(where: { $0.state?.isUsable == true }) {
                Section {
                    Toggle("Find speakers automatically", isOn: $preferences.findsSpeakersAutomatically).tint(AvaTheme.deep)
                } footer: {
                    Text("After each new transcription. When off, you can still find them in any recording.")
                        .foregroundStyle(AvaTheme.secondary)
                }
                .listRowBackground(AvaTheme.surface)
            }
        }
        .settingsForm()
        .navigationTitle("Find speakers")
        .navigationBarTitleDisplayMode(.inline)
        .task { await ModelChoices.adopt(preferences, models: services.models) }
    }
}
