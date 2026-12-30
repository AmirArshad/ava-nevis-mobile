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

    /// Whether the recording that is being made will be transcribed with it, or a saved one
    /// waits for that or is being transcribed.
    /// Yes as well when the recordings cannot be read.
    static func isWanted(
        _ asset: SpeechAsset, services: AppServices, preferences: AppPreferences, speech: (any SpeechLanguageSetup)?
    ) async -> Bool {
        // Before the saved ones: a recording that is saved meanwhile is then among those.
        let current = await services.recorder.status()
        guard let recordings = try? await services.library.recordings() else { return true }
        var requests = recordings.filter { $0.transcription == .pending }.compactMap(\.transcriptionRequest)
        if current.phase != .idle, !current.audioOnly, let request = current.transcription { requests.append(request) }
        for request in requests + preferences.lateLanguages.values {
            // One that waited for the system's list may get this model any moment.
            if let wanted = preferences.withEngine(request).asset, await isSame(asset, wanted, speech: speech) { return true }
        }
        return false
    }

    /// Two languages can share one pack from Apple.
    static func isSame(_ one: SpeechAsset, _ other: SpeechAsset, speech: (any SpeechLanguageSetup)?) async -> Bool {
        if one == other { return true }
        guard case .appleSpeech(let first) = one, case .appleSpeech(let second) = other, let speech else { return false }
        return await speech.isSamePack(first, second)
    }

    static func isInstalled(_ asset: SpeechAsset, services: AppServices, speech: (any SpeechLanguageSetup)?) async -> Bool {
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
