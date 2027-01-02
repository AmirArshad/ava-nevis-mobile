import AVCore
import AVModels
import SwiftUI

/// The page about finding speakers: one model, and the others behind a button. Pure.
enum SetupSpeakers {
    /// The model the page is about.
    /// - Parameters:
    ///   - kept: agreed to on this page. A failure stays where it happened.
    ///   - states: with what each model needs besides itself.
    static func shown(kept: ModelID?, chosen: ModelID?, wanted: ModelID?, states: [ModelID: ModelSetupState]) -> ModelID {
        if let wanted, states[wanted]?.isArriving == true { return wanted }
        return kept ?? SpeakerModels.suggested(chosen: chosen, wanted: wanted, states: states)
    }

    enum Next: Equatable {
        /// Its card has the button.
        case nothing
        /// It is in use or on its way.
        case goOn
        /// It is on its way for another transcript, and the one the page was opened from was not asked for.
        case label
        case use
    }

    /// - Parameter canLabel: the page was opened from a transcript that waits for no labels yet.
    static func next(_ model: ModelID, state: ModelSetupState?, chosen: ModelID?, canLabel: Bool = false) -> Next {
        guard let state else { return .nothing }
        if state.isUsable { return model == chosen ? .goOn : .use }
        guard state.isArriving else { return .nothing }
        return canLabel ? .label : .goOn
    }
}

struct SpeakersStep: View {
    @Environment(AppPreferences.self) private var preferences
    @Environment(AppServices.self) private var services
    @Environment(SettingsDependencies.self) private var dependencies

    var body: some View {
        SpeakersPage(rows: SpeakerModels.offered.map {
            ModelSetupModel(model: $0, services: services, dependencies: dependencies, preferences: preferences)
        })
    }
}

private struct SpeakersPage: View {
    @State var rows: [ModelSetupModel]
    @State private var kept: ModelID?
    @State private var showsOthers = false
    @Environment(SetupFlow.self) private var flow: SetupFlow?
    @Environment(AppPreferences.self) private var preferences
    @Environment(AppServices.self) private var services
    @Environment(\.recordingToLabel) private var recordingToLabel
    @Environment(\.labelsAreAskedFor) private var labelsAreAskedFor
    @Environment(\.dismiss) private var dismiss

    private var advance: SetupAdvance { SetupAdvance(flow: flow, dismiss: dismiss) }

    /// `nil` until both were looked at: which one is offered depends on what is here.
    private var shown: ModelSetupModel? {
        let states = Dictionary(uniqueKeysWithValues: rows.compactMap { row in row.state.map { (row.model, $0) } })
        guard states.count == rows.count else { return nil }
        let model = SetupSpeakers.shown(kept: kept, chosen: preferences.speakerModel, wanted: preferences.wantedSpeakerModel, states: states)
        return rows.first { $0.model == model }
    }

    var body: some View {
        let shown = shown
        SetupFrame(.speakers, title: String(localized: "Find speakers"), isOptional: true, action: shown.flatMap(action)) {
            // Closer than sections, because the row is often not there.
            VStack(alignment: .leading, spacing: AvaTheme.gap) {
                Text("Label each speaker in new transcripts on this \(SettingsDependencies.deviceName).").foregroundStyle(AvaTheme.secondary)
                LabellingNote(state: shown?.state)
                if flow != nil { TransferRow(SetupTransfers.items(preferences, on: .speakers)) }
            }
            if let shown {
                if shown.state?.isUsable == true { here(shown) } else {
                    SetupConsent(model: shown) {
                        kept = shown.model
                        flow?.next(from: .speakers)
                    }
                }
                Button("Other options") { showsOthers = true }.contentButton(.quiet)
            } else {
                ProgressView("Checking what is installed").frame(maxWidth: .infinity)
            }
        }
        .sheet(isPresented: $showsOthers) {
            NavigationStack {
                SpeakerSetupScreen()
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showsOthers = false } } }
            }
        }
        // What is chosen there is what the page is about.
        .onChange(of: preferences.speakerModel) { kept = nil }
        .onChange(of: preferences.wantedSpeakerModel) { if let wanted = preferences.wantedSpeakerModel { kept = wanted } }
        .task { await ModelChoices.adopt(preferences, models: services.models) }
        .task {
            await withTaskGroup(of: Void.self) { group in
                // Not as rows: a card takes its model from here, with the free space.
                for row in rows { group.addTask { await row.observe() } }
            }
        }
    }

    private func here(_ model: ModelSetupModel) -> some View {
        SetupCard {
            ModelRow(name: String(localized: "Speaker labels")) {
                Group {
                    if model.isChosen { MarkLine.inUse } else {
                        MarkLine.onDevice(spoken: String(localized: "Installed on this \(SettingsDependencies.deviceName), not in use"))
                    }
                }
                .font(AvaTheme.metadata)
            }
        }
    }

    private func action(_ model: ModelSetupModel) -> SetupAction? {
        switch SetupSpeakers.next(model.model, state: model.state, chosen: preferences.speakerModel,
                                   canLabel: recordingToLabel != nil && !labelsAreAskedFor) {
        case .nothing: nil
        case .goOn: advance.action(from: .speakers)
        case .label:
            // The page stays: it then says what happens, and its button is Done.
            SetupAction(title: String(localized: "Label this recording too")) {
                guard let recordingToLabel else { return }
                ModelChoices.label(recordingToLabel, after: model.model, preferences, services.speakerService)
            }
        case .use:
            SetupAction(title: String(localized: "Use to find speakers")) {
                ModelChoices.useSpeakers(model.model, labelling: recordingToLabel, preferences, services.speakerService)
                advance(from: .speakers)
            }
        }
    }
}
