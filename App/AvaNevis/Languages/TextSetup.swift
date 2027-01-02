import AVCore
import Observation

/// What stands between a recording and its text: the downloads for languages and why a job
/// waits. One for the whole app, so that every page says the same at the same time. It only
/// looks: nothing here downloads.
@MainActor
@Observable
final class TextSetup {
    let assets = AssetStates()
    private(set) var waits: [RecordingID: WorkWait] = [:]
    /// Of recordings in a language that is not among the chosen ones.
    private var wanted: Set<SpeechAsset> = []
    /// Counts the changes of `Followed`.
    @ObservationIgnored private var changes = 0

    @ObservationIgnored private let services: AppServices
    @ObservationIgnored private let preferences: AppPreferences
    @ObservationIgnored private let speech: (any SpeechLanguageSetup)?

    init(services: AppServices, preferences: AppPreferences, speech: (any SpeechLanguageSetup)?) {
        self.services = services
        self.preferences = preferences
        self.speech = speech
    }

    /// Until the task is cancelled.
    func follow() async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.followWork() }
            group.addTask { await self.followAssets() }
        }
    }

    /// Call when a page shows recordings: their downloads are followed too.
    func need(_ requests: some Sequence<TranscriptionRequest>) {
        let found = Set(requests.compactMap { preferences.withEngine($0).asset })
        if !found.isSubset(of: wanted) { wanted.formUnion(found) }
    }

    /// What the download for `request` is doing. `nil`: its files can be used, or no engine
    /// takes it.
    func download(for request: TranscriptionRequest?) -> TextState? {
        guard let request, let asset = preferences.withEngine(request).asset else { return nil }
        // Nothing is said before it is known: "Set up" would flash at each launch.
        guard let state = assets.states[asset] else { return nil }
        return TextState(asset: state, language: preferences.namedLanguage(of: request), bytes: assets.bytes(of: asset))
    }

    /// For a saved recording. `job` is the latest state of its job, when it has one.
    func state(of recording: Recording, job: TranscriptionJobState?) -> TextState {
        if recording.audioOnly { return .audioOnly }
        if let job { return TextState(job: job, wait: waits[recording.id], download: download(for: recording.transcriptionRequest)) }
        switch recording.transcription {
        case .completed: return .ready
        case .failed(let code, _): return code == TranscriptionStatus.audioOnlyCode ? .audioOnly : .failed
        case .pending: return before(recording.transcriptionRequest) ?? .notStarted
        }
    }

    /// For the notice of a recording that was just saved.
    func state(after outcome: TranscriptionOutcome, of id: RecordingID, request: TranscriptionRequest?) -> TextState? {
        TextState(outcome: outcome, wait: waits[id], download: download(for: request), before: before(request))
    }

    /// The download that the text of a recording with this request needs.
    func asset(for request: TranscriptionRequest?) -> SpeechAsset? {
        request.map(preferences.withEngine)?.asset
    }

    /// What a tap on a saved notice opens, while it says `text`. `nil`: nothing is to be set up.
    /// The consent names the language the notice has named: Parakeet is asked without one.
    func setup(tapping text: TextState?, of id: RecordingID, request: TranscriptionRequest?) -> SavedSetup? {
        .after(tapping: text, of: id, asset: asset(for: request), language: preferences.namedLanguage(of: request))
    }

    /// What stands in the way of a transcript with this request. `nil`: nothing.
    func before(_ request: TranscriptionRequest?) -> TextState? {
        guard let request = request.map(preferences.withEngine) else { return .chooseLanguage }
        guard request.engine == .unassigned else { return download(for: request) }
        guard let language = request.language else { return .chooseLanguage }
        if preferences.table.apple == nil { return .checkingLanguage }
        return preferences.table.isUnsupported(language) ? .unsupported(language: language) : nil
    }

    private func followWork() async {
        for await snapshot in await services.work.snapshots() {
            var found: [RecordingID: WorkWait] = [:]
            for job in snapshot.jobs where job.kind == .transcription {
                if case .waiting(let wait) = job.state { found[job.recordingID] = wait }
            }
            if waits != found { waits = found }
        }
    }

    /// One task for each asset, so that a new one leaves the others as they are.
    private func followAssets() async {
        var following: [SpeechAsset: Following] = [:]
        defer { following.values.forEach { $0.task?.cancel() } }
        var last: Followed?
        for await now in Observations({
            let table = self.preferences.table
            return Followed(assets: self.wanted.union(self.preferences.languages.downloads(table).map(\.asset)), apple: table.apple)
        }) {
            guard now != last else { continue }
            last = now
            changes += 1
            for asset in following.keys where !now.assets.contains(asset) { following.removeValue(forKey: asset)?.task?.cancel() }
            // One whose states ended is asked again: the system may have its language by now.
            for asset in now.assets where following[asset]?.isOver ?? true { following[asset] = follow(asset) }
        }
    }

    private func follow(_ asset: SpeechAsset) -> Following {
        let following = Following()
        following.task = Task {
            var seen: Int
            // A change that came before the end was noticed has passed this one over.
            repeat {
                seen = changes
                await assets.follow([asset], services: services, speech: speech)
            } while changes != seen && !Task.isCancelled
            following.isOver = true
        }
        return following
    }
}

/// What is followed, and what the system has said it offers: with that an answer can change.
private struct Followed: Equatable {
    var assets: Set<SpeechAsset>
    var apple: [String]?
}

/// The task that follows one asset.
@MainActor
private final class Following {
    var task: Task<Void, Never>?
    var isOver = false
}
