import AVCore
import SwiftUI

/// The languages the person speaks, what each needs and who takes it.
struct LanguagesScreen: View {
    @Environment(AppPreferences.self) private var preferences
    @Environment(AppServices.self) private var services
    @Environment(SettingsDependencies.self) private var dependencies
    @State private var assets = AssetStates()
    /// Packs from Apple that the app has and nothing on this page asks for.
    @State private var claimed: [String] = []

    var body: some View {
        @Bindable var preferences = preferences
        let table = preferences.table
        Form {
            Group {
                LanguageSections(
                    settings: $preferences.languages, table: table, title: String(localized: "Languages you speak"),
                    facts: [startLine, keptLine(table)].compactMap(\.self)
                )
                downloads(table)
                if table.dependsOnPreference(preferences.languages.languages) {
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
                        Text("Used when a language can use either engine.").foregroundStyle(AvaTheme.secondary)
                    }
                }
            }
            .listRowBackground(AvaTheme.surface)
        }
        .settingsForm()
        .navigationTitle("Languages")
        .centredTitleWhenWide()
        .task { await preferences.readSystemLanguages(services.transcription) }
        .task(id: listedPacks(table)) { claimed = await LanguageDownloads.claimed(besides: listedPacks(table), speech: dependencies.speech) }
        .task(id: known(table)) { await assets.follow(known(table), services: services, speech: dependencies.speech) }
    }

    /// Needed, or installed before and still there to be removed.
    private func known(_ table: EngineTable) -> [SpeechAsset] {
        var assets = needed(table).map(\.asset) + [.parakeet]
        assets += table.tiny.map { .tinyASR($0.model) }
        assets += (preferences.speechPackLanguages + claimed).map(SpeechAsset.appleSpeech)
        var seen: Set<SpeechAsset> = []
        return assets.filter { seen.insert($0).inserted }
    }

    private func listedPacks(_ table: EngineTable) -> [String] {
        needed(table).compactMap { if case .appleSpeech(let language) = $0.asset { language } else { nil } }
            + preferences.speechPackLanguages
    }

    private var startLine: String? {
        preferences.startPick.map { String(localized: "New recordings start on \(LanguageNames.name($0)).") }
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
            return String(localized: "Not transcribing yet. Recordings are saved and wait until you change your languages.")
        }
        guard let language = kept.language, table.engine(for: language) != engine else { return nil }
        return String(localized: "Still using \(LanguageNames.engine(engine)) for \(LanguageNames.name(language)) until you change your languages.")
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

    /// Apple's packs that the app has claimed, also before the languages could be chosen,
    /// without those of `listed`.
    static func claimed(besides listed: [String], speech: any SpeechLanguageSetup) async -> [String] {
        var others: [String] = []
        for language in await speech.reservedLanguages() {
            var isListed = false
            for other in listed where !isListed { isListed = await speech.isSamePack(language, other) }
            if !isListed { others.append(language) }
        }
        return others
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
    let title: String
    /// Directly under the title.
    var introduction: String?
    /// Under the last of the sections.
    var facts: [String] = []
    @State private var isAdding = false

    private var hasSeveral: Bool { settings.languages.count > 1 }

    var body: some View {
        Section {
            ForEach(settings.languages, id: \.self) { language in row(language) }
            Button("Add language…", systemImage: "plus") { isAdding = true }
                .languageSheet(isPresented: $isAdding, selection: nil) { settings.add($0) }
        } header: {
            VStack(alignment: .leading, spacing: AvaTheme.small) {
                Text(verbatim: title)
                if let introduction { Text(verbatim: introduction).font(.footnote) }
            }
            .foregroundStyle(AvaTheme.secondary)
        } footer: {
            if hasSeveral {
                Text("Change your usual language before removing it.").foregroundStyle(AvaTheme.secondary)
            } else {
                factLines
            }
        }
        if hasSeveral {
            Section {
                Picker("Usual language", selection: Binding { settings.usual } set: { if let language = $0 { settings.setUsual(language) } }) {
                    ForEach(settings.languages, id: \.self) { Text(verbatim: LanguageNames.name($0)).tag(String?.some($0)) }
                }
            } footer: { factLines }
        }
    }

    @ViewBuilder private var factLines: some View {
        if !facts.isEmpty {
            VStack(alignment: .leading, spacing: AvaTheme.gap) {
                ForEach(facts, id: \.self) { Text(verbatim: $0) }
            }
            .foregroundStyle(AvaTheme.secondary)
        }
    }

    /// The usual one of several cannot be removed, so it is no button.
    @ViewBuilder private func row(_ language: String) -> some View {
        if hasSeveral, language == settings.usual {
            label(language, isUsual: true)
                .accessibilityElement(children: .combine)
                .accessibilityValue("Usual")
                .accessibilityAddTraits(.isSelected)
        } else {
            Button { settings.remove(language) } label: { label(language, isUsual: false) }
                .accessibilityElement(children: .combine)
                .accessibilityHint("Removes this language")
                .accessibilityAddTraits(.isSelected)
        }
    }

    private func label(_ language: String, isUsual: Bool) -> some View {
        let engine = settings.request(for: .language(language), table: table)?.engine
        return HStack(spacing: AvaTheme.gap) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: LanguageNames.name(language)).foregroundStyle(AvaTheme.ink)
                Group {
                    if let engine, engine != .unassigned {
                        Text(verbatim: LanguageNames.engine(engine))
                    } else if table.isUnsupported(language) {
                        Text("Can’t be transcribed on this \(SettingsDependencies.deviceName).")
                    }
                    if table.isWeak(language) { Text(verbatim: LanguageNames.weak) }
                }
                .font(.footnote)
                .foregroundStyle(AvaTheme.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: AvaTheme.gap)
            // The value says it to VoiceOver.
            if isUsual { Text("Usual").foregroundStyle(AvaTheme.secondary).accessibilityHidden(true) }
            Image(systemName: "checkmark").foregroundStyle(AvaTheme.accent).accessibilityHidden(true)
        }
        .frame(minHeight: AvaTheme.target)
        .contentShape(.rect)
    }
}
