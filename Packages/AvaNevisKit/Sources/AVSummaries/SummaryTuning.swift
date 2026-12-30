import Foundation

/// How a transcript is split and how much of each piece is kept. All of it is provisional:
/// it was settled with made-up transcripts on a Mac, and the trial on an iPhone is to come.
struct SummaryTuning: Sendable {
    /// Room for the model's answer about one piece, in tokens.
    var answerTokens = 1000
    /// With 400 the model sometimes did not come to an end.
    var overviewTokens = 800
    /// Overviews that are brought together in one go. With more the model only lists topics.
    var mergedAtOnce = 5
    /// Kept free, because the instructions of the system are not counted.
    var reserveTokens = 200
    /// No piece is larger, however much room the model has: with more text it misses more.
    var largestPieceTokens = 2200
    /// A refused piece is halved until it is this small. Then it counts as missing.
    var smallestPieceTokens = 300
    /// Lines are put together to paragraphs of this length, each with one time.
    var paragraphSeconds: TimeInterval = 30
    /// Of a list that does not say it itself, see `PieceForm`.
    var keptPerList = 8
    /// Letters and digits. With less the model makes something up.
    var leastSpeech = 80
    /// How much of a quote must be found in the transcript.
    var quoteMatch = 0.6
    /// After the system stopped the model for a while.
    var busyPauses: [Duration] = [.seconds(5), .seconds(15), .seconds(30)]

    /// For a model with room for 8,192 tokens. The room goes to the answers: in scripts that take many
    /// tokens an answer could be cut off. The longest of 217 trial answers had 789, Persian among them.
    static let downloaded = {
        var tuning = SummaryTuning()
        tuning.answerTokens = 2000
        tuning.overviewTokens = 1200
        return tuning
    }()
}
