import AVCore
import Foundation

/// The rows of the chosen languages, in Settings and at first launch.
enum LanguageRows {
    /// The usual one first, then as they are saved.
    static func ordered(_ settings: LanguageSettings) -> [String] {
        let usual = settings.usual.map { [$0] } ?? []
        return usual + settings.languages.filter { $0 != settings.usual }
    }

    /// Below the language: what its download is doing, in the words used everywhere, and
    /// the model's name on a line of its own. `nil` without a model.
    @MainActor static func line(_ engine: EngineID?, state: ModelSetupState?, bytes: Int64?) -> String? {
        guard let engine else { return nil }
        let name = LanguageNames.engine(engine)
        let what: String? = switch state {
        case .removing?: String(localized: "Removing")
        case .failed(code: ModelSetupPresentation.removeFailedCode, _)?: String(localized: "Couldn’t remove")
        // Nothing measured yet, so no number.
        case .downloading(_, _, 0)?: QueueWording.downloading
        case .preparing?: QueueWording.loadingModel
        case let state?:
            TextState(asset: state, language: nil, bytes: bytes)?.line(device: SettingsDependencies.deviceName)
        case nil: nil
        }
        return what.map { $0 + "\n" + name } ?? name
    }

    /// The button that leads to the download of another model for a language.
    static func downloadButton(_ language: String, bytes: Int64?) -> String {
        let words = String(localized: "Download and use for \(language)")
        return bytes.map { words + " · " + ImportWording.size($0) } ?? words
    }
}

/// The model one language is transcribed with, and the others that know it.
struct LanguageModels: Equatable {
    struct Choice: Hashable, Identifiable {
        var engine: EngineID
        var asset: SpeechAsset
        var id: SpeechAsset { asset }
    }

    /// `nil`: nobody takes it here, the person wanted none, or the system has not said yet.
    var current: Choice?
    var others: [Choice]

    /// - Parameter settings: also a draft, whose choices count.
    init(_ language: String, settings: LanguageSettings, table: EngineTable) {
        var table = table
        table.chosen = settings.chosen
        if let request = settings.request(for: .language(language), table: table), request.engine != .unassigned {
            current = (table.asset(request.engine, for: language) ?? request.asset).map { Choice(engine: request.engine, asset: $0) }
        }
        let used = current?.engine
        others = table.engines(for: language).filter { $0 != used }.compactMap { engine in
            table.asset(engine, for: language).map { Choice(engine: engine, asset: $0) }
        }
    }
}

/// "Use for Persian" with a model that is not here yet: it is taken once its files can be
/// used. The wait goes on when the page is closed, and ends when the download is cancelled
/// or fails, or when something else is chosen for the language.
@MainActor
final class LanguageSwitches {
    static let shared = LanguageSwitches()

    /// The `id` keeps a wait that ends late from taking the newer one off.
    private var waiting: [String: (id: UUID, task: Task<Void, Never>)] = [:]

    func isWaiting(for language: String) -> Bool { waiting[language] != nil }

    /// Call when the person agreed to the download.
    /// - Parameters:
    ///   - states: of the files waited for, starting with the current state.
    ///   - use: takes the model. Called at most once.
    /// - Returns: the wait, which a test sees end.
    @discardableResult
    func wait(
        for language: String, states: @escaping @MainActor () async -> AsyncStream<ModelSetupState>?,
        use: @escaping @MainActor () -> Void
    ) -> Task<Void, Never> {
        end(language)
        let id = UUID()
        let task = Task {
            defer { if waiting[language]?.id == id { waiting[language] = nil } }
            guard let updates = await states() else { return }
            var hasStarted = false
            var isFirst = true
            for await state in updates {
                guard !Task.isCancelled else { return }
                switch state {
                case .ready, .preparing:
                    use()
                    return
                case .waiting, .downloading, .verifying:
                    hasStarted = true
                case .failed:
                    // The first state can be what an earlier attempt came to.
                    if !isFirst { return }
                case .updateRequired:
                    if hasStarted || !isFirst { return }
                case .notInstalled, .removing:
                    if hasStarted { return }
                }
                isFirst = false
            }
        }
        waiting[language] = (id, task)
        return task
    }

    func end(_ language: String) { waiting.removeValue(forKey: language)?.task.cancel() }
}
