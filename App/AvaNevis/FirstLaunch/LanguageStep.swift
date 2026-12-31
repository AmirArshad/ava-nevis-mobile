import AVCore
import SwiftUI

/// Which language is recorded. In the first setup also the welcome.
struct LanguageStep: View {
    @Environment(SetupFlow.self) private var flow: SetupFlow?
    @Environment(AppPreferences.self) private var preferences
    @Environment(AppServices.self) private var services
    @Environment(\.dismiss) private var dismiss
    /// Opened alone. In the setup it is kept while the person looks at other pages.
    @State private var ownPick: String?
    @State private var isChoosing = false
    @State private var hasOfferedSearch = false

    private var device: String { SettingsDependencies.deviceName }
    private var advance: SetupAdvance { SetupAdvance(flow: flow, dismiss: dismiss) }

    private var languages: SetupLanguages {
        SetupLanguages(
            preferred: Locale.preferredLanguages, picked: flow?.pickedLanguage ?? ownPick,
            settings: preferences.languages, table: preferences.table
        )
    }

    var body: some View {
        let shown = languages
        SetupFrame(.language, title: String(localized: "Language"), action: action(shown)) {
            if flow != nil {
                VStack(alignment: .leading, spacing: AvaTheme.gap) {
                    Text("AvaNevis records speech and turns it into text.").foregroundStyle(AvaTheme.ink)
                    Text("Recordings and text stay on this \(device). Device backups can include them.")
                    Text("It records from the microphone, not calls or other apps.")
                }
                .foregroundStyle(AvaTheme.secondary)
            }
            VStack(alignment: .leading, spacing: AvaTheme.groupGap) {
                Text("What language will you record?").font(AvaTheme.heading).foregroundStyle(AvaTheme.ink)
                    .accessibilityAddTraits(.isHeader)
                SetupCard {
                    ForEach(shown.rows, id: \.self) { language in
                        SetupChoice(title: LanguageNames.name(language), isSelected: language == shown.checked) { pick(language) }
                        Hairline()
                    }
                    Button { isChoosing = true } label: {
                        Text(shown.rows.isEmpty ? "Choose language" : "Choose another language…")
                            .frame(maxWidth: .infinity, minHeight: AvaTheme.target, alignment: .leading)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(AvaTheme.accent)
                }
                if let checked = shown.checked { LanguageLimits(language: checked) }
            }
        }
        .languageSheet(isPresented: $isChoosing, selection: shown.checked, choose: pick)
        .task {
            await preferences.readSystemLanguages(services.transcription)
            // Nothing on this phone fits, so there is nothing to look at here first.
            guard !Task.isCancelled, !hasOfferedSearch, languages.rows.isEmpty else { return }
            hasOfferedSearch = true
            isChoosing = true
        }
    }

    private func pick(_ language: String) {
        if let flow { flow.pickedLanguage = language } else { ownPick = language }
    }

    private func action(_ shown: SetupLanguages) -> SetupAction {
        SetupAction(title: flow == nil ? String(localized: "Save") : String(localized: "Continue"), isEnabled: shown.checked != nil) {
            guard let checked = shown.checked else { return }
            SetupLanguages.save(checked, in: preferences)
            advance(from: .language)
        }
    }
}

/// What a language cannot do here. Always in sight, never behind a tap.
struct LanguageLimits: View {
    let language: String
    @Environment(AppPreferences.self) private var preferences

    var body: some View {
        if preferences.table.isUnsupported(language) {
            StatusLine(text: LanguageNames.waits(language, device: SettingsDependencies.deviceName), tone: .warning)
        } else if preferences.table.isWeak(language) {
            StatusLine(text: LanguageNames.weak, tone: .warning)
        }
    }
}
