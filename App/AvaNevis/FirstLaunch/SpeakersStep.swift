import AVCore
import AVModels
import SwiftUI

/// The page about finding speakers. Pure.
enum SetupSpeakers {
    /// The better one first.
    static let models = [ModelCatalogue.speakersNemotron, ModelCatalogue.speakers]

    /// - Parameter bytes: what is still to be downloaded for it. Not said once it is here.
    static func title(_ model: ModelID, bytes: Int64?, isHere: Bool) -> String {
        let what = model == ModelCatalogue.speakersNemotron
            ? String(localized: "Up to 8 speakers") : String(localized: "No speaker limit")
        guard !isHere, let bytes else { return what }
        return QueueWording.joined([what, ModelSetupPresentation.bytes(bytes)])
    }

    static func detail(_ model: ModelID) -> String {
        let reason = model == ModelCatalogue.speakersNemotron
            ? String(localized: "Best in our tests") : String(localized: "Smaller download")
        return QueueWording.joined([SpeakerModels.name(model), reason])
    }

    enum Next: Equatable {
        /// None is selected, or its card has the button.
        case nothing
        /// It is in use or on its way.
        case goOn
        case use
    }

    static func next(selected: ModelID?, state: ModelSetupState?, chosen: ModelID?) -> Next {
        guard let selected, let state else { return .nothing }
        if state.isUsable { return selected == chosen ? .goOn : .use }
        return state.isArriving ? .goOn : .nothing
    }
}

struct SpeakersStep: View {
    @Environment(AppPreferences.self) private var preferences
    @Environment(AppServices.self) private var services
    @Environment(SettingsDependencies.self) private var dependencies

    var body: some View {
        SpeakersPage(rows: SetupSpeakers.models.map {
            ModelSetupModel(model: $0, services: services, dependencies: dependencies, preferences: preferences)
        })
    }
}

private struct SpeakersPage: View {
    @State var rows: [ModelSetupModel]
    @State private var picked: ModelID?
    @Environment(SetupFlow.self) private var flow: SetupFlow?
    @Environment(AppPreferences.self) private var preferences
    @Environment(AppServices.self) private var services
    @Environment(SettingsDependencies.self) private var dependencies
    @Environment(\.dismiss) private var dismiss

    private var advance: SetupAdvance { SetupAdvance(flow: flow, dismiss: dismiss) }
    /// Nothing is selected for somebody who never chose one.
    private var selected: ModelID? { picked ?? preferences.wantedSpeakerModel ?? preferences.speakerModel }

    var body: some View {
        let state = rows.first { $0.model == selected }?.state
        SetupFrame(.speakers, title: String(localized: "Find speakers"), isOptional: true, action: action(state)) {
            Text("Label each speaker in new transcripts on this \(SettingsDependencies.deviceName).").foregroundStyle(AvaTheme.secondary)
            SetupTransferRow(besides: .speakers)
            SetupCard {
                ForEach(rows, id: \.model) { row in
                    if row.model != rows.first?.model { Hairline() }
                    let isHere = row.state?.isUsable == true
                    SetupChoice(
                        title: SetupSpeakers.title(row.model, bytes: row.facts?.downloadBytes, isHere: isHere),
                        detail: SetupSpeakers.detail(row.model), isSelected: row.model == selected
                    ) { picked = row.model } mark: {
                        if isHere {
                            if row.isChosen { MarkLine.inUse } else {
                                MarkLine.onDevice(spoken: String(localized: "Installed on this \(SettingsDependencies.deviceName), not in use"))
                            }
                        }
                    }
                }
            }
            if let selected, let state, !state.isUsable {
                DownloadSetup(
                    model: ModelSetupModel(model: selected, services: services, dependencies: dependencies, preferences: preferences)
                ) { flow?.next(from: .speakers) }
                .id(selected)
            }
        }
        .task { await ModelChoices.adopt(preferences, models: services.models) }
        .task {
            await withTaskGroup(of: Void.self) { group in
                for row in rows { group.addTask { await row.observe(forRow: true) } }
            }
        }
    }

    private func action(_ state: ModelSetupState?) -> SetupAction? {
        switch SetupSpeakers.next(selected: selected, state: state, chosen: preferences.speakerModel) {
        case .nothing: nil
        case .goOn: advance.action(from: .speakers)
        case .use:
            SetupAction(title: String(localized: "Use to find speakers")) {
                ModelChoices.chooseSpeakers(selected, preferences)
                advance(from: .speakers)
            }
        }
    }
}
