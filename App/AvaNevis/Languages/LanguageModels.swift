import AVCore
import Foundation

/// The rows of the chosen languages, in Settings and at first launch.
enum LanguageRows {
    /// The usual one first, then as they are saved.
    static func ordered(_ settings: LanguageSettings) -> [String] {
        let usual = settings.usual.map { [$0] } ?? []
        return usual + settings.languages.filter { $0 != settings.usual }
    }

    /// Below the name: the model, and what its files are doing. `nil` without a model.
    static func line(_ engine: EngineID?, state: ModelSetupState?, bytes: Int64?) -> String? {
        guard let engine else { return nil }
        let name = LanguageNames.engine(engine)
        let what: String? = switch state {
        case nil, .ready?, .preparing?: nil
        case .notInstalled?:
            bytes.map { String(localized: "Download \(ImportWording.size($0))") } ?? String(localized: "Download")
        case .downloading(_, _, let fraction)?:
            fraction > 0
                ? String(localized: "Downloading \(fraction.formatted(.percent.precision(.fractionLength(0))))")
                : String(localized: "Downloading")
        case .waiting(let reason)?:
            reason == .waitingForWiFi ? String(localized: "Waiting for Wi-Fi") : String(localized: "Waiting for a connection")
        case .verifying?: String(localized: "Verifying download")
        case .removing?: String(localized: "Removing model")
        case .updateRequired?: String(localized: "Update required")
        case .failed?: String(localized: "Setup did not finish")
        }
        return what.map { name + " · " + $0 } ?? name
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

    private var waiting: [String: Task<Void, Never>] = [:]

    /// Call when the person agreed to the download.
    /// - Parameters:
    ///   - states: of the files waited for, starting with the current state.
    ///   - use: takes the model. Called at most once.
    func wait(
        for language: String, states: @escaping @MainActor () async -> AsyncStream<ModelSetupState>?,
        use: @escaping @MainActor () -> Void
    ) {
        end(language)
        waiting[language] = Task {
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
    }

    func end(_ language: String) { waiting.removeValue(forKey: language)?.cancel() }
}
