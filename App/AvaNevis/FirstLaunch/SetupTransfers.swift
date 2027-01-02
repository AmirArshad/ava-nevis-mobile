import AVCore

/// Which downloads the row on a later page of the setup is about. The shared `TransferRow` says
/// what they are doing, and nothing about those that nobody agreed to.
@MainActor
enum SetupTransfers {
    /// Whether the row of `items` says where the text of a recording stands. It follows the usual
    /// language, and the recording can wait for another one's download.
    static func saysAll(about state: TextState, of asset: SpeechAsset?, in items: [TransferItem]) -> Bool {
        state.isDownload && items.contains { if case .speech(let shown, _) = $0 { shown == asset } else { false } }
    }

    /// Only the speech download needed for `request` (excludes unrelated speaker or summary downloads).
    static func speechItems(for request: TranscriptionRequest?, preferences: AppPreferences) -> [TransferItem] {
        guard let request, let asset = preferences.withEngine(request).asset else { return [] }
        return [.speech(asset, language: preferences.namedLanguage(of: request))]
    }

    /// What the page of a saved try-out follows. Only its Downloads button and sheet show it, so
    /// nothing is followed for a text that waits for no download.
    /// - Parameters:
    ///   - state: where the text stands. `nil`: the recording is not read yet.
    ///   - isShowing: the sheet is open, and goes on to say that the download arrived.
    static func tryOutItems(
        for request: TranscriptionRequest?, state: TextState?, isShowing: Bool, preferences: AppPreferences
    ) -> [TransferItem] {
        if let state, !isShowing, !state.isDownload, state != .downloadFailed { return [] }
        return speechItems(for: request ?? preferences.transcriptionRequest, preferences: preferences)
    }

    /// Without what the page itself shows.
    static func items(_ preferences: AppPreferences, on step: SetupStep) -> [TransferItem] {
        var items: [TransferItem] = []
        let speech = SetupSpeech(preferences.languages, table: preferences.table)
        if step != .speech, let asset = speech.asset { items.append(.speech(asset, language: speech.language)) }
        if step != .speakers, let model = preferences.wantedSpeakerModel ?? preferences.speakerModel {
            items += SpeakerModels.needed(for: model).map(TransferItem.model)
        }
        if step != .summaries, let model = preferences.wantedSummaryModel ?? preferences.summaryWriter.downloadedModel {
            items.append(.model(model))
        }
        return items
    }
}
