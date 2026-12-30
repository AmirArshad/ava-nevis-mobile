import AVCore
import Foundation

/// What a model says about one piece of a transcript. Each entry carries the words it is
/// based on; they are looked up in the transcript, and an entry without them is dropped.
struct PieceDraft: Hashable, Sendable {
    struct Entry: Hashable, Sendable {
        var quote: String
        var title: String?
        var text: String
        var owner: String?
        var due: String?
        /// The other facts: who said it, or what kind it is.
        var note: String?

        init(quote: String, title: String? = nil, text: String, owner: String? = nil, due: String? = nil, note: String? = nil) {
            self.quote = quote
            self.title = title
            self.text = text
            self.owner = owner
            self.due = due
            self.note = note
        }
    }

    var overview: String
    /// By the key of their part.
    var entries: [String: [Entry]] = [:]
}

enum SummaryModelError: Error, Hashable, Sendable {
    /// The text and the answer do not fit into the model.
    case tooLong
    /// The model's safety rules, or the model itself, did not take this text.
    case refused
    /// The answer was not whole.
    case unusable
    /// An error that the system has not explained. On screen it counts as `unusable`. Off screen it can
    /// mean that the system stopped the model.
    case unknown
    /// Too much was asked of the model in a short time, or the app was not on screen.
    case busy
    case unavailable(SummaryAvailability)
    /// The files are right and the model did not come into memory.
    case notLoaded
}

/// The model behind a summary: `AppleSummaryModel` or a `DownloadedSummaryModel`. Tests have a double.
protocol SummaryModel: Sendable {
    /// For the user.
    var name: String { get }
    /// `nil`: the system's own model.
    var id: ModelID? { get }
    /// Another one can write in another way.
    func revision() async -> String
    /// `ready`, or why the model cannot be used on this device at all.
    func availability() async -> SummaryAvailability
    /// Whether a job could run with it. A device that can never run it is `ready`: the job then
    /// fails with the reason when its turn comes.
    func readiness() async -> WorkReadiness
    /// Something each time the answer can have changed.
    func changes() async -> AsyncStream<WorkReadiness>
    func supports(language: String) async -> Bool
    /// It cannot work while the app is off screen, not even to finish what it began.
    var stopsOffScreen: Bool { get }
    /// Whether it is in memory. The calls below need that.
    var isOpen: Bool { get async }
    /// Takes the model into memory. Only for who holds the `HeavyWorkGate`.
    func open() async throws(SummaryModelError)
    /// The memory is free when this returns. Does nothing when it is not open.
    func close() async
    /// All the model can hold, with its instructions and its answer.
    func contextTokens() async -> Int
    /// What a piece costs besides its text.
    func pieceOverhead(language: String, as format: SummaryFormat) async -> Int
    func tokens(in text: String) async -> Int
    /// The same for many at once. After a cancel the answer is not to be used.
    func tokens(in texts: [String]) async -> [Int]
    func summarize(piece: String, language: String, as format: SummaryFormat, answerTokens: Int) async throws(SummaryModelError) -> PieceDraft
    /// One overview from those of the pieces, in their order.
    func overview(of overviews: [String], language: String, as format: SummaryFormat, answerTokens: Int) async throws(SummaryModelError) -> String
}

/// The system keeps its own model and takes care of its memory.
extension SummaryModel {
    var id: ModelID? { nil }
    /// Its own model comes with the system.
    func revision() async -> String { ProcessInfo.processInfo.operatingSystemVersionString }
    func readiness() async -> WorkReadiness { await availability().missing(id) ?? .ready }
    func changes() async -> AsyncStream<WorkReadiness> { AsyncStream { $0.finish() } }
    var stopsOffScreen: Bool { false }
    var isOpen: Bool { get async { true } }
    func tokens(in texts: [String]) async -> [Int] {
        var counts: [Int] = []
        for text in texts { counts.append(Task.isCancelled ? 0 : await tokens(in: text)) }
        return counts
    }
    func open() async throws(SummaryModelError) {}
    func close() async {}
}

extension SummaryAvailability {
    /// What a job waits for. `nil` for what stays as it is.
    func missing(_ model: ModelID?) -> WorkReadiness? {
        switch self {
        case .needsSetup, .turnedOff, .notReady: .missing(model)
        case .ready, .deviceNotEligible, .tooLittleMemory, .unsupportedLanguage, .tooLittleSpeech: nil
        }
    }
}
