import AVCore
import SwiftUI

extension EnvironmentValues {
    /// Overrides `Locale.preferredLanguages` in previews and tests. `nil`: the system's list.
    @Entry var setupPreferredLanguages: [String]?
}

/// Which language is recorded. In the first setup also the welcome.
struct LanguageStep: View {
    @Environment(SetupFlow.self) private var flow: SetupFlow?
    @Environment(AppPreferences.self) private var preferences
    @Environment(AppServices.self) private var services
    @Environment(\.setupPreferredLanguages) private var preferredLanguages
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.dismiss) private var dismiss
    /// Opened alone. In the setup it is kept while the person looks at other pages.
    @State private var ownPick: String?
    @State private var isChoosing = false

    private var device: String { SettingsDependencies.deviceName }
    private var advance: SetupAdvance { SetupAdvance(flow: flow, dismiss: dismiss) }

    private var languages: SetupLanguages {
        SetupLanguages(
            preferred: preferredLanguages ?? Locale.preferredLanguages, picked: flow?.pickedLanguage ?? ownPick,
            settings: preferences.languages, table: preferences.table
        )
    }

    var body: some View {
        let shown = languages
        SetupFrame(
            .language, title: String(localized: "Language"), action: action(shown),
            secondaryAction: secondaryAction
        ) {
            if flow != nil {
                VStack(alignment: .leading, spacing: AvaTheme.gap) {
                    Text("Welcome to AvaNevis")
                        .font(AvaTheme.heading)
                        .foregroundStyle(AvaTheme.ink)
                        .accessibilityAddTraits(.isHeader)
                    Text("Record speech and turn it into text on this \(device).")
                        .foregroundStyle(AvaTheme.secondary)
                }
            }
            VStack(alignment: .leading, spacing: AvaTheme.groupGap) {
                Text(flow != nil ? String(localized: "Which language will you record first?") : String(localized: "Usual language"))
                    .font(AvaTheme.heading)
                    .foregroundStyle(AvaTheme.ink)
                    .accessibilityAddTraits(.isHeader)
                languageCard(shown.selected)
                if let selected = shown.selected {
                    LanguageLimits(language: selected)
                    if preferences.table.isUnsupported(selected) {
                        Text("You can still record audio.")
                            .foregroundStyle(AvaTheme.secondary)
                    }
                }
                if flow != nil {
                    Text("You can switch languages for each recording and add more in Settings.")
                        .font(.footnote)
                        .foregroundStyle(AvaTheme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if flow != nil {
                VStack(alignment: .leading, spacing: AvaTheme.gap) {
                    Hairline()
                    VStack(alignment: .leading, spacing: AvaTheme.gap) {
                        Text("AvaNevis records from the microphone. It can’t record calls or other apps.")
                        Text("Device backups can include your recordings and text.")
                    }
                    .padding(.top, AvaTheme.small)
                }
                .font(.footnote)
                .foregroundStyle(AvaTheme.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .languageSheet(isPresented: $isChoosing, selection: shown.selected, choose: pick)
        .task { await preferences.readSystemLanguages(services.transcription) }
    }

    private func languageCard(_ selected: String?) -> some View {
        Button { isChoosing = true } label: {
            Group {
                if let selected {
                    let name = LanguageNames.name(selected)
                    ViewThatFits(in: .horizontal) {
                        if !typeSize.isAccessibilitySize {
                            HStack(spacing: AvaTheme.gap) {
                                languageName(name)
                                Spacer(minLength: AvaTheme.gap)
                                changeLabel
                            }
                        }
                        VStack(alignment: .leading, spacing: AvaTheme.small) {
                            languageName(name)
                            changeLabel
                        }
                    }
                } else {
                    HStack(spacing: AvaTheme.gap) {
                        Text("Choose language").foregroundStyle(AvaTheme.accent)
                        Spacer(minLength: AvaTheme.gap)
                        chevron
                    }
                }
            }
            .padding(AvaTheme.inset)
            .frame(maxWidth: .infinity, minHeight: AvaTheme.target, alignment: .leading)
            .contentShape(.rect)
            .noticeShell()
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(flow != nil ? String(localized: "Starting language") : String(localized: "Language"))
        .accessibilityValue(selected.map(LanguageNames.name) ?? String(localized: "Not chosen"))
        .accessibilityHint(selected == nil ? String(localized: "Choose a language") : String(localized: "Choose another language"))
    }

    private func languageName(_ name: String) -> some View {
        Text(verbatim: name)
            .font(name.isInArabicScript ? ArabicFont.font(.body, bold: true) : .body.weight(.medium))
            .foregroundStyle(AvaTheme.ink)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var changeLabel: some View {
        HStack(spacing: AvaTheme.small) {
            Text("Change").foregroundStyle(AvaTheme.accent)
            chevron
        }
    }

    private var chevron: some View {
        Image(systemName: "chevron.forward")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.tertiary)
            .accessibilityHidden(true)
    }

    private func pick(_ language: String) {
        if let flow { flow.pickedLanguage = language } else { ownPick = language }
    }

    private func action(_ shown: SetupLanguages) -> SetupAction {
        SetupAction(title: flow == nil ? String(localized: "Save") : String(localized: "Continue"), isEnabled: shown.selected != nil) {
            guard let selected = shown.selected else { return }
            SetupLanguages.save(selected, in: preferences)
            advance(from: .language)
        }
    }

    private var secondaryAction: SetupAction? {
        guard let flow else { return nil }
        return SetupAction(title: String(localized: "Set up later")) { flow.finish() }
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
