import AVCore

/// What the app knows about a recording's language before the library does. The queue asks
/// before it makes a job.
struct LateLanguages: OutstandingRequests {
    let preferences: AppPreferences
    let library: any RecordingLibrary

    func request(for recording: Recording) async -> TranscriptionRequest? {
        if let (_, chosen) = await chosen(for: recording.id) { return chosen }
        // It had no engine when it was saved, and the languages or the system's list may have
        // changed since.
        guard let stored = recording.transcriptionRequest, stored.engine == .unassigned, let language = stored.language,
              let now = await preferences.request(for: .language(language)), now.engine != .unassigned else { return nil }
        return now
    }

    func took(_ request: TranscriptionRequest, for id: RecordingID) async {
        guard let (session, chosen) = await chosen(for: id) else { return }
        // A later choice is still to be delivered.
        guard chosen.engine == request.engine, chosen.language == request.language else { return }
        await MainActor.run {
            if preferences.lateLanguages[session] == chosen { preferences.lateLanguages[session] = nil }
        }
    }

    private func chosen(for id: RecordingID) async -> (session: String, request: TranscriptionRequest)? {
        for (session, request) in await preferences.lateLanguages {
            let recording = try? await library.recording(savedFrom: CaptureSessionID(rawValue: session))
            if recording?.id == id { return (session, request) }
        }
        return nil
    }
}
