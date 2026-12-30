import AVCore
import SwiftUI

/// Every transcription model, with its size and its setup. Installing one here chooses
/// nothing.
struct AllModelsScreen: View {
    @Environment(AppServices.self) private var services
    @Environment(SettingsDependencies.self) private var dependencies
    @Environment(AppPreferences.self) private var preferences
    @State private var model = AllModelsModel()

    var body: some View {
        @Bindable var model = model
        let sections = AllModels.sections(model.entries, search: model.search, onlyOnDevice: model.onlyOnDevice, states: model.assets.states)
        List {
            Group {
                Picker("Show", selection: $model.onlyOnDevice) {
                    Text("All").tag(false)
                    Text("On device").tag(true)
                }
                .pickerStyle(.segmented)
                ForEach(sections, id: \.engine) { section in
                    Section {
                        ForEach(section.entries) { row($0) }
                    } header: {
                        Text(verbatim: LanguageNames.engine(section.engine)).foregroundStyle(AvaTheme.secondary)
                    } footer: {
                        if let about = AllModels.about(section.engine) { Text(verbatim: about).foregroundStyle(AvaTheme.secondary) }
                    }
                }
                if sections.isEmpty, !model.entries.isEmpty {
                    Text(model.search.isEmpty ? "No model is on this \(SettingsDependencies.deviceName)." : "No models found.")
                        .foregroundStyle(AvaTheme.secondary)
                }
            }
            .listRowBackground(AvaTheme.surface)
        }
        .settingsForm()
        .searchable(text: $model.search, prompt: "Search models or languages")
        .navigationTitle("All models")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: preferences.table.apple) { model.start(services: services, dependencies: dependencies, preferences: preferences) }
    }

    private func row(_ entry: ModelEntry) -> some View {
        let users = AllModels.users(of: entry, settings: preferences.languages, table: preferences.table)
        let state = model.assets.states[entry.asset]
        let status = ChoiceStatus(state: state, isPartly: model.assets.partly.contains(entry.asset), isChosen: !users.isEmpty)
        return NavigationLink {
            SpeechAssetScreen(asset: entry.asset, languages: users.isEmpty ? entry.languages : users, note: note(users))
        } label: {
            ModelRow(
                name: entry.name, detail: AllModels.rowDetail(entry.engine, bytes: model.assets.bytes(of: entry.asset)),
                isTall: state?.needsWidth == true
            ) {
                ChoiceStatusLine(status: status)
            }
        }
        .modelRowLink(isTall: state?.needsWidth == true)
        .accessibilityAddTraits(status == .chosen ? .isSelected : [])
    }

    /// Said on the model's page, above the button that removes it.
    private func note(_ users: [String]) -> String? {
        guard !users.isEmpty else { return nil }
        let names = users.map(LanguageNames.name).formatted(.list(type: .and))
        return String(localized: "Used for \(names). If you remove it, download it again before transcribing.")
    }
}
