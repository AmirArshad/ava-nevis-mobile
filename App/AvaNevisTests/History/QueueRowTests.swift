import AVCore
import AVModels
import Foundation
import Observation
import Synchronization
import Testing
@testable import AvaNevis

private typealias Scene = ScriptedWorkQueue.Scene

/// A model as the app's catalogue would list it.
func queueModel(_ name: String) -> ModelDescriptor {
    ModelDescriptor(id: ModelID(rawValue: name), name: name, purpose: "", kind: .pinnedDownload, downloadSize: 200_000_000,
                    source: nil, revision: nil, license: nil, attribution: nil)
}

@MainActor
func queueModelDouble(
    _ snapshot: WorkSnapshot = WorkSnapshot(), work: ScriptedWorkQueue? = nil, library: LibraryDouble = LibraryDouble()
) -> QueueModel {
    let model = QueueModel(work: work ?? ScriptedWorkQueue(snapshot), models: ScriptedModelStore(), library: library, device: "iPhone")
    model.apply(snapshot)
    return model
}

private let halfway = ModelSetupState.downloading(receivedBytes: 84_000_000, totalBytes: 200_000_000, fraction: 0.42)

@MainActor @Suite struct QueueRowTests {
    private func line(_ scene: Scene, downloads: [ModelSetupState] = []) -> QueueRowLine? {
        let model = queueModelDouble(scene.snapshot)
        for (index, state) in downloads.enumerated() { model.apply(state, of: queueModel("Model \(index)")) }
        return model.row
    }

    @Test func nothingUnfinishedHasNoRow() {
        #expect(line(.empty) == nil)
        #expect(line(.onlyFailed) == nil, "a failure alone does not keep it")
        #expect(line(.empty, downloads: [.ready, .notInstalled, .failed(code: "X", message: "No.")]) == nil)
    }

    @Test func oneJobSaysWhatRunsAndHasABarOnlyWhenItCanBeMeasured() {
        #expect(line(.one) == QueueRowLine(text: "Transcribing · 42%", bar: .init(fraction: 0.42)))
        #expect(line(.unmeasured) == QueueRowLine(text: "Finding speakers", bar: .init(fraction: nil)))
    }

    @Test func aStageKeepsThePlaceOfTheBar() {
        var job = ScriptedWorkQueue.Scene.running
        job.state = .preparing
        #expect(queueModelDouble(WorkSnapshot(jobs: [job])).row == QueueRowLine(text: "Loading model · slower the first time", bar: .init(fraction: nil)))
        job.state = .saving
        #expect(queueModelDouble(WorkSnapshot(jobs: [job])).row?.text == "Saving")
    }

    @Test func recordingsInDifferentPlacesAreOnlyCounted() {
        #expect(line(.several) == QueueRowLine(text: "4 recordings"))
        #expect(line(.pausing)?.text == "4 recordings")
    }

    @Test func downloadsStandBesideTheJobsOrAlone() {
        #expect(line(.several, downloads: [halfway]) == QueueRowLine(text: "4 recordings"))
        #expect(line(.empty, downloads: [halfway]) == QueueRowLine(text: "Downloading · 42%"))
        #expect(line(.empty, downloads: [.waiting(.waitingForWiFi)])?.text == "Waiting for Wi-Fi")
        #expect(line(.empty, downloads: [.verifying])?.text == "Checking download…")
        #expect(line(.empty, downloads: [halfway, .verifying])?.text == String(localized: "\(2) downloads"))
        #expect(line(.one, downloads: [halfway])?.bar == nil, "one bar is for one job alone")
    }

    @Test func everythingPausedByHandSaysSoOnce() {
        #expect(line(.allPaused)?.text == "Paused")
    }

    @Test func aWaitThatHoldsTheNextJobIsNamed() {
        func held(_ wait: WorkWait) -> String? {
            queueModelDouble(WorkSnapshot(jobs: [ScriptedWorkQueue.Scene.job(1, .summary, .waiting(wait))])).row?.text
        }
        #expect(held(.recording) == "Waiting for the recording to finish")
        #expect(held(.needsModel(nil)) == "Setup needed")
        #expect(QueueWording.button(.setUpModel) == "Set up", "the button below says it in other words")
        #expect(held(.turn) == "Waiting")
        let mixed = WorkSnapshot(jobs: [
            ScriptedWorkQueue.Scene.job(1, .summary, .waiting(.needsModel(nil))),
            ScriptedWorkQueue.Scene.job(2, .summary, .waiting(.turn)),
        ])
        #expect(queueModelDouble(mixed).row?.text == "2 recordings")
        let waiting = WorkSnapshot(jobs: [Scene.job(1, .transcription, .waiting(.turn))])
        #expect(queueModelDouble(waiting).row?.text == "Waiting for other work", "the words under the recording")
        #expect(line(.hot)?.text == "Paused until this iPhone cools down")
        #expect(line(.lowPowerPaused)?.text == "Paused in Low Power Mode")
    }

    @Test func aFailureBesideWorkIsSaidFirst() {
        #expect(line(.failedBesideWork) == QueueRowLine(text: "1 failed · 2 remaining", hasFailure: true))
        #expect(line(.one, downloads: [.failed(code: "X", message: "No.")])?.text == "1 failed · 1 remaining")
    }

    @Test func checkingInstalledFilesIsNotADownload() {
        let model = queueModelDouble()
        let descriptor = queueModel("Model")
        model.apply(.ready, of: descriptor)
        model.apply(.verifying, of: descriptor)
        #expect(model.row == nil)
        model.apply(.failed(code: "MODEL_VERIFICATION_FAILED", message: "A file is damaged."), of: descriptor)
        #expect(model.downloads.isEmpty)
        model.apply(halfway, of: descriptor)
        #expect(model.downloads.count == 1)
    }

    @Test(arguments: [true, false]) func aCheckThatBeganBeforeThePageOpenedIsNotADownload(isCheck: Bool) async {
        let models = ScriptedModelStore(.verifying)
        await models.setChecksInstalled(isCheck)
        let model = QueueModel(work: ScriptedWorkQueue(), models: models, library: LibraryDouble(), device: "iPhone")
        let task = Task { await model.run() }
        defer { task.cancel() }
        #expect(await eventually { model.isLoaded })
        #expect(model.downloads.isEmpty == isCheck)
    }

    /// Whether whoever drew the row from `model` has to draw it again after `change`.
    private func redraws(_ model: QueueModel, after change: () -> Void) -> Bool {
        let changed = Mutex(false)
        withObservationTracking { _ = model.row } onChange: { changed.withLock { $0 = true } }
        change()
        return changed.withLock { $0 }
    }

    private func running(_ fraction: Double) -> WorkSnapshot {
        var job = Scene.running
        job.state = .running(fraction: fraction)
        return WorkSnapshot(jobs: [job])
    }

    private func downloading(_ fraction: Double) -> ModelSetupState {
        .downloading(receivedBytes: Int64(fraction * 200_000_000), totalBytes: 200_000_000, fraction: fraction)
    }

    @Test func aTickThatChangesNoShownWordLeavesTheRowAlone() {
        let model = queueModelDouble(running(0.421))
        #expect(!redraws(model) { model.apply(running(0.422)) })
        #expect(redraws(model) { model.apply(running(0.43)) })
        #expect(model.row == QueueRowLine(text: "Transcribing · 43%", bar: .init(fraction: 0.43)))

        let download = queueModelDouble()
        let descriptor = queueModel("Model")
        download.apply(downloading(0.421), of: descriptor)
        #expect(!redraws(download) { download.apply(downloading(0.422), of: descriptor) })
        #expect(redraws(download) { download.apply(downloading(0.43), of: descriptor) })

        // Beside a job the download is only counted.
        download.apply(running(0.1))
        #expect(!redraws(download) { download.apply(downloading(0.9), of: descriptor) })
    }

    @Test func everyChangeOfStateChangesTheRow() {
        let model = queueModelDouble()
        let descriptor = queueModel("Model")
        #expect(redraws(model) { model.apply(downloading(0.5), of: descriptor) })
        #expect(redraws(model) { model.apply(.verifying, of: descriptor) })
        #expect(model.row?.text == "Checking download…")
        #expect(redraws(model) { model.apply(.ready, of: descriptor) })
        #expect(model.row == nil)

        #expect(redraws(model) { model.apply(running(0.5)) })
        var job = Scene.running
        job.state = .saving
        #expect(redraws(model) { model.apply(WorkSnapshot(jobs: [job])) })
        job.state = .failed(WorkFailure(code: "X", message: "No.", remedy: .retry))
        #expect(redraws(model) { model.apply(WorkSnapshot(jobs: [job])) })
        #expect(model.row == nil, "a failure alone does not keep it")
        model.apply(running(0.5))
        #expect(redraws(model) { model.apply(WorkSnapshot()) })
        #expect(model.row == nil)
    }

    @Test func aChangeInTheLibraryReadsOnlyTheNameThatChanged() async {
        let first = RecordingID("a"), second = RecordingID("b"), other = RecordingID("c")
        var jobs = [Scene.job(1, .transcription, .waiting(.turn)), Scene.job(2, .summary, .waiting(.turn))]
        jobs[0].recordingID = first
        jobs[1].recordingID = second
        let work = ScriptedWorkQueue(WorkSnapshot(jobs: jobs))
        let library = LibraryDouble([sample("a", title: "Garden"), sample("b", title: "Kitchen"), sample("c", title: "Old")])
        let model = QueueModel(work: work, models: ScriptedModelStore(), library: library, device: "iPhone")
        let task = Task { await model.run() }
        defer { task.cancel() }
        #expect(await eventually { model.isLoaded })
        func reads(_ id: RecordingID) async -> Int { await library.readOne.count { $0 == id } }
        #expect(await reads(first) == 1)

        await library.set(items: [sample("a", title: "Yard"), sample("b", title: "Kitchen"), sample("c", title: "Old")])
        await library.send(.recentlyDeletedChanged)
        await library.send(.deleted(other))
        await library.send(.updated(other))
        await library.send(.updated(first))
        #expect(await eventually { model.names[first] == "Yard" })
        #expect(await reads(first) == 2)
        #expect(await reads(second) == 1)
        #expect(await reads(other) == 0)

        await library.send(.reloaded)
        #expect(await eventually { await reads(second) == 2 })

        // A recording renamed while it had no job has its new name when a job comes back.
        await work.show(WorkSnapshot(jobs: [jobs[0]]))
        #expect(await eventually { model.snapshot.jobs.count == 1 })
        await library.set(items: [sample("a", title: "Yard"), sample("b", title: "Attic")])
        await library.send(.updated(second))
        #expect(await eventually { model.names[second] == nil })
        await work.show(WorkSnapshot(jobs: jobs))
        #expect(await eventually { model.names[second] == "Attic" })
    }

    /// Told beside the queue: nothing in the order of the work changes when a download moves on.
    @Test func theRowFollowsTheDownloadThatItsJobWaitsFor() async {
        var job = Scene.job(1, .transcription, .waiting(.turn))
        job.recordingID = RecordingID("a")
        let request = TranscriptionRequest(engine: .parakeetV3)
        let library = LibraryDouble([sample("a", request: request)])
        let store = ScriptedModelStore(separate: [:])
        let work = ScriptedWorkQueue(WorkSnapshot(jobs: [job]))
        let services = AppServices(
            recorder: RecorderDouble(), library: library, transcription: TranscriptionDouble(), models: store,
            audioDecoder: NoAudioDecoder(), directories: .temporary(), work: work
        )
        let texts = TextSetup(services: services, preferences: AppPreferences(defaults: UserDefaults(suiteName: "queue-\(UUID().uuidString)")!),
                              speech: nil)
        // A catalogue without models, so that the row hears of the download from the texts alone.
        let model = QueueModel(work: work, models: UnusedModels(), library: library, device: "iPhone")
        model.textSetup = texts
        let following = Task { await texts.follow() }
        let running = Task { await model.run() }
        defer {
            following.cancel()
            running.cancel()
        }
        func says() -> String? { texts.download(for: request)?.line(device: "iPhone") }
        #expect(await eventually { says() != nil && model.row?.text == says() })
        let before = says()
        await store.set(.downloading(receivedBytes: 84_000_000, totalBytes: 200_000_000, fraction: 0.42), of: ModelCatalogue.parakeetV3)
        #expect(await eventually { says() != before && model.row?.text == says() })
    }

    /// Only an unfinished transcription waits for a download. What is known of a job that ended
    /// stays for when it comes back, and nothing is followed for it.
    @Test func noDownloadIsFollowedForAJobThatHasEnded() async {
        let first = RecordingID("a"), second = RecordingID("b"), third = RecordingID("c")
        let parakeet = TranscriptionRequest(engine: .parakeetV3)
        let apple = TranscriptionRequest(engine: .appleSpeech, language: "en")
        let german = TranscriptionRequest(engine: .parakeetV3, language: "de")
        var jobs = [
            Scene.job(1, .transcription, .waiting(.turn)), Scene.job(2, .transcription, .waiting(.turn)), Scene.job(3, .summary, .waiting(.turn)),
        ]
        for (index, id) in [first, second, third].enumerated() { jobs[index].recordingID = id }
        let work = ScriptedWorkQueue(WorkSnapshot(jobs: jobs))
        let library = LibraryDouble([sample("a", request: parakeet), sample("b", request: apple), sample("c", request: german)])
        let model = QueueModel(work: work, models: ScriptedModelStore(), library: library, device: "iPhone")
        let task = Task { await model.run() }
        defer { task.cancel() }
        #expect(await eventually { model.isLoaded })
        #expect(model.awaited == [parakeet, apple], "a summary waits for no speech download")

        jobs[1].state = .failed(WorkFailure(code: "X", message: "No.", remedy: .retry))
        await work.show(WorkSnapshot(jobs: jobs))
        #expect(await eventually { model.awaited == [parakeet] })
        await work.show(WorkSnapshot())
        #expect(await eventually { model.awaited.isEmpty })

        jobs[1].state = .waiting(.turn)
        await work.show(WorkSnapshot(jobs: [jobs[1]]))
        #expect(await eventually { model.awaited == [apple] })
    }

    @Test func itFollowsTheOrderTheModelsAndTheNames() async {
        let work = ScriptedWorkQueue(.one)
        let library = LibraryDouble([sample("20261230_120001", title: "Garden")])
        let models = ScriptedModelStore()
        let model = QueueModel(work: work, models: models, library: library, device: "iPhone")
        let task = Task { await model.run() }
        defer { task.cancel() }
        #expect(await eventually { model.isLoaded })
        #expect(model.names[RecordingID("20261230_120001")] == "Garden")
        await models.set(halfway)
        #expect(await eventually { model.downloads.count >= 1 })
        await work.show(WorkSnapshot())
        #expect(await eventually { model.unfinished.isEmpty })
    }
}
