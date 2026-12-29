import AVCore
@testable import AVSummaries
import Foundation
import Testing

/// Gives the answers a test wants, and notes what it was asked.
actor StandInModel: SummaryModel {
    nonisolated let name = "Stand-in"
    var state = SummaryAvailability.ready
    var languages: Set<String> = ["en", "de"]
    var context = 4096
    private(set) var pieces: [String] = []
    private(set) var merges: [[String]] = []
    private(set) var running = 0
    private var answer: @Sendable (String) throws(SummaryModelError) -> PieceDraft = { text throws(SummaryModelError) in StandInModel.honest(text) }
    private var merged: @Sendable ([String]) throws(SummaryModelError) -> String = { list throws(SummaryModelError) in "All of it." }
    /// How many calls come back at once.
    private var free = Int.max

    func set(state: SummaryAvailability) { self.state = state }
    func set(context: Int) { self.context = context }
    func answer(_ body: @escaping @Sendable (String) throws(SummaryModelError) -> PieceDraft) { answer = body }
    func merge(_ body: @escaping @Sendable ([String]) throws(SummaryModelError) -> String) { merged = body }
    /// The next calls do not come back until they are let go or cancelled.
    func hold(_ held: Bool, after count: Int = 0) { free = held ? count : .max }

    private var freeMerges = Int.max
    /// The same for the calls that bring overviews together.
    func holdMerges(_ held: Bool, after count: Int = 0) { freeMerges = held ? count : .max }

    /// Quotes the first line of the piece.
    static func honest(_ text: String) -> PieceDraft {
        let quote = text.split(whereSeparator: \.isNewline).first.map { String($0.prefix(60)) } ?? ""
        return PieceDraft(overview: "Somebody spoke.", keyPoints: [.init(quote: quote, title: "Said", text: "Said was \(quote.prefix(45)).")])
    }

    func availability() -> SummaryAvailability { state }
    func supports(language: String) -> Bool { languages.contains(language) }
    func contextTokens() -> Int { context }
    func pieceOverhead(language: String) -> Int { 700 }
    func tokens(in text: String) async -> Int {
        if holdsOverviewCounts, text.hasSuffix(" came.") {
            overviewCounts += 1
            while holdsOverviewCounts { try? await Task.sleep(for: .milliseconds(2)) }
        }
        return text.utf8.count / 4 + 1
    }

    private var holdsOverviewCounts = false
    /// How many counts of an overview were held.
    private(set) var overviewCounts = 0
    /// The counts of overviews do not come back until they are let go, not even when cancelled.
    func holdOverviewCounts(_ held: Bool) { holdsOverviewCounts = held }

    func summarize(piece: String, language: String, answerTokens: Int) async throws(SummaryModelError) -> PieceDraft {
        pieces.append(piece)
        running += 1
        defer { running -= 1 }
        let call = pieces.count
        while call > free {
            if Task.isCancelled { throw .unusable }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return try answer(piece)
    }

    func overview(of overviews: [String], language: String, answerTokens: Int) async throws(SummaryModelError) -> String {
        merges.append(overviews)
        running += 1
        defer { running -= 1 }
        let call = merges.count
        while call > freeMerges {
            if Task.isCancelled { throw .unusable }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return try merged(overviews)
    }
}

/// One recording and what is saved for it.
actor StandInLibrary: SummaryLibrary {
    var source: SummarySource?
    private(set) var saved: [FinishedSummary] = []
    private var refusal: (any Error)?

    init(_ source: SummarySource?) { self.source = source }
    func set(source: SummarySource?) { self.source = source }
    func refuse(_ error: any Error) { refusal = error }

    func summaries(for id: RecordingID) -> [RecordingSummary] { [] }
    private var reads = 0
    private var changes: [Int: SummarySource] = [:]
    /// The source is another one after it was read that many times.
    func set(source: SummarySource, afterReads count: Int) { changes[count] = source }
    func summarySource(for id: RecordingID) -> SummarySource? {
        let now = source
        reads += 1
        if let next = changes[reads] { source = next }
        return now
    }
    func saveSummary(_ summary: FinishedSummary, for id: RecordingID) throws {
        if let refusal { throw refusal }
        saved.append(summary)
    }
    func deleteSummary(_ summary: SummaryID, for id: RecordingID) {}
    func exportSummary(_ summary: SummaryID, for id: RecordingID) throws -> URL { throw SummarySaveError.notFound }
}

/// Lines of English speech, ten seconds each.
func speech(_ lines: Int, hash: String = "sha256:1", names: String = "", also extra: [Int: String] = [:]) -> SummarySource {
    SummarySource(
        segments: (0..<lines).map { index in
            TranscriptSegment(
                start: Double(index) * 10, end: Double(index) * 10 + 9,
                text: extra[index] ?? "This is line number \(index) of a long talk about the garden and the people who work in it every day.",
                speaker: index.isMultiple(of: 2) ? "Marta" : "Ilko"
            )
        },
        language: "en", hash: hash, speakerNamesHash: names
    )
}

func eventually(_ what: Comment, _ condition: () async -> Bool) async {
    // Long, for a Mac that is busy: it ends as soon as the condition holds.
    for _ in 0..<30_000 {
        if await condition() { return }
        try? await Task.sleep(for: .milliseconds(2))
    }
    Issue.record(what)
}

extension SummaryService {
    /// Most tests are about any writer.
    func start(_ id: RecordingID) async { await start(id, with: .apple) }
    func availability(for id: RecordingID) async -> SummaryAvailability { await availability(for: id, with: .apple) }
}
