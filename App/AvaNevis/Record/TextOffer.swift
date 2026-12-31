import AVCore
import SwiftUI

/// The quiet way to set up transcription where a recording or a file is about to be made.
struct TextOffer: Equatable {
    let state: TextState

    /// `nil`: there is nothing to offer. No transcript is wanted, nothing is missing, or
    /// the person can do nothing about it.
    init?(audioOnly: Bool, before: TextState?) {
        guard !audioOnly, let before, before.needsPerson || before.isDownload else { return nil }
        state = before
    }
}

extension TextState {
    /// Before the words of a button that leads to a download or to the choice of a language.
    var offerSymbol: String { self == .chooseLanguage ? "globe" : "arrow.down.circle" }
}

/// The offer's button, in room that is kept without it, so that nothing moves. What it opens
/// comes back to the page as it was. Nothing here holds up a recording or an import.
struct TextOfferSlot: View {
    /// What the recording or the file will ask for. `nil`: no language is chosen.
    let request: TranscriptionRequest?
    var audioOnly = false
    /// The page says the same somewhere else.
    var isSaidElsewhere = false
    /// Something else needs the screen.
    var isInTheWay = false
    /// Record only. It stands in the same room, and below an offer when there is one, so that
    /// alone it moves nothing.
    var liveActivities: LiveActivityOffer?

    /// Absent in previews that offer nothing.
    @Environment(TextSetup.self) private var textSetup: TextSetup?
    @Environment(AppServices.self) private var services
    @Environment(AppPreferences.self) private var preferences
    /// Absent in previews.
    @Environment(SettingsDependencies.self) private var dependencies: SettingsDependencies?
    @State private var download: Download?
    @State private var isChoosingLanguage = false
    @State private var chosen: String?

    private struct Download: Identifiable {
        let asset: SpeechAsset
        var language: String?
        var id: SpeechAsset { asset }
    }

    private var offer: TextOffer? {
        isSaidElsewhere ? nil : TextOffer(audioOnly: audioOnly, before: textSetup?.before(request))
    }

    var body: some View {
        VStack(spacing: 0) {
            if let offer {
                Button(offer.state.line(device: RecordWording.device), systemImage: offer.state.offerSymbol) { open(offer.state) }
                    .contentButton(.quiet)
                    .font(.subheadline)
            }
            liveActivities
        }
        .frame(maxWidth: .infinity, minHeight: AvaTheme.target)
        // Its download is followed also in a language that is not among the chosen ones.
        .task(id: request) {
            if let request { textSetup?.need([request]) }
        }
        .onChange(of: isInTheWay) { _, isInTheWay in
            if isInTheWay { (download, isChoosingLanguage, chosen) = (nil, false, nil) }
        }
        .sheet(isPresented: $isChoosingLanguage, onDismiss: chooseIsOver) {
            NavigationStack { LanguageList { chosen = $0 } }
        }
        .sheet(item: $download) { SpeechAssetSetupSheet(asset: $0.asset, language: $0.language) }
    }

    private func open(_ state: TextState) {
        if state == .chooseLanguage {
            isChoosingLanguage = true
        } else if let asset = textSetup?.asset(for: request) {
            download = Download(asset: asset, language: request?.language ?? preferences.languages.usual)
        }
    }

    /// The first language leads straight to its consent.
    private func chooseIsOver() {
        guard let code = chosen else { return }
        chosen = nil
        preferences.languages.add(code)
        guard let request = preferences.request(for: .language(code)), let asset = textSetup?.asset(for: request) else { return }
        Task {
            // Installed already: nothing to agree to.
            if await AssetStates.isUsable(asset, services: services, speech: dependencies?.speech) { return }
            guard !isInTheWay else { return }
            download = Download(asset: asset, language: code)
        }
    }
}
