import AVCore

/// What a deleted language leaves behind.
@MainActor
enum AssetUse {
    /// The installed model or pack that only `language` needed, so that the app may ask whether
    /// it goes too. `nil`: another language needs it, a recording is transcribed with it or
    /// waits for that, or it is not installed. Then the language goes without a question.
    ///
    /// Only an answer: nothing is removed here, and it has to be asked again before removing.
    static func leftover(
        byRemoving language: String, from settings: LanguageSettings, services: AppServices, preferences: AppPreferences,
        speech: (any SpeechLanguageSetup)?
    ) async -> SpeechAsset? {
        let table = preferences.table
        guard let asset = settings.freed(byRemoving: language, table: table),
              await isInstalled(asset, services: services, speech: speech) else { return nil }
        var after = settings
        after.remove(language)
        for other in after.downloads(table) where await isSame(asset, other.asset, speech: speech) { return nil }
        return await isWanted(asset, services: services, preferences: preferences, speech: speech) ? nil : asset
    }

    /// Whether a saved recording waits to be transcribed with it or is being transcribed.
    /// Yes as well when the recordings cannot be read.
    static func isWanted(
        _ asset: SpeechAsset, services: AppServices, preferences: AppPreferences, speech: (any SpeechLanguageSetup)?
    ) async -> Bool {
        guard let recordings = try? await services.library.recordings() else { return true }
        let requests = recordings.filter { $0.transcription == .pending }.compactMap(\.transcriptionRequest)
        for request in requests + preferences.lateLanguages.values {
            if let wanted = request.asset, await isSame(asset, wanted, speech: speech) { return true }
        }
        return false
    }

    /// Two languages can share one pack from Apple.
    static func isSame(_ one: SpeechAsset, _ other: SpeechAsset, speech: (any SpeechLanguageSetup)?) async -> Bool {
        if one == other { return true }
        guard case .appleSpeech(let first) = one, case .appleSpeech(let second) = other, let speech else { return false }
        return await speech.isSamePack(first, second)
    }

    private static func isInstalled(_ asset: SpeechAsset, services: AppServices, speech: (any SpeechLanguageSetup)?) async -> Bool {
        var state: ModelSetupState?
        if let model = AssetStates.model(of: asset) {
            state = await services.models.state(of: model)
        } else if case .appleSpeech(let language) = asset, let speech {
            for await next in await speech.stateStream(for: language) {
                state = next
                break
            }
        }
        return state?.isUsable == true || state == .updateRequired
    }
}
