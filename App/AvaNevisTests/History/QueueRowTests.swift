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
        #expect(held(.needsModel(nil)) == "Set up model")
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
