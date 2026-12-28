import AVCore
import Foundation

/// The older transcripts of one recording, and the one that is open. Holds the
/// question on screen and carries out the answer.
@MainActor
@Observable
final class OlderTranscriptsModel {
    enum Phase: Hashable { case loading, ready, failed(String) }

    enum Question: Hashable {
        case delete(TranscriptVersion)
        case problem(title: String, message: String)
    }

    let id: RecordingID
    private(set) var phase = Phase.loading
    /// Most recently kept first, as the library gives them.
    private(set) var versions: [TranscriptVersion] = []
    /// The transcript that is open. Closes by itself when it is deleted.
    var path: [TranscriptVersionID]
    var question: Question?
    /// Goes up with every copied transcript.
    private(set) var copies = 0
    @ObservationIgnored var copier = TextCopier()

    @ObservationIgnored private let library: any RecordingLibrary

    init(id: RecordingID, library: any RecordingLibrary, path: [TranscriptVersionID] = []) {
        self.id = id
        self.library = library
        self.path = path
    }

    /// Loads the list and follows the library until the task is cancelled.
    func run() async {
        // Subscribed before the first read, so that nothing falls in between. The first
        // value only says to read everything.
        let changes = await library.changes().dropFirst()
        await load()
        for await change in changes {
            switch change {
            case .updated(id), .deleted(id), .reloaded: await load()
            default: break
            }
        }
    }

    func load() async {
        do {
            let loaded = try await library.transcriptVersions(for: id)
            if versions != loaded { versions = loaded }
            phase = .ready
            let open = path.filter { id in loaded.contains { $0.id == id && $0.isReadable } }
            if path != open { path = open }
        } catch {
            versions = []
            path = []
            phase = .failed(HistoryText.message(for: error))
        }
    }

    func version(_ id: TranscriptVersionID) -> TranscriptVersion? { versions.first { $0.id == id } }

    func transcript(_ version: TranscriptVersionID) async throws -> Transcript {
        try await library.transcript(for: id, version: version)
    }

    func copy(_ version: TranscriptVersion) async {
        do {
            try await copier.copy(saying: String(localized: "Transcript copied")) {
                try await library.plainTranscript(id, version: version.id)
            }
            copies += 1
        } catch {
            question = .problem(title: String(localized: "The transcript was not copied"), message: HistoryText.message(for: error))
        }
    }

    /// The user has confirmed.
    func delete(_ version: TranscriptVersion) async {
        do {
            try await library.deleteTranscriptVersion(version.id, for: id)
            await load()
        } catch {
            await load()
            // Gone all the same, which is what was asked for.
            if phase == .ready, self.version(version.id) == nil { return }
            question = .problem(title: String(localized: "The older transcript was not deleted"), message: HistoryText.message(for: error))
        }
    }
}
