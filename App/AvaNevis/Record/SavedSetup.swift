import AVCore
import SwiftUI

/// What the tap on a saved notice leads to while its text waits for the person: the list of
/// languages, or at once the sized consent for the download.
enum SavedSetup: Equatable {
    case language(RecordingID)
    case download(RecordingID, asset: SpeechAsset, language: String?)

    var id: RecordingID {
        switch self { case .language(let id), .download(let id, _, _): id }
    }

    /// `nil`: nothing is to be set up.
    static func after(tapping text: TextState?, of id: RecordingID, asset: SpeechAsset?, language: String?) -> SavedSetup? {
        guard let text, text.needsPerson else { return nil }
        if text == .chooseLanguage { return .language(id) }
        return asset.map { .download(id, asset: $0, language: language) }
    }
}

extension View {
    /// Shows `setup`. Agreeing to the download opens the saved recording.
    /// - Parameters:
    ///   - isCurrent: whether the page still shows this recording's notice and has room for a
    ///     sheet. Once it does not, the sheet goes.
    ///   - choose: gives the recording a language and says what it asks for then.
    func savedSetup(
        _ setup: Binding<SavedSetup?>, isCurrent: @escaping (RecordingID) -> Bool,
        choose: @escaping (String, RecordingID) async -> TranscriptionRequest?
    ) -> some View {
        modifier(SavedSetupSheets(setup: setup, isCurrent: isCurrent, choose: choose))
    }
}

private struct SavedSetupSheets: ViewModifier {
    @Binding var setup: SavedSetup?
    let isCurrent: (RecordingID) -> Bool
    let choose: (String, RecordingID) async -> TranscriptionRequest?

    @Environment(AppServices.self) private var services
    @Environment(AppPreferences.self) private var preferences
    /// Absent in previews.
    @Environment(SettingsDependencies.self) private var dependencies: SettingsDependencies?
    @Environment(\.openRecording) private var openRecording
    /// Opened once the sheet is gone.
    @State private var toOpen: RecordingID?
    /// The recording and the language chosen for it, until the list is gone.
    @State private var chosen: (id: RecordingID, code: String)?

    private struct Download: Identifiable {
        let id: RecordingID
        let asset: SpeechAsset
        let language: String?
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: setup.map { isCurrent($0.id) }) { _, isCurrent in if isCurrent == false { setup = nil } }
            .sheet(isPresented: Binding(
                get: { if case .language = setup { true } else { false } },
                set: { if !$0, case .language = setup { setup = nil } }
            ), onDismiss: languageIsChosen) {
                NavigationStack {
                    LanguageList { code in
                        if case .language(let id) = setup { chosen = (id, code) }
                    }
                }
            }
            .sheet(item: Binding<Download?>(
                get: { if case .download(let id, let asset, let language) = setup { Download(id: id, asset: asset, language: language) } else { nil } },
                set: { if $0 == nil, case .download = setup { setup = nil } }
            ), onDismiss: {
                if let id = toOpen { openRecording?(id) }
                toOpen = nil
            }) { download in
                sheet(download)
            }
    }

    /// A language leads straight to its consent.
    private func languageIsChosen() {
        guard let (id, code) = chosen else { return }
        chosen = nil
        Task {
            guard let request = await choose(code, id).map(preferences.withEngine), let asset = request.asset else { return }
            // Installed already: nothing to agree to.
            if await AssetStates.isUsable(asset, services: services, speech: dependencies?.speech) { return }
            guard isCurrent(id) else { return }
            setup = .download(id, asset: asset, language: request.language)
        }
    }

    private func sheet(_ download: Download) -> some View {
        NavigationStack {
            SpeechAssetScreen(asset: download.asset, languages: download.language.map { [$0] } ?? []) {
                // Agreeing can take effect after the sheet was closed, and then nothing moves.
                guard case .download(download.id, _, _)? = setup else { return }
                toOpen = download.id
                setup = nil
            }
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { setup = nil } } }
            .safeAreaInset(edge: .bottom) {
                if openRecording != nil {
                    Button("View recording") {
                        toOpen = download.id
                        setup = nil
                    }
                    .contentButton(.quiet)
                    .padding(.vertical, AvaTheme.gap)
                    .frame(maxWidth: .infinity)
                    .background(AvaTheme.background)
                }
            }
        }
    }
}
