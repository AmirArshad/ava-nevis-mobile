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

        init(quote: String, title: String? = nil, text: String, owner: String? = nil, due: String? = nil) {
            self.quote = quote
            self.title = title
            self.text = text
            self.owner = owner
            self.due = due
        }
    }

    var overview: String
    var keyPoints: [Entry] = []
    var outcomes: [Entry] = []
    var nextSteps: [Entry] = []
    var openQuestions: [Entry] = []
}

enum SummaryModelError: Error, Hashable, Sendable {
    /// The text and the answer do not fit into the model.
    case tooLong
    /// The model's safety rules, or the model itself, did not take this text.
    case refused
    /// The answer was not whole.
    case unusable
    /// Too much was asked of the model in a short time, or the app was not on screen.
    case busy
    case unavailable(SummaryAvailability)
}

/// The model behind a summary. The real one is `AppleSummaryModel`; tests have a double.
protocol SummaryModel: Sendable {
    /// For the user.
    var name: String { get }
    /// `ready`, or why the model cannot be used on this device at all.
    func availability() async -> SummaryAvailability
    func supports(language: String) async -> Bool
    /// All the model can hold, with its instructions and its answer.
    func contextTokens() async -> Int
    /// What a piece costs besides its text.
    func pieceOverhead(language: String) async -> Int
    func tokens(in text: String) async -> Int
    func summarize(piece: String, language: String, answerTokens: Int) async throws(SummaryModelError) -> PieceDraft
    /// One overview from those of the pieces, in their order.
    func overview(of overviews: [String], language: String, answerTokens: Int) async throws(SummaryModelError) -> String
}
