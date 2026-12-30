import AVCore
import SwiftUI

/// The setup of one download for a language: what it is, its size and the consent. Push it,
/// or put it in `SpeechAssetSetupSheet`.
struct SpeechAssetScreen: View {
    let asset: SpeechAsset
    /// The chosen languages it is for.
    var languages: [String] = []
    /// What else must be read here: what uses the model, or what agreeing also does.
    var note: String?
    /// Called when a download the user agreed to starts.
    var onAgree: () -> Void = {}
    @Environment(AppServices.self) private var services
    @Environment(SettingsDependencies.self) private var dependencies
    @Environment(AppPreferences.self) private var preferences

    var body: some View {
        if case .appleSpeech(let language) = asset {
            SpeechSetupScreen(language: language, onAgree: onAgree)
                .safeAreaInset(edge: .top) {
                    if let note {
                        noteLine(note).frame(maxWidth: AvaTheme.columnWidth, alignment: .leading)
                            .padding(.horizontal).padding(.vertical, AvaTheme.gap)
                            .frame(maxWidth: .infinity).background(AvaTheme.background)
                    }
                }
        } else if let model = AssetStates.model(of: asset) {
            let name = LanguageNames.asset(asset, languages: languages)
            SetupPage {
                if let note { noteLine(note) }
                DownloadSetup(
                    model: ModelSetupModel(model: model, services: services, dependencies: dependencies, preferences: preferences),
                    title: asset == .parakeet ? nil : name, summary: summary, onAgree: onAgree
                )
            }
            .navigationTitle(name)
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private func noteLine(_ note: String) -> some View { StatusLine(text: note) }

    private var summary: String? {
        guard asset != .parakeet, !languages.isEmpty else { return nil }
        let names = languages.map(LanguageNames.name).formatted(.list(type: .and))
        return String(localized: "Transcribes \(names) on this \(SettingsDependencies.deviceName).")
    }
}

/// The way to the set-up of what a recording waits for.
struct SetUpButton: View {
    let name: String
    let action: () -> Void

    var body: some View {
        Button("Set up \(name)", systemImage: "arrow.down.circle", action: action).contentButton(.secondary, maxWidth: .infinity)
    }
}

struct SpeechAssetSetupSheet: View {
    let asset: SpeechAsset
    var language: String?
    var note: String?
    /// Called when a download the person agreed to starts, which can be after this was closed.
    var onAgree: () -> Void = {}
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            SpeechAssetScreen(asset: asset, languages: language.map { [$0] } ?? [], note: note, onAgree: onAgree)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
