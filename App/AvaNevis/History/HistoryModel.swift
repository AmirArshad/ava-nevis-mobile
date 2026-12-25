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
    private var recordings: [Recording] = []
    private var jobs: [RecordingID: TranscriptionJobState] = [:]
    /// How many recordings are in Recently Deleted, also those that cannot be read right
    /// now. `nil` when that could not be
    /// read; the way there is then shown without a number.
    private(set) var deletedCount: Int? = 0
    /// Counts what can change search results, for the view to search again.
    private(set) var revision = 0

    @ObservationIgnored private let library: any RecordingLibrary
    @ObservationIgnored private let transcription: any TranscriptionService

    init(library: any RecordingLibrary, transcription: any TranscriptionService) {
        self.library = library
        self.transcription = transcription
    }

    /// Newest first, as the library gives them.
    var rows: [HistoryRow] { recordings.map { HistoryRow(recording: $0, job: jobs[$0.id]) } }

    func contains(_ id: RecordingID) -> Bool { recordings.contains { $0.id == id } }

    /// Loads the list and follows both streams until the task is cancelled.
    func run() async {
        // Subscribed before the first read, so that nothing falls in between.
        let changes = await library.changes()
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
    ///   known. Only before updates are followed: they are newer than an answer.
    func reload(askingAgain: Bool = false) async {
        do {
            let loaded = try await library.recordings()
            if loaded.contains(where: { askingAgain || jobs[$0.id] == nil }) {
                let states = await transcription.jobStates()
                var known = jobs
                // An update that arrived while asking is newer than the answer.
                for recording in loaded where askingAgain || jobs[recording.id] == nil {
                    known[recording.id] = states[recording.id]
                }
                jobs = known
            }
            recordings = loaded
            let listed = Set(loaded.map(\.id))
            jobs = jobs.filter { listed.contains($0.key) }
            phase = .ready
        } catch {
            phase = .failed(HistoryText.message(for: error))
        }
        revision += 1
    }

    func apply(_ change: LibraryChange) async {
        switch change {
        case .added:
            // A new recording has its place by date; the library knows it.
            await reload()
        case .reloaded:
            await reload()
            await countDeleted()
        case .updated(let id):
            do {
                guard let recording = try await library.recording(id) else { return remove(id) }
                guard let index = recordings.firstIndex(where: { $0.id == id }) else { return await reload() }
                recordings[index] = recording
                revision += 1
            } catch {
                await reload()
            }
        case .deleted(let id): remove(id)
        case .recentlyDeletedChanged: await countDeleted()
        }
    }

    func apply(_ update: TranscriptionJobUpdate) {
        jobs[update.recordingID] = update.state
    }

    private func countDeleted() async {
        do {
            deletedCount = try await library.recentlyDeletedSummary().count
        } catch {
            deletedCount = nil
        }
    }

    private func remove(_ id: RecordingID) {
        recordings.removeAll { $0.id == id }
        jobs[id] = nil
        revision += 1
    }

    // MARK: - Search

    func search(_ query: String) async {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            search = .idle
            return
        }
        if search == .idle { search = .searching }
        do {
            let hits = try await library.search(query)
            guard !Task.isCancelled else { return }
            search = .found(Self.groups(hits, rows: rows))
        } catch {
            guard !Task.isCancelled else { return }
            search = .failed(HistoryText.message(for: error))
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
