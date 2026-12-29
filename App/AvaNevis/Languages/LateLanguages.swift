import AVCore

/// What the app knows about a recording's language before the library does. The queue asks
/// before it makes a job.
struct LateLanguages: OutstandingRequests {
    let preferences: AppPreferences
    let library: any RecordingLibrary

    func request(for recording: Recording) async -> TranscriptionRequest? {
        if let (_, chosen) = await chosen(for: recording.id) { return await preferences.withEngine(chosen) }
        // It had no engine when it was saved, and the languages or the system's list may have
        // changed since.
        guard let stored = recording.transcriptionRequest, stored.engine == .unassigned else { return nil }
        let now = await preferences.withEngine(stored)
        return now.engine == .unassigned ? nil : now
    }

    func took(_ request: TranscriptionRequest, for id: RecordingID) async {
        guard let (session, chosen) = await chosen(for: id) else { return }
        // Another one is a later choice, still to be delivered. Without an engine it can have
        // got one on the way.
        guard chosen.language == request.language, chosen.engine == request.engine || chosen.engine == .unassigned else { return }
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
