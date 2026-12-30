#if DEBUG
import AVCore
import AVModels

/// `-HistoryPreview` pages for the queue: a scripted order over the preview's own
/// recordings, and downloads from the scripted model store.
enum QueuePreview: String, CaseIterable {
    case queuerowone, queuerowseveral, queuerowdownloads, queuerowfailed

    var scene: ScriptedWorkQueue.Scene {
        switch self {
        case .queuerowone: .one
        case .queuerowseveral, .queuerowdownloads: .several
        case .queuerowfailed: .failedBesideWork
        }
    }

    /// Two, of which one waits for Wi-Fi.
    var downloads: [ModelID: ModelSetupState] {
        switch self {
        case .queuerowdownloads:
            [ModelCatalogue.parakeetV3: .downloading(receivedBytes: 265_000_000, totalBytes: 632_000_000, fraction: 0.42),
             ModelCatalogue.speakers: .waiting(.waitingForWiFi)]
        default: [:]
        }
    }

    /// The scene, with its jobs put on recordings that are in the preview's library.
    func show(on queue: ScriptedWorkQueue, of library: any RecordingLibrary) async {
        var snapshot = scene.snapshot
        let recordings = (try? await library.recordings()) ?? []
        guard !recordings.isEmpty else { return await queue.show(snapshot) }
        for index in snapshot.jobs.indices { snapshot.jobs[index].recordingID = recordings[index % recordings.count].id }
        await queue.show(snapshot)
    }
}
#endif
