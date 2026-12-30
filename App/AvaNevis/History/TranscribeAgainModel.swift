import AVCore
import Observation

/// What a model's row in the sheet says.
enum TranscribeAgainRow: Hashable {
    case checking
    /// Selected and usable.
    case inUse
    case onDevice
    /// `isNeeded`: it is the selected one.
    case download(isNeeded: Bool)
    /// On its way, out of date or failed.
    case setup(ModelSetupState)
    case unavailable(String?)

    init(availability: EngineAvailability?, state: ModelSetupState?, isSelected: Bool) {
        self = switch availability {
        case nil: .checking
        case .ready: isSelected ? .inUse : .onDevice
        case .needsSetup:
            switch state {
            case nil, .notInstalled: .download(isNeeded: isSelected)
            // The answer is older than the state: it is asked again.
            case .ready: .checking
            case let state?: .setup(state)
            }
        case .unsupportedDevice(let reason): .unavailable(reason)
        case .unsupportedLanguage: .unavailable(nil)
        }
    }
}

/// The language and the model one saved recording is transcribed with this time. Nothing
/// here changes Settings.
@MainActor
@Observable
final class TranscribeAgainModel {
    /// A model whose download was asked for, to be selected once it can be used.
    private struct Offer {
        var pick: LanguagePick
        var engine: EngineID
        var hasStarted = false
    }

    let recording: Recording
    private var chosen: LanguagePick?
    /// Tapped for this run, with the language it was tapped for.
    private var tapped: (pick: LanguagePick, engine: EngineID)?
    private var offered: Offer?
    /// With what was asked: the answer about another choice says nothing.
    private var answers: [TranscriptionRequest: EngineAvailability] = [:]
    private var isStarting = false
    @ObservationIgnored private var isChosen = false
    @ObservationIgnored private let services: AppServices
    @ObservationIgnored private let preferences: AppPreferences
    @ObservationIgnored private var checking: [TranscriptionRequest: NewestAnswer] = [:]

    init(recording: Recording, services: AppServices, preferences: AppPreferences) {
        self.recording = recording
        self.services = services
        self.preferences = preferences
    }

    /// What is shown is what is asked for, also when the languages change meanwhile.
    var pick: LanguagePick? { chosen.flatMap { preferences.languages.valid($0, preferences.table) } }

    /// Every model that knows the language, the app's own first.
    var engines: [EngineID] {
        switch pick {
        case nil: []
        case .automatic?: [.parakeetV3]
        case .language(let language)?: preferences.table.engines(for: language)
        }
    }

    /// The one tapped, else the one the app would take.
    var selected: EngineID? {
        let engines = engines
        if let tapped, tapped.pick == pick, engines.contains(tapped.engine) { return tapped.engine }
        // What a choice from an earlier version goes on with, where it is one of these.
        if let asked = preferences.request(for: pick)?.engine, engines.contains(asked) { return asked }
        return switch pick {
        case nil: nil
        case .automatic?: .parakeetV3
        case .language(let language)?: preferences.table.engine(for: language)
        }
    }

    var request: TranscriptionRequest? { selected.flatMap(request(of:)) }

    private func request(of engine: EngineID) -> TranscriptionRequest? {
        pick.map { TranscriptionRequest(engine: engine, language: $0.language) }
    }

    func asset(of engine: EngineID) -> SpeechAsset? {
        switch pick {
        case nil: nil
        case .automatic?: .parakeet
        case .language(let language)?: preferences.table.asset(engine, for: language)
        }
    }

    /// Each listed request, to be asked about again when the list changes.
    var requests: [TranscriptionRequest] { engines.compactMap(request(of:)) }

    func availability(of engine: EngineID) -> EngineAvailability? { request(of: engine).flatMap { answers[$0] } }

    var canStart: Bool { !isStarting && selected.flatMap(availability(of:)) == .ready }

    /// The only model for the language, when it is not there: its set-up stands at the bottom too.
    var onlyMissing: EngineID? {
        let engines = engines
        return engines.count == 1 && availability(of: engines[0]) == .needsSetup ? engines[0] : nil
    }

    func choose(_ pick: LanguagePick) {
        isChosen = true
        chosen = pick
        tapped = nil
        offered = nil
    }

    func choose(_ engine: EngineID) {
        guard let pick else { return }
        tapped = (pick, engine)
        offered = nil
    }

    /// The consent for `engine` opens. The selection stays until it can be used.
    func offer(_ engine: EngineID) {
        offered = pick.map { Offer(pick: $0, engine: engine) }
    }

    var offeredAsset: SpeechAsset? { offered.flatMap { asset(of: $0.engine) } }

    /// The state of the offered download changed.
    func heard(_ state: ModelSetupState?) {
        switch state {
        case .waiting, .downloading, .verifying, .preparing: offered?.hasStarted = true
        case .notInstalled, .failed: if offered?.hasStarted == true { offered = nil }
        default: break
        }
    }

    /// The consent was closed. Without a download on its way there is nothing to wait for.
    func consentClosed(_ state: ModelSetupState?) {
        switch state {
        case nil, .notInstalled, .failed, .updateRequired, .removing: offered = nil
        case .waiting, .downloading, .verifying, .preparing: offered?.hasStarted = true
        case .ready: break
        }
    }

    /// The language the recording was asked in or transcribed in, never the phone's. It never
    /// takes the place of one that was chosen meanwhile.
    func load() async {
        await preferences.readSystemLanguages(services.transcription)
        var had = recording.transcriptionRequest?.pick
        if had == nil { had = (try? await services.library.transcript(for: recording.id))?.pick }
        guard !isChosen else { return }
        chosen = preferences.languages.valid(had, preferences.table)
    }

    /// Call for each new list of `requests`, and when a download may have ended.
    func check() async {
        // Side by side: one engine that is slow to answer holds back no other row.
        let asked = requests.map { request in Task { await ask(request) } }
        for task in asked { await task.value }
        if let offered, offered.pick == pick, availability(of: offered.engine) == .ready { choose(offered.engine) }
    }

    private func ask(_ request: TranscriptionRequest) async {
        let newest = checking[request] ?? NewestAnswer()
        checking[request] = newest
        await newest.ask {
            await services.transcription.availability(of: request.engine, language: request.language)
        } use: { answers[request] = $0 }
    }

    /// Asked again first: the model can be removed and the language lost meanwhile. Only
    /// what was shown at the tap is sent, and nothing once the sheet has been left.
    func start(_ actions: RecordingActions) async {
        guard canStart, let shown = request else { return }
        isStarting = true
        defer { isStarting = false }
        await preferences.readSystemLanguages(services.transcription)
        await ask(shown)
        guard request == shown, answers[shown] == .ready, actions.sheet == .transcribeAgain(recording) else { return }
        actions.choose(shown, for: recording)
    }
}
