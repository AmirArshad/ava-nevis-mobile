import AVCore
import SwiftUI

/// The languages the person speaks, what each needs and who takes it.
struct LanguagesScreen: View {
    @Environment(AppPreferences.self) private var preferences
    @Environment(AppServices.self) private var services
    @Environment(SettingsDependencies.self) private var dependencies
    @State private var assets = AssetStates()

    private var device: String { SettingsDependencies.deviceName }

    var body: some View {
        @Bindable var preferences = preferences
        let table = preferences.table
        Form {
            Group {
                LanguageSections(settings: $preferences.languages, table: table)
                Section {
                } footer: {
                    VStack(alignment: .leading, spacing: AvaTheme.gap) {
                        if let pick = preferences.startPick {
                            Text("New recordings start on \(LanguageNames.name(pick)).")
                        }
                        if let kept = keptLine(table) { Text(verbatim: kept) }
                    }
                    .foregroundStyle(AvaTheme.secondary)
                }
                downloads(table)
                Section {
                    Picker("Preferred engine", selection: Binding {
                        preferences.languages.preferred
                    } set: {
                        preferences.languages.setPreferred($0)
                    }) {
                        Text(verbatim: LanguageNames.engine(.parakeetV3)).tag(EngineID.parakeetV3)
                        Text(verbatim: LanguageNames.engine(.appleSpeech)).tag(EngineID.appleSpeech)
                    }
                } footer: {
                    Text("Used when both work equally well.").foregroundStyle(AvaTheme.secondary)
                }
            }
            .listRowBackground(AvaTheme.surface)
        }
        .settingsForm()
        .navigationTitle("Languages")
        .centredTitleWhenWide()
        .task { await preferences.readSystemLanguages(services.transcription) }
        .task(id: known(table)) { await assets.follow(known(table), services: services, speech: dependencies.speech) }
    }

    /// Needed, or installed before and still there to be removed.
    private func known(_ table: EngineTable) -> [SpeechAsset] {
        var assets = needed(table).map(\.asset) + [.parakeet]
        assets += table.tiny.map { .tinyASR($0.model) }
        assets += preferences.speechPackLanguages.map(SpeechAsset.appleSpeech)
        var seen: Set<SpeechAsset> = []
        return assets.filter { seen.insert($0).inserted }
    }

    private func needed(_ table: EngineTable) -> [(asset: SpeechAsset, languages: [String])] {
        LanguageDownloads.needed(preferences.languages, table: table)
    }

    @ViewBuilder private func downloads(_ table: EngineTable) -> some View {
        let needed = needed(table)
        let others = known(table).filter { asset in
            !needed.contains { $0.asset == asset } && assets.states[asset] != nil && assets.states[asset] != .notInstalled
        }
        let rows = needed + others.map { asset in
            (asset: asset, languages: table.tiny.filter { .tinyASR($0.model) == asset }.map(\.language))
        }
        if !rows.isEmpty {
            Section {
                ForEach(rows, id: \.asset) { row in
                    NavigationLink { SpeechAssetScreen(asset: row.asset, languages: row.languages) } label: {
                        AssetRow(asset: row.asset, languages: row.languages, assets: assets)
                    }
                }
            } header: {
                Text("Downloads").foregroundStyle(AvaTheme.secondary)
            } footer: {
                Text("Nothing is downloaded until you agree to it.").foregroundStyle(AvaTheme.secondary)
            }
        }
    }

    /// The one line where an earlier choice goes against what the app would do now.
    private func keptLine(_ table: EngineTable) -> String? {
        guard let kept = preferences.languages.kept else { return nil }
        guard let engine = kept.engine else {
            return String(localized: "No engine is chosen, as before. Recordings are saved and wait until you change your languages.")
        }
        guard let language = kept.language, table.engine(for: language) != engine else { return nil }
        return String(localized: "Your earlier choice, \(LanguageNames.engine(engine)), stays for \(LanguageNames.name(language)) until you change your languages.")
    }
}

enum LanguageDownloads {
    /// Each download once: what the chosen languages need, or what an earlier choice goes on
    /// with.
    @MainActor
    static func needed(_ settings: LanguageSettings, table: EngineTable) -> [(asset: SpeechAsset, languages: [String])] {
        guard let kept = settings.kept else { return table.downloads(for: settings.languages) }
        guard let engine = kept.engine, let asset = TranscriptionRequest(engine: engine, language: kept.language).asset else { return [] }
        return [(asset, kept.language.map { [$0] } ?? [])]
    }
}

/// A download with its size and what it is doing.
struct AssetRow: View {
    let asset: SpeechAsset
    let languages: [String]
    let assets: AssetStates

    var body: some View {
        ModelRow(name: LanguageNames.asset(asset, languages: languages), detail: detail) {
            if let state = assets.states[asset] {
                ModelStatus(state: state)
            } else {
                StatusLine(text: String(localized: "Checking"), symbol: "hourglass").font(AvaTheme.metadata)
            }
        }
    }

    private var detail: String {
        let size = assets.bytes(of: asset).map { ImportWording.size($0) } ?? String(localized: "Size unavailable")
        // The name says the language already, except Parakeet's.
        guard asset == .parakeet, !languages.isEmpty else { return size }
        return size + " · " + languages.map(LanguageNames.name).formatted(.list(type: .and))
    }
}

/// The checked languages, the way to more and the usual one. In Settings and at first launch.
struct LanguageSections: View {
    @Binding var settings: LanguageSettings
    let table: EngineTable
    @State private var isAdding = false

    var body: some View {
        Section {
            ForEach(settings.languages, id: \.self) { language in row(language) }
            Button("Add language…", systemImage: "plus") { isAdding = true }
                .languageSheet(isPresented: $isAdding, selection: nil) { settings.add($0) }
        } header: {
            Text("Languages you speak").foregroundStyle(AvaTheme.secondary)
        } footer: {
            if settings.languages.count > 1 {
                Text("To remove your usual language, choose another one first.").foregroundStyle(AvaTheme.secondary)
            }
        }
        if settings.languages.count > 1 {
            Section {
                Picker("Usual language", selection: Binding { settings.usual } set: { if let language = $0 { settings.setUsual(language) } }) {
                    ForEach(settings.languages, id: \.self) { Text(verbatim: LanguageNames.name($0)).tag(String?.some($0)) }
                }
            }
        }
    }

    private func row(_ language: String) -> some View {
        let engine = settings.request(for: .language(language), table: table)?.engine
        let isUsual = language == settings.usual
        return Button {
            settings.remove(language)
        } label: {
            HStack(spacing: AvaTheme.gap) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: LanguageNames.name(language)).foregroundStyle(AvaTheme.ink)
                    Group {
                        if let engine, engine != .unassigned {
                            Text(verbatim: LanguageNames.engine(engine))
                        } else if table.engine(for: language) == nil {
                            Text("Recordings will wait.")
                        }
                        if table.isWeak(language) { Text(verbatim: LanguageNames.weak) }
                    }
                    .font(.footnote)
                    .foregroundStyle(AvaTheme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: AvaTheme.gap)
                Image(systemName: "checkmark").foregroundStyle(AvaTheme.accent).accessibilityHidden(true)
            }
            .frame(minHeight: AvaTheme.target)
            .contentShape(.rect)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(isUsual ? String(localized: "usual language") : "")
        .accessibilityAddTraits(.isSelected)
    }
}
