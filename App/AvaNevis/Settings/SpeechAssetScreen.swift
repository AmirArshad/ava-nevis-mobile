import AVCore
import SwiftUI

/// The setup of one download for a language: what it is, its size and the consent. Push it,
/// or put it in `SpeechAssetSetupSheet`.
struct SpeechAssetScreen: View {
    let asset: SpeechAsset
    /// The chosen languages it is for.
    var languages: [String] = []
    @Environment(AppServices.self) private var services
    @Environment(SettingsDependencies.self) private var dependencies
    @Environment(AppPreferences.self) private var preferences

    var body: some View {
        if case .appleSpeech(let language) = asset {
            SpeechSetupScreen(language: language)
        } else if let model = AssetStates.model(of: asset) {
            let name = LanguageNames.asset(asset, languages: languages)
            SetupPage {
                DownloadSetup(
                    model: ModelSetupModel(model: model, services: services, dependencies: dependencies, preferences: preferences),
                    title: asset == .parakeet ? nil : name, summary: summary
                )
            }
            .navigationTitle(name)
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var summary: String? {
        guard asset != .parakeet, !languages.isEmpty else { return nil }
        let names = languages.map(LanguageNames.name).formatted(.list(type: .and))
        return String(localized: "Transcribes \(names) on this \(SettingsDependencies.deviceName).")
    }
}

struct SpeechAssetSetupSheet: View {
    let asset: SpeechAsset
    var language: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            SpeechAssetScreen(asset: asset, languages: language.map { [$0] } ?? [])
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
