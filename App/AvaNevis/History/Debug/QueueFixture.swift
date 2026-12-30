#if DEBUG
import AVCore
import AVModels

/// `-HistoryPreview` pages for the queue: a scripted order over the preview's own
/// recordings, and downloads from the scripted model store.
enum QueuePreview: String, CaseIterable {
    case queuerowone, queuerowseveral, queuerowdownloads, queuerowfailed, queuerowunreadable
    case queueone, queueunmeasured, queueseveral, queuewaits, queuepausing, queuepaused, queuefailed, queueonlyfailed
    case queuelowpower, queuelowpowerpaused, queuehot, queueempty, queuenotsaved, queueunreadable, queuesetaside

    var isPage: Bool { !rawValue.hasPrefix("queuerow") }

    var scene: ScriptedWorkQueue.Scene {
        switch self {
        case .queuerowone, .queueone: .one
        case .queuerowseveral, .queuerowdownloads, .queueseveral: .several
        case .queuerowfailed, .queuefailed: .failedBesideWork
        case .queueunmeasured: .unmeasured
        case .queuewaits: .waits
        case .queuepausing: .pausing
        case .queuepaused: .allPaused
        case .queueonlyfailed: .onlyFailed
        case .queuelowpower: .lowPower
        case .queuelowpowerpaused: .lowPowerPaused
        case .queuehot: .hot
        case .queueempty: .empty
        case .queuenotsaved: .notSaved
        case .queuerowunreadable, .queueunreadable: .unreadable
        case .queuesetaside: .setAside
        }
    }

    /// Two, of which one waits for Wi-Fi.
    var downloads: [ModelID: ModelSetupState] {
        switch self {
        case .queuerowdownloads, .queueseveral:
            [ModelCatalogue.parakeetV3: .downloading(receivedBytes: 265_000_000, totalBytes: 632_000_000, fraction: 0.42),
             ModelCatalogue.speakers: .waiting(.waitingForWiFi)]
        case .queuefailed:
            [ModelCatalogue.speakers: .failed(code: "DOWNLOAD_FAILED", message: "The download did not finish.")]
        default: [:]
        }
    }

    /// The scene, with its jobs put on recordings that are in the preview's library.
    func show(on queue: ScriptedWorkQueue, of library: any RecordingLibrary) async {
        var snapshot = scene.snapshot
        if scene == .notSaved { await queue.setError(.notSaved) }
        let recordings = (try? await library.recordings()) ?? []
        guard !recordings.isEmpty else { return await queue.show(snapshot) }
        for index in snapshot.jobs.indices { snapshot.jobs[index].recordingID = recordings[index % recordings.count].id }
        await queue.show(snapshot)
    }
}
#endif
