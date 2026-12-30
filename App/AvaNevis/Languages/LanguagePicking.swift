import AVCore
import SwiftUI

/// The choices of a language for one recording, inside a menu: Automatic where it can be,
/// the usual language, the other chosen ones and the way to any other. It never changes
/// Settings.
struct LanguageChoices: View {
    let selection: LanguagePick?
    /// The one that will take it, where that is not the one the app would take.
    var engine: EngineID?
    let choose: (LanguagePick) -> Void
    /// Opens `LanguageList`.
    let other: () -> Void
    @Environment(AppPreferences.self) private var preferences

    var body: some View {
        Picker("Language", selection: Binding { selection } set: { if let pick = $0 { choose(pick) } }) {
            ForEach(Self.picks(preferences, selection: selection), id: \.self) { pick in
                Text(verbatim: LanguageNames.name(pick)).tag(LanguagePick?.some(pick))
            }
        }
        .pickerStyle(.inline)
        // Parakeet is told no language.
        if selection?.language != nil, (engine ?? preferences.request(for: selection)?.engine) == .parakeetV3 {
            Text("Parakeet v3 detects the language. Your choice only labels the recording.")
        }
        Button("Other language…", systemImage: "globe", action: other)
    }

    static func picks(_ preferences: AppPreferences, selection: LanguagePick?) -> [LanguagePick] {
        let settings = preferences.languages
        var picks: [LanguagePick] = settings.offersAutomatic(preferences.table) ? [.automatic] : []
        let usual = settings.usual.map { [$0] } ?? []
        picks += (usual + settings.languages.filter { $0 != settings.usual }).map(LanguagePick.language)
        // One chosen for this recording only. Automatic is not for languages it cannot tell apart.
        if let selection, selection != .automatic, !picks.contains(selection) { picks.append(selection) }
        return picks
    }
}

/// A row with the language of one recording and its choices.
struct LanguageRow: View {
    let selection: LanguagePick?
    /// For VoiceOver: whose language it is.
    let label: String
    var engine: EngineID?
    let choose: (LanguagePick) -> Void
    @State private var isChoosingOther = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Menu {
            LanguageChoices(selection: selection, engine: engine, choose: choose) { isChoosingOther = true }
        } label: {
            // Below each other where they do not fit, so that neither breaks inside a word.
            ViewThatFits(in: .horizontal) {
                if !typeSize.isAccessibilitySize {
                    HStack(alignment: .firstTextBaseline, spacing: AvaTheme.gap) {
                        title
                        Spacer(minLength: AvaTheme.gap)
                        value
                    }
                }
                VStack(alignment: .leading, spacing: AvaTheme.small) { title; value }
            }
            .frame(maxWidth: .infinity, minHeight: AvaTheme.target, alignment: .leading)
            .contentShape(.rect)
        }
        .accessibilityLabel(label)
        .accessibilityValue(LanguageNames.name(selection))
        .languageSheet(isPresented: $isChoosingOther, selection: selection?.language) { choose(.language($0)) }
    }

    private var title: some View { Text("Language").foregroundStyle(AvaTheme.ink) }

    private var value: some View {
        HStack(alignment: .firstTextBaseline, spacing: AvaTheme.small) {
            Text(verbatim: LanguageNames.name(selection)).multilineTextAlignment(.leading)
            Image(systemName: "chevron.up.chevron.down").font(.caption.weight(.semibold)).accessibilityHidden(true)
        }
        .foregroundStyle(AvaTheme.accent)
    }
}

extension View {
    func languageSheet(isPresented: Binding<Bool>, selection: String?, choose: @escaping (String) -> Void) -> some View {
        sheet(isPresented: isPresented) {
            NavigationStack {
                LanguageList(selection: selection, choose: choose)
            }
        }
    }
}

/// Every language, searchable. Those nobody takes can be picked too, and their recordings
/// wait.
struct LanguageList: View {
    var selection: String?
    let choose: (String) -> Void
    @State private var search = ""
    @Environment(AppPreferences.self) private var preferences
    @Environment(AppServices.self) private var services
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let table = preferences.table
        let device = SettingsDependencies.deviceName
        let codes = LanguageNames.all(table).filter { search.isEmpty || LanguageNames.name($0).localizedStandardContains(search) }
        List {
            Group {
                section("Available on this \(device)", codes.filter { !table.isUnsupported($0) })
                section("Not available on this \(device)", codes.filter(table.isUnsupported))
            }
            .listRowBackground(AvaTheme.surface)
        }
        .settingsForm()
        .searchable(text: $search, prompt: "Search languages")
        .navigationTitle("Language")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        .task { await preferences.readSystemLanguages(services.transcription) }
    }

    @ViewBuilder private func section(_ title: LocalizedStringKey, _ codes: [String]) -> some View {
        if !codes.isEmpty {
            Section(title) {
                ForEach(codes, id: \.self) { code in
                    Button {
                        choose(code)
                        dismiss()
                    } label: {
                        Text(verbatim: LanguageNames.name(code))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(.rect)
                    }
                    .foregroundStyle(code == selection ? AvaTheme.accent : AvaTheme.ink)
                    .accessibilityAddTraits(code == selection ? .isSelected : [])
                }
            }
        }
    }
}
