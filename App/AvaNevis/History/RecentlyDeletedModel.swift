import AVCore
import Foundation

/// Recently Deleted: what the library keeps there, and the three things the user
/// can do with it. Holds the question on screen and carries out the answer.
@MainActor
@Observable
final class RecentlyDeletedModel {
    enum Phase: Hashable { case loading, ready, failed(String) }

    enum Question: Hashable {
        case deleteNow(DeletedRecording)
        /// With the number the question names.
        case deleteAll(Int)
        case problem(title: String, message: String)
    }

    private(set) var phase = Phase.loading
    /// Most recently deleted first, as the library gives them.
    private(set) var entries: [DeletedRecording] = []
    /// What all entries together use.
    private(set) var byteCount: Int64 = 0
    /// When the list was read. The days left are counted from here.
    private(set) var readAt: Date
    var question: Question?

    /// Entries being restored or deleted: a second tap does nothing.
    @ObservationIgnored private var busy: Set<DeletedRecordingID> = []
    @ObservationIgnored private let library: any RecordingLibrary
    @ObservationIgnored private let transcription: any TranscriptionService
    @ObservationIgnored private let now: () -> Date

    init(library: any RecordingLibrary, transcription: any TranscriptionService, now: @escaping () -> Date = { .now }) {
        self.library = library
        self.transcription = transcription
        self.now = now
        readAt = now()
    }

    /// Loads the list and follows the library until the task is cancelled.
    func run() async {
        // Subscribed before the first read, so that nothing falls in between.
        let changes = await library.changes()
        await load()
        for await change in changes {
            switch change {
            case .recentlyDeletedChanged, .reloaded: await load()
            case .added, .updated, .deleted: break
            }
        }
    }

    func load() async {
        do {
            let loaded = try await library.recentlyDeleted()
            // The library's own figure, so that Settings says the same.
            let size = try? await library.recentlyDeletedByteCount()
            entries = loaded
            byteCount = size ?? loaded.reduce(0) { $0 + $1.byteCount }
            readAt = now()
            phase = .ready
        } catch {
            phase = .failed(HistoryText.message(for: error))
        }
    }

    func timeLeft(_ entry: DeletedRecording) -> String { HistoryText.timeLeft(for: entry, now: readAt) }

    // MARK: - Actions

    func restore(_ entry: DeletedRecording) async {
        guard busy.insert(entry.id).inserted else { return }
        do {
            try await library.restore(entry.id)
        } catch {
            busy.remove(entry.id)
            report(String(localized: "The recording was not restored"), error)
            return await load()
        }
        busy.remove(entry.id)
        await load()
        // What was waiting to be transcribed waits again.
        await transcription.resumePending()
    }

    /// Asks with the number as it is now: another window can have changed it.
    func askDeleteAll() async {
        await load()
        guard phase == .ready, !entries.isEmpty else { return }
        question = .deleteAll(entries.count)
    }

    /// The user has confirmed.
    func deleteNow(_ entry: DeletedRecording) async {
        guard busy.insert(entry.id).inserted else { return }
        defer { busy.remove(entry.id) }
        do {
            try await library.deletePermanently(entry.id)
        } catch LibraryError.notInRecentlyDeleted {
            // Already gone. The list shows what is true.
        } catch {
            report(String(localized: "The recording was not deleted"), error)
        }
        await load()
    }

    /// The user has confirmed.
    func deleteAll() async {
        do {
            try await library.deleteAllRecentlyDeleted()
        } catch {
            report(String(localized: "Some recordings were not deleted"), error)
        }
        await load()
    }

    private func report(_ title: String, _ error: any Error) {
        question = .problem(title: title, message: HistoryText.message(for: error))
    }
}
