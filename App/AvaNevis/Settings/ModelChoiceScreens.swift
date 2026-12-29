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
    /// Why the system's model cannot be chosen.
    @State private var appleProblem: SummaryAvailability?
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
        .task(id: scenePhase) { appleProblem = await SummaryModels.appleProblem(services.summaryService) }
    }

    @ViewBuilder private var apple: some View {
        let isChosen = preferences.summaryWriter == .apple
        Button { ModelChoices.choose(.apple, preferences) } label: {
            ModelRow(name: SummaryModels.name(.apple), detail: SummaryModels.detail(.apple)) {
                if isChosen {
                    ChoiceStatusLine(status: .chosen)
                } else if appleProblem == nil {
                    ChoiceStatusLine(status: .ready)
                }
            }
        }
        .disabled(appleProblem != nil)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
        if let appleProblem, let reason = SummaryWording.unavailable(appleProblem) {
            StatusLine(text: reason, tone: .warning)
            if appleProblem == .turnedOff { SettingsButton() }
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
        .accessibilityAddTraits(model.isChosen ? .isSelected : [])
        .task { await model.observe() }
    }

    private var status: ChoiceStatus {
        ChoiceStatus(
            state: model.state, isPartly: model.presentation?.title != nil && model.state == .notInstalled, isChosen: model.isChosen
        )
    }
}

struct ChoiceStatusLine: View {
    let status: ChoiceStatus

    var body: some View {
        Group {
            switch status {
            case .chosen: StatusLine(text: String(localized: "Chosen"), symbol: "checkmark")
            case .chosenNeedsSetup: StatusLine(text: String(localized: "Chosen, not set up"), tone: .warning)
            case .ready: StatusLine(text: String(localized: "Ready"), tone: .success)
            case .notSetUp: StatusLine(text: String(localized: "Not set up"), symbol: "arrow.down.circle")
            case .partly: StatusLine(text: String(localized: "Partly downloaded"), symbol: "arrow.down.circle.dotted")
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
                    ChoiceRow(model: row, name: SpeakerModels.name(row.model), detail: detail(row)) { ModelChoicePage(model: row.model) }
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

    /// The size of what is still to be downloaded, or of the model.
    private func detail(_ row: ModelSetupModel) -> String? {
        let size = row.facts?.downloadBytes.map(ModelSetupPresentation.bytes) ?? ""
        guard row.model == ModelCatalogue.speakersNemotron else { return size }
        return String(localized: "Up to 8 speakers. Needs Community-1.") + " " + size
    }
}
