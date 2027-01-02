import AVCore
import Observation

/// One transcription model, as "All models" lists it.
struct ModelEntry: Hashable, Identifiable {
    var engine: EngineID
    var asset: SpeechAsset
    var name: String
    /// The codes of every language it writes. For Apple's packs: every code that means this one.
    var languages: [String]
    var id: SpeechAsset { asset }
}

/// Every transcription model. No views, so that it is tested without them.
enum AllModels {
    /// Each model once: Parakeet, every pack of Apple's and every file of TinyASR.
    /// - Parameter packs: codes of packs the app uses or has claimed. The first code of a pack
    ///   is the one its row works with, so these go before the system's own list.
    @MainActor
    static func entries(table: EngineTable, packs: [String], speech: any SpeechLanguageSetup) async -> [ModelEntry] {
        var entries = [ModelEntry(
            engine: .parakeetV3, asset: .parakeet, name: "Parakeet v3", languages: EngineTable.parakeetLanguages.sorted()
        )]
        var apple: [ModelEntry] = []
        var known: [ModelID: Int] = [:]
        var seen: Set<String> = []
        for code in speech.isDeviceSupported ? packs + (table.apple ?? []) : [] where seen.insert(code).inserted {
            guard let pack = await speech.descriptor(for: code)?.id else { continue }
            if let index = known[pack] {
                apple[index].languages.append(code)
            } else {
                known[pack] = apple.count
                apple.append(ModelEntry(engine: .appleSpeech, asset: .appleSpeech(code), name: LanguageNames.name(code), languages: [code]))
            }
        }
        let tiny = Dictionary(grouping: table.tiny, by: \.model).map { model, entries in
            let names = entries.map { LanguageNames.name($0.language) }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            return ModelEntry(
                engine: .tinyASR, asset: .tinyASR(model), name: names.formatted(.list(type: .and)),
                languages: entries.map(\.language)
            )
        }
        func byName(_ one: ModelEntry, _ other: ModelEntry) -> Bool { one.name.localizedStandardCompare(other.name) == .orderedAscending }
        entries += apple.sorted(by: byName) + tiny.sorted(by: byName)
        return entries
    }

    /// Parakeet, Apple Speech and TinyASR, without those that have nothing to show.
    /// - Parameter search: part of a model's name or of one of its languages' names.
    static func sections(
        _ entries: [ModelEntry], search: String, onlyOnDevice: Bool, states: [SpeechAsset: ModelSetupState]
    ) -> [(engine: EngineID, entries: [ModelEntry])] {
        let shown = entries.filter { entry in
            guard !onlyOnDevice || states[entry.asset].map(isOnDevice) == true else { return false }
            if search.isEmpty { return true }
            let names = [LanguageNames.engine(entry.engine), entry.name] + entry.languages.map(LanguageNames.name)
            return names.contains { $0.localizedStandardContains(search) }
        }
        return [EngineID.parakeetV3, .appleSpeech, .tinyASR].compactMap { engine in
            let own = shown.filter { $0.engine == engine }
            return own.isEmpty ? nil : (engine, own)
        }
    }

    /// Its files are here, also when they cannot be used now.
    private static func isOnDevice(_ state: ModelSetupState) -> Bool {
        switch state {
        case .ready, .preparing, .updateRequired, .failed(code: ModelSetupPresentation.removeFailedCode, _): true
        default: false
        }
    }

    /// The chosen languages that are transcribed with it, or go on being because of an
    /// earlier choice.
    static func users(of entry: ModelEntry, settings: LanguageSettings, table: EngineTable) -> [String] {
        settings.downloads(table).filter { download in
            if download.asset == entry.asset { return true }
            guard case .appleSpeech(let code) = download.asset, entry.engine == .appleSpeech else { return false }
            return entry.languages.contains(code)
        }.flatMap(\.languages)
    }

    /// Under a section with many rows, what its rows would all say.
    static func about(_ engine: EngineID) -> String? {
        switch engine {
        case .appleSpeech:
            String(localized: "The system keeps these language packs up to date. Apple doesn’t report their size.")
        case .tinyASR: String(localized: "Small models, each made for a few languages.")
        default: nil
        }
    }

    /// Below the name in the list of all models, without what stands under the section.
    static func rowDetail(_ engine: EngineID, bytes: Int64?) -> String? {
        about(engine) == nil ? detail(engine, bytes: bytes) : bytes.map { ImportWording.size($0) }
    }

    /// Below the name: the size, and why one would take it.
    static func detail(_ engine: EngineID, bytes: Int64?) -> String {
        (bytes.map { ImportWording.size($0) } ?? String(localized: "Size unavailable")) + " · " + reason(engine)
    }

    /// Why one would take it.
    static func reason(_ engine: EngineID) -> String {
        switch engine {
        case .parakeetV3: String(localized: "Covers \(EngineTable.parakeetLanguages.count) languages")
        case .appleSpeech: String(localized: "Updated by the system")
        default: String(localized: "Small, for a few languages")
        }
    }
}

/// The page of all models. It asks each state once for as long as the page lives, and then
/// only hears of changes.
@MainActor
@Observable
final class AllModelsModel {
    private(set) var entries: [ModelEntry] = []
    let assets = AssetStates()
    var search = ""
    var onlyOnDevice = false
    /// Whether an empty list means that there is none. A model that is on the device is missing
    /// from "On device" until its state is known.
    var knowsWhenNoneIsThere: Bool { !entries.isEmpty && (!onlyOnDevice || assets.hasAllFirstStates) }
    @ObservationIgnored private var following: Task<Void, Never>?
    /// What the system offered when the entries were made.
    @ObservationIgnored private var apple: [String]?
    /// How long the list waits for all states before it shows those it has.
    @ObservationIgnored private let patience: @Sendable () async throws -> Void

    init(patience: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .milliseconds(500)) }) {
        self.patience = patience
    }

    /// Call whenever the page appears or the system's languages change.
    func start(services: AppServices, dependencies: SettingsDependencies, preferences: AppPreferences) {
        guard following == nil || apple != preferences.table.apple else {
            Task { await assets.recheckParts(dependencies.modelDetails) }
            return
        }
        let assets = assets
        let patience = patience
        following?.cancel()
        apple = preferences.table.apple
        following = Task { [weak self] in
            await preferences.readSystemLanguages(services.transcription)
            let speech = dependencies.speech
            let table = preferences.table
            guard !Task.isCancelled else { return }
            self?.apple = table.apple
            let used = preferences.languages.downloads(table).compactMap {
                if case .appleSpeech(let code) = $0.asset { code } else { String?.none }
            } + preferences.speechPackLanguages
            let claimed = await LanguageDownloads.claimed(besides: used, speech: speech)
            let entries = await AllModels.entries(table: table, packs: used + claimed, speech: speech)
            guard !Task.isCancelled else { return }
            self?.entries = entries
            await assets.follow(
                entries.map(\.asset), services: services, speech: speech, details: dependencies.modelDetails, patience: patience
            )
        }
    }

    isolated deinit { following?.cancel() }
}
