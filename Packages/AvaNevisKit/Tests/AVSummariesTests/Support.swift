import AVCore
@testable import AVSummaries
@testable import AVWork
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
    /// Those it was asked for.
    private(set) var formats: Set<SummaryFormat> = []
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

    // MARK: In memory

    /// As a downloaded model: it has to be opened, and stops off screen.
    nonisolated let isDownloaded: Bool
    nonisolated var stopsOffScreen: Bool { isDownloaded }
    private var isLoaded = false
    private(set) var opened = 0
    private(set) var closed = 0
    private var openError: SummaryModelError?
    private var holdsOpening = false
    private(set) var isOpening = false
    /// Called while it is being closed.
    private var closing: @Sendable () async -> Void = {}

    init(isDownloaded: Bool = false) { self.isDownloaded = isDownloaded }

    var isOpen: Bool { isLoaded || !isDownloaded }
    func failToOpen(_ error: SummaryModelError?) { openError = error }
    func holdOpening(_ held: Bool) { holdsOpening = held }
    func whileClosing(_ body: @escaping @Sendable () async -> Void) { closing = body }
    private var stopsNext = false
    /// The next piece finds that the graphics chip stopped.
    func stopOnce() { stopsNext = true }

    func open() async throws(SummaryModelError) {
        guard isDownloaded, !isLoaded else { return }
        isOpening = true
        defer { isOpening = false }
        while holdsOpening {
            if Task.isCancelled { throw .notLoaded }
            try? await Task.sleep(for: .milliseconds(2))
        }
        if let openError { throw openError }
        opened += 1
        isLoaded = true
    }

    func close() async {
        guard isLoaded else { return }
        await closing()
        isLoaded = false
        closed += 1
    }

    private var freeMerges = Int.max
    /// The same for the calls that bring overviews together.
    func holdMerges(_ held: Bool, after count: Int = 0) { freeMerges = held ? count : .max }

    private var isDeaf = false
    /// A held call does not notice that it was cancelled.
    func ignoreCancellation(_ deaf: Bool) { isDeaf = deaf }

    /// Quotes the first line of the piece.
    static func honest(_ text: String) -> PieceDraft {
        let quote = text.split(whereSeparator: \.isNewline).first.map { String($0.prefix(60)) } ?? ""
        return PieceDraft(overview: "Somebody spoke.", keyPoints: [.init(quote: quote, title: "Said", text: "Said was \(quote.prefix(45)).")])
    }

    func availability() -> SummaryAvailability { state }
    func supports(language: String) -> Bool { languages.contains(language) }
    func contextTokens() -> Int { context }
    func pieceOverhead(language: String, as format: SummaryFormat) -> Int { 700 }
    /// How many texts each call for many got.
    private(set) var batches: [Int] = []
    /// As the protocol does it, and notes the call.
    func tokens(in texts: [String]) async -> [Int] {
        batches.append(texts.count)
        var counts: [Int] = []
        for text in texts { counts.append(Task.isCancelled ? 0 : await tokens(in: text)) }
        return counts
    }
    func tokens(in text: String) async -> Int {
        if text.hasSuffix(" came.") {
            overviewCounts += 1
            while holdsOverviewCounts { try? await Task.sleep(for: .milliseconds(2)) }
        }
        return text.utf8.count / 4 + 1
    }

    private var holdsOverviewCounts = false
    /// How many overviews were counted.
    private(set) var overviewCounts = 0
    /// The counts of overviews do not come back until they are let go, not even when cancelled.
    func holdOverviewCounts(_ held: Bool) { holdsOverviewCounts = held }

    func summarize(piece: String, language: String, as format: SummaryFormat, answerTokens: Int) async throws(SummaryModelError) -> PieceDraft {
        pieces.append(piece)
        formats.insert(format)
        running += 1
        defer { running -= 1 }
        if stopsNext {
            stopsNext = false
            await close()
            throw .busy
        }
        let call = pieces.count
        while call > free {
            if Task.isCancelled, !isDeaf { throw .unusable }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return try answer(piece)
    }

    func overview(of overviews: [String], language: String, as format: SummaryFormat, answerTokens: Int) async throws(SummaryModelError) -> String {
        merges.append(overviews)
        formats.insert(format)
        running += 1
        defer { running -= 1 }
        let call = merges.count
        while call > freeMerges {
            if Task.isCancelled, !isDeaf { throw .unusable }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return try merged(overviews)
    }
}

/// The parts of General by the names a model gives them. Most tests are about these.
extension PieceDraft {
    init(overview: String, keyPoints: [Entry] = [], outcomes: [Entry] = [], nextSteps: [Entry] = [], openQuestions: [Entry] = []) {
        self.init(overview: overview, entries: [
            SummarySection.keyPoints: keyPoints, SummarySection.outcomes: outcomes, SummarySection.nextSteps: nextSteps,
            SummarySection.openQuestions: openQuestions,
        ])
    }
}

extension DraftCheck.Checked {
    var keyPoints: [SummaryItem] { items[SummarySection.keyPoints] ?? [] }
    var outcomes: [SummaryItem] { items[SummarySection.outcomes] ?? [] }
    var nextSteps: [SummaryItem] { items[SummarySection.nextSteps] ?? [] }
    var openQuestions: [SummaryItem] { items[SummarySection.openQuestions] ?? [] }
}

extension DeviceSummaries {
    /// One model for every writer.
    init(
        library: any SummaryLibrary, gate: HeavyWorkGate, device: SummaryDevice, model: any SummaryModel,
        tuning: SummaryTuning = SummaryTuning(), sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.init(library: library, gate: gate, device: device, sleep: sleep) { _ in (model, tuning) }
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
    private var whenRead: (@Sendable (Int) -> Void)?
    func tell(_ whenRead: @escaping @Sendable (Int) -> Void) { self.whenRead = whenRead }
    private var changes: [Int: SummarySource] = [:]
    /// The source is another one after it was read that many times.
    func set(source: SummarySource, afterReads count: Int) { changes[count] = source }
    func summarySource(for id: RecordingID) -> SummarySource? {
        let now = source
        reads += 1
        whenRead?(reads)
        if let next = changes[reads] { source = next }
        return now
    }
    private var holdsSaving = false
    private(set) var isSaving = false
    func holdSaving(_ held: Bool) { holdsSaving = held }

    private(set) var replaced: [SummaryID?] = []
    func summaryIsSaved(by job: WorkJobID, for id: RecordingID) -> Bool { saved.contains { $0.job == job } }
    func saveSummary(_ summary: FinishedSummary, for id: RecordingID, replacing replaced: SummaryID?) async throws {
        isSaving = true
        defer { isSaving = false }
        while holdsSaving { try? await Task.sleep(for: .milliseconds(2)) }
        if let refusal { throw refusal }
        saved.append(summary)
        self.replaced.append(replaced)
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
    func start(_ id: RecordingID, with writer: SummaryWriter = .apple) async { await start(id, SummaryRequest(writer: writer)) }
    func availability(for id: RecordingID) async -> SummaryAvailability { await availability(for: id, with: .apple) }
}

/// Has the device for as long as a test wants.
actor Occupier: WorkPerformer {
    private var isHeld = true
    func end() { isHeld = false }
    func readiness(of job: WorkTicket) -> WorkReadiness { .ready }
    func perform(_ job: WorkTicket, _ lease: HeavyWorkGate.Lease) async -> WorkTurn {
        while isHeld { try? await Task.sleep(for: .milliseconds(2)) }
        return WorkTurn(.done)
    }
    func interrupt(_ id: WorkJobID, for reason: WorkInterruption) {}
    func discard(_ job: WorkTicket) -> Bool { true }
}

/// The real order on a folder of its own, with nothing but summaries in it.
struct Order: Sendable {
    let queue: WorkQueue
    let root: URL
    let occupier = Occupier()

    init(
        _ service: DeviceSummaries, _ gate: HeavyWorkGate, root: URL? = nil, isActive: Bool = true, isTooHot: @escaping @Sendable () -> Bool = { false },
        write: (@Sendable (Data, URL) throws -> Void)? = nil
    ) async {
        self.root = root ?? FileManager.default.temporaryDirectory.appending(path: "summaries-\(UUID().uuidString)")
        var store = WorkStore(root: self.root)
        if let write { store.writeFile = write }
        queue = WorkQueue(
            gate: gate, store: store, recording: { _ in .withTranscript }, isTooHot: isTooHot,
            sleep: { _ in try await Task.sleep(for: .milliseconds(1)) }
        )
        await queue.connect(service, for: .summary)
        await queue.connect(occupier, for: .speakers)
        await service.follow(queue)
        await queue.setAppActive(isActive)
        await queue.start()
    }

    /// Something else has the device, until `occupier.end`.
    func occupy(_ gate: HeavyWorkGate) async {
        await queue.add(.speakers, for: RecordingID("elsewhere"), WorkRequest(), origin: .person)
        await eventually("The device is free") { await gate.holder == "speakers" }
    }

    var files: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).filter { $0.hasSuffix(".json") } }
    func remove() { try? FileManager.default.removeItem(at: root) }
}
