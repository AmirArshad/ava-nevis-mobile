import AVCore
import Foundation

/// A recording with the live state of its transcription job.
struct HistoryRow: Hashable, Identifiable, Sendable {
    var recording: Recording
    /// `nil` when the queue has nothing to add to what is stored.
    var job: TranscriptionJobState?
    var id: RecordingID { recording.id }

    /// The library holds the outcome, the queue what is going on. A finished job
    /// says no more than the library, so it only counts until the library has caught up.
    init(recording: Recording, job: TranscriptionJobState?) {
        self.recording = recording
        switch job {
        case .completed: self.job = nil
        case .failed: self.job = recording.transcription == .pending ? job : nil
        case .waiting, .preparing, .running, nil: self.job = job
        }
        // The language was changed to one that nobody takes, and the job went with it.
        if recording.transcriptionRequest?.engine == .unassigned { self.job = nil }
    }

    enum TranscriptionAction: Hashable, Sendable {
        case transcribe, retry
        /// A finished transcript is there. A new one takes its place.
        case again
    }

    /// What the user can start by hand. Nothing while a job is on its way.
    var transcriptionAction: TranscriptionAction? {
        if case .failed = job { return .retry }
        guard job == nil else { return nil }
        if recording.audioOnly { return .transcribe }
        return switch recording.transcription {
        case .pending: .transcribe
        case .completed: .again
        case .failed(TranscriptionStatus.audioOnlyCode, _): .transcribe
        case .failed: .retry
        }
    }
}

/// The list: what the library holds, kept current, with the queue's live states.
@MainActor
@Observable
final class HistoryModel {
    enum Phase: Hashable { case loading, ready, failed(String) }

    enum SearchState: Hashable {
        case idle
        case searching
        case found([SearchGroup])
        case failed(String)
    }

    struct SearchGroup: Hashable, Identifiable {
        var row: HistoryRow
        var titleMatches: Bool
        /// Matching transcript lines, in time order.
        var lines: [SearchHit]
        var id: RecordingID { row.id }
    }

    private(set) var phase = Phase.loading
    private(set) var search = SearchState.idle
    /// The search found more than it shows.
    private(set) var searchLeavesOut = false
    /// Not kept: every launch shows everything.
    var tagFilter = TagFilter.all
    /// Newest first, as the library gives them.
    private(set) var rows: [HistoryRow] = [] {
        didSet { places = nil }
    }
    /// Where each recording stands in `rows`, so that a search result is found without
    /// going through all of them. Read it only after `rows`, which is what views observe. Made by
    /// the first search after a change of the list.
    @ObservationIgnored private var places: [RecordingID: Int]?
    /// Also of recordings that are not listed yet.
    @ObservationIgnored private var jobs: [RecordingID: TranscriptionJobState] = [:]
    /// Reloads can overtake each other: only one asked for after the last that counted is used.
    @ObservationIgnored private var asked = 0
    @ObservationIgnored private var answered = 0
    /// Counts changes to the list. A read that began before one is read again.
    @ObservationIgnored private var changes = 0
    /// Counts job updates, and says which was the last of each recording.
    @ObservationIgnored private var updates = 0
    @ObservationIgnored private var updated: [RecordingID: Int] = [:]
    /// The last reload that was to ask about known jobs, and the last that did.
    @ObservationIgnored private var askedAgain = 0
    @ObservationIgnored private var answeredAgain = 0
    /// How many recordings are in Recently Deleted, also those that cannot be read right
    /// now. `nil` when that could not be
    /// read; the way there is then shown without a number.
    private(set) var deletedCount: Int? = 0
    /// Counts what can change search results, for the view to search again.
    private(set) var revision = 0

    @ObservationIgnored private let library: any RecordingLibrary
    @ObservationIgnored private let transcription: any TranscriptionService

    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void

    init(
        library: any RecordingLibrary, transcription: any TranscriptionService,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.sleep = sleep
        self.library = library
        self.transcription = transcription
    }

    /// The recordings the tag filter lets through.
    var shownRows: [HistoryRow] { rows.filter { tagFilter.matches($0.recording) } }

    /// Likewise whole search results.
    func shown(_ groups: [SearchGroup]) -> [SearchGroup] {
        groups.filter { tagFilter.matches(current($0).recording) }
    }

    func contains(_ id: RecordingID) -> Bool { row(of: id) != nil }

    private func row(of id: RecordingID) -> HistoryRow? {
        // `rows` first, also when there is no place: the view has to hear of a change.
        let rows = rows
        let places = places ?? Dictionary(rows.indices.map { (rows[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
        self.places = places
        return places[id].map { rows[$0] }
    }

    /// Loads the list and follows both streams until the task is cancelled.
    func run() async {
        // Subscribed before the first read, so that nothing falls in between. The first
        // value only says to read everything.
        let changes = await library.changes().dropFirst()
        let updates = await transcription.jobUpdates()
        // The list stops listening while another screen covers it. What it knew of
        // the queue may be long over, so it is asked again.
        await reload(askingAgain: true)
        await countDeleted()
        await withTaskGroup(of: Void.self) { group in
            // Each time History opens. The user asked for nothing here, so a failure
            // is not shown; the next check tries again.
            group.addTask { _ = try? await self.library.purgeExpiredRecentlyDeleted() }
            group.addTask { for await change in changes { await self.apply(change) } }
            group.addTask { for await update in updates { await self.apply(update) } }
        }
    }

    /// - Parameter askingAgain: also asks the queue about recordings whose job is
    ///   known. An update that arrives meanwhile is newer than the answer and stays.
    func reload(askingAgain: Bool = false) async {
        asked += 1
        let turn = asked
        // A later reload that overtakes this one asks in its place.
        if askingAgain { askedAgain = turn }
        var tries = 0
        while true {
            let changesBefore = changes
            let updatesBefore = updates
            let again = askedAgain > answeredAgain
            do {
                let loaded = try await library.recordings()
                var states: [RecordingID: TranscriptionJobState]?
                if loaded.contains(where: { again || jobs[$0.id] == nil }) {
                    states = await transcription.jobStates()
                }
                guard turn > answered else { return }
                // Something was deleted or changed meanwhile. Not dropped: this may
                // be the read that brings a new recording. While changes keep coming, the
                // library is not asked without a pause.
                if changes != changesBefore {
                    tries += 1
                    if tries > 2 { try? await sleep(.milliseconds(50)) }
                    continue
                }
                answered = turn
                changes += 1
                if again { answeredAgain = turn }
                if let states {
                    for recording in loaded where (again || jobs[recording.id] == nil) && updated[recording.id, default: 0] <= updatesBefore {
                        jobs[recording.id] = states[recording.id]
                    }
                }
                let listed = Set(loaded.map(\.id))
                jobs = jobs.filter { listed.contains($0.key) || updated[$0.key, default: 0] > updatesBefore }
                let next = loaded.map { HistoryRow(recording: $0, job: jobs[$0.id]) }
                if rows != next { rows = next }
                phase = .ready
            } catch {
                guard turn > answered else { return }
                answered = turn
                phase = .failed(HistoryText.message(for: error))
            }
            revision += 1
            return
        }
    }

    func apply(_ change: LibraryChange) async {
        switch change {
        case .added:
            // A new recording has its place by date; the library knows it.
            await reload()
        case .reloaded:
            await reload()
            await countDeleted()
        case .updated(let id): await update(id)
        case .deleted(let id): remove(id)
        case .recentlyDeletedChanged: await countDeleted()
        }
    }

    func apply(_ update: TranscriptionJobUpdate) {
        let id = update.recordingID
        updates += 1
        updated[id] = updates
        jobs[id] = update.state
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        set(HistoryRow(recording: rows[index].recording, job: update.state), at: index)
    }

    private func update(_ id: RecordingID) async {
        do {
            var recording: Recording?
            var changesBefore: Int
            repeat {
                changesBefore = changes
                recording = try await library.recording(id)
                // A newer read or a delete has been applied: this answer may be older.
            } while changes != changesBefore
            guard let recording else { return remove(id) }
            guard let index = rows.firstIndex(where: { $0.id == id }) else { return await reload() }
            changes += 1
            set(HistoryRow(recording: recording, job: jobs[id]), at: index)
            revision += 1
        } catch {
            await reload()
        }
    }

    /// Every write to `rows` redraws the list, so an equal row is not written.
    private func set(_ row: HistoryRow, at index: Int) {
        guard rows[index] != row else { return }
        // The same recording in the same place.
        let places = places
        rows[index] = row
        self.places = places
    }

    private func countDeleted() async {
        do {
            deletedCount = try await library.recentlyDeletedSummary().count
        } catch {
            deletedCount = nil
        }
    }

    private func remove(_ id: RecordingID) {
        changes += 1
        if contains(id) { rows.removeAll { $0.id == id } }
        jobs[id] = nil
        revision += 1
    }

    // MARK: - Search

    /// The row of a search result as it is now: a transcription goes on while the results are
    /// on screen. One that has left the list stays as found until the next search.
    func current(_ group: SearchGroup) -> HistoryRow { row(of: group.id) ?? group.row }

    func search(_ query: String) async {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            search = .idle
            searchLeavesOut = false
            return
        }
        if search == .idle { search = .searching }
        do {
            let result = try await library.search(query)
            guard !Task.isCancelled else { return }
            search = .found(Self.groups(result.hits, rows: rows))
            searchLeavesOut = result.leavesOut
        } catch {
            guard !Task.isCancelled else { return }
            search = .failed(HistoryText.message(for: error))
            searchLeavesOut = false
        }
    }

    /// One group for each recording, in the order of the hits.
    static func groups(_ hits: [SearchHit], rows: [HistoryRow]) -> [SearchGroup] {
        let known = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var groups: [SearchGroup] = []
        var places: [RecordingID: Int] = [:]
        for hit in hits {
            // Deleted while the search ran.
            guard let row = known[hit.recordingID] else { continue }
            let place = places[hit.recordingID] ?? groups.count
            if place == groups.count {
                places[hit.recordingID] = place
                groups.append(SearchGroup(row: row, titleMatches: false, lines: []))
            }
            if hit.position == nil { groups[place].titleMatches = true } else { groups[place].lines.append(hit) }
        }
        return groups
    }
}
