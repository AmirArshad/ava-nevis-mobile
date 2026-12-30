import AVCore
import AVModels
import Foundation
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
        #expect(queueModelDouble(WorkSnapshot(jobs: [job])).row == QueueRowLine(text: "Loading model", bar: .init(fraction: nil)))
        job.state = .saving
        #expect(queueModelDouble(WorkSnapshot(jobs: [job])).row?.text == "Saving")
    }

    @Test func severalJobsCountTheOthersAndNeverAverage() {
        #expect(line(.several) == QueueRowLine(text: "Transcribing · 3 waiting"))
        #expect(line(.pausing)?.text == "Pausing · 3 waiting")
    }

    @Test func downloadsStandBesideTheJobsOrAlone() {
        #expect(line(.several, downloads: [halfway]) == QueueRowLine(text: "Transcribing · 3 waiting · " + String(localized: "\(1) downloads")))
        #expect(line(.empty, downloads: [halfway]) == QueueRowLine(text: "Downloading · 42%"))
        #expect(line(.empty, downloads: [.waiting(.waitingForWiFi)])?.text == "Waiting for Wi-Fi")
        #expect(line(.empty, downloads: [.verifying])?.text == "Verifying download")
        #expect(line(.empty, downloads: [halfway, .verifying])?.text == String(localized: "\(2) downloads"))
        #expect(line(.one, downloads: [halfway])?.bar == nil, "one bar is for one job alone")
    }

    @Test func everythingPausedByHandIsCounted() {
        #expect(line(.allPaused)?.text == "3 paused")
    }

    @Test func aWaitThatHoldsTheNextJobIsNamed() {
        func held(_ wait: WorkWait) -> String? {
            queueModelDouble(WorkSnapshot(jobs: [ScriptedWorkQueue.Scene.job(1, .summary, .waiting(wait))])).row?.text
        }
        #expect(held(.recording) == "Waiting for the recording to finish")
        #expect(held(.needsModel(nil)) == "Waiting for model setup")
        #expect(held(.turn) == "1 waiting")
        let mixed = WorkSnapshot(jobs: [
            ScriptedWorkQueue.Scene.job(1, .summary, .waiting(.needsModel(nil))),
            ScriptedWorkQueue.Scene.job(2, .summary, .waiting(.turn)),
        ])
        #expect(queueModelDouble(mixed).row?.text == "2 waiting")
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
