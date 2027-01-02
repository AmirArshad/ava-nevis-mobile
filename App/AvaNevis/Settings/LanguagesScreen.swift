import AVCore
import SwiftUI

/// The languages the person speaks, and the way to every model.
struct LanguagesScreen: View {
    @Environment(AppPreferences.self) private var preferences
    @Environment(AppServices.self) private var services
    @Environment(SettingsDependencies.self) private var dependencies
    @State private var assets = AssetStates()

    var body: some View {
        @Bindable var preferences = preferences
        let table = preferences.table
        let needed = LanguageDownloads.needed(preferences.languages, table: table).map(\.asset)
        Form {
            Group {
                LanguageSections(
                    settings: $preferences.languages, assets: assets, title: String(localized: "Languages you speak"),
                    facts: [startLine, keptLine(table)].compactMap(\.self)
                )
                Section {
                    NavigationLink("All models") { AllModelsScreen() }
                }
            }
            .listRowBackground(AvaTheme.surface)
        }
        .settingsForm()
        .navigationTitle("Languages")
        .centredTitleWhenWide()
        .task { await preferences.readSystemLanguages(services.transcription) }
        .task(id: needed) { await assets.follow(needed, services: services, speech: dependencies.speech, tracksPreparing: true) }
    }

    private var startLine: String? {
        preferences.startPick.map { String(localized: "New recordings start on \(LanguageNames.name($0)).") }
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
        settings.downloads(table)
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

/// The chosen languages and the way to more. A tap opens a language's page, a swipe deletes
/// it. In Settings and at first launch.
struct LanguageSections: View {
    @Binding var settings: LanguageSettings
    /// Of what the languages need. Who shows the sections follows it.
    let assets: AssetStates
    let title: String
    /// Directly under the title.
    var introduction: String?
    /// Under the list.
    var facts: [String] = []
    /// Called when a download the person agreed to starts.
    var onAgree: () -> Void = {}
    /// Called when a model has been taken for a language.
    var onUse: (EngineID, String) -> Void = { _, _ in }
    @Environment(AppServices.self) private var services
    @Environment(SettingsDependencies.self) private var dependencies
    @Environment(AppPreferences.self) private var preferences
    @Environment(\.layoutDirection) private var direction
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var deletion = LanguageDeletion()
    @State private var isAdding = false

    private var context: LanguageDeletion.Context {
        LanguageDeletion.Context(settings: $settings, services: services, dependencies: dependencies, preferences: preferences)
    }

    var body: some View {
        Section {
            ForEach(LanguageRows.ordered(settings), id: \.self) { language in row(language) }
            Button("Add language…", systemImage: "plus") { isAdding = true }
                .languageSheet(isPresented: $isAdding, selection: nil) { settings.add($0) }
        } header: {
            VStack(alignment: .leading, spacing: AvaTheme.small) {
                Text(verbatim: title)
                if let introduction { Text(verbatim: introduction).font(.footnote) }
            }
            .foregroundStyle(AvaTheme.secondary)
        } footer: {
            VStack(alignment: .leading, spacing: AvaTheme.gap) {
                if let notice = deletion.notice { StatusLine(text: notice, tone: .warning) }
                if !settings.languages.isEmpty {
                    Text(direction == .rightToLeft
                        ? "Tap a language for its model. Swipe right to delete."
                        : "Tap a language for its model. Swipe left to delete.")
                }
                ForEach(facts, id: \.self) { Text(verbatim: $0) }
            }
            .foregroundStyle(AvaTheme.secondary)
        }
    }

    private func row(_ language: String) -> some View {
        let name = LanguageNames.name(language)
        let isUsual = settings.languages.count > 1 && language == settings.usual
        return NavigationLink {
            LanguagePage(
                language: language, settings: $settings, onAgree: onAgree, onUse: { onUse($0, language) }
            )
        } label: {
            label(language, isUsual: isUsual)
        }
        .accessibilityValue(isUsual ? String(localized: "Usual") : "")
        // Not destructive by role: the row would go before a question about it is answered.
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button("Delete \(name)", systemImage: "trash") { Task { await deletion.delete(language, context) } }
                .tint(AvaTheme.recording)
        }
        .deletionQuestion(deletion, for: language, context)
    }

    /// The value says it to VoiceOver.
    private var usual: some View { Text("Usual").foregroundStyle(AvaTheme.secondary).accessibilityHidden(true) }

    private func label(_ language: String, isUsual: Bool) -> some View {
        var table = preferences.table
        // A draft has choices of its own.
        table.chosen = settings.chosen
        let used = LanguageModels(language, settings: settings, table: table).current
        let line = LanguageRows.line(
            used?.engine, state: used.flatMap { assets.shown($0.asset) }, bytes: used.flatMap { assets.bytes(of: $0.asset) }
        )
        return HStack(spacing: AvaTheme.gap) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: LanguageNames.name(language)).foregroundStyle(AvaTheme.ink)
                if isUsual, typeSize.isAccessibilitySize { usual }
                Group {
                    if let line {
                        Text(verbatim: line)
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
            if isUsual, !typeSize.isAccessibilitySize { usual.fixedSize() }
        }
        .frame(minHeight: AvaTheme.target)
    }
}
