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
        /// Exactly the entries whose number the question names.
        case deleteAll([DeletedRecordingID])
        case problem(title: String, message: String)
    }

    private(set) var phase = Phase.loading
    /// Most recently deleted first, as the library gives them.
    private(set) var entries: [DeletedRecording] = []
    /// Kept, but not in `entries`, because they cannot be read right now.
    private(set) var unreadableCount = 0
    /// The same ones, for "Remove anyway".
    private(set) var unreadable: [UnreadableDeletedEntry] = []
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
            let unreadable = try await library.recentlyDeletedUnreadableCount()
            let unreadableEntries = try await library.unreadableRecentlyDeleted()
            // The library's own figure, so that Settings says the same.
            let size = try? await library.recentlyDeletedByteCount()
            entries = loaded
            unreadableCount = unreadable
            self.unreadable = unreadableEntries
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
        // Read now: the number on screen can be old. Unknown counts as none.
        let unreadable = (try? await library.recentlyDeletedUnreadableCount()) ?? 0
        do {
            try await library.restore(entry.id)
        } catch {
            busy.remove(entry.id)
            await load()
            // The list was changed, and only making sure of it failed: then it is restored.
            // One more that cannot be read may be this one. Those from before are not.
            guard case LibraryError.writeFailed = error, phase == .ready, unreadableCount <= unreadable,
                  !entries.contains(where: { $0.id == entry.id })
            else { return report(String(localized: "The recording was not restored"), error) }
            return await transcription.resumePending()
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
        question = .deleteAll(entries.map(\.id))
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

    /// The user has confirmed. What came in after the question stays.
    func deleteAll(_ ids: [DeletedRecordingID]) async {
        do {
            try await library.deletePermanently(ids)
        } catch {
            report(String(localized: "Some recordings were not deleted"), error)
        }
        await load()
    }

    private func report(_ title: String, _ error: any Error) {
        question = .problem(title: title, message: HistoryText.message(for: error))
    }
}
