import AVCore
import Foundation
import Testing
@testable import AvaNevis

private typealias Scene = ScriptedWorkQueue.Scene

private func job(
    _ kind: WorkKind = .transcription, _ state: WorkState, canPause: Bool = true, pauseLosesProgress: Bool = false,
    saved: Double? = nil, number: Int = 1
) -> WorkJob {
    ScriptedWorkQueue.Scene.job(number, kind, state, canPause: canPause, pauseLosesProgress: pauseLosesProgress, savedFraction: saved)
}

@MainActor private final class Heard { var words: [String] = [] }

@MainActor @Suite struct QueuePageTests {
    private func page(_ jobs: [WorkJob], work: ScriptedWorkQueue? = nil, heard: Heard? = nil) -> (QueueModel, ScriptedWorkQueue) {
        let snapshot = WorkSnapshot(jobs: jobs)
        let work = work ?? ScriptedWorkQueue(snapshot)
        let model = QueueModel(work: work, models: ScriptedModelStore(), library: LibraryDouble(), device: "iPhone",
                               announce: { heard?.words.append($0) })
        model.apply(snapshot)
        return (model, work)
    }

    private func item(_ job: WorkJob) -> QueueItem { .job(job) }

    @Test func theSectionsKeepTheOrderOfExecution() {
        let model = queueModelDouble(Scene.failedBesideWork.snapshot)
        #expect(model.attention.count == 1)
        #expect(model.inProgress.map(\.id) == [.job(Scene.running.id)])
        #expect(model.waiting.map(\.id) == [.job(Scene.waiting[0].id)])
        #expect(queueModelDouble(Scene.several.snapshot).waiting.map(\.id) == Scene.waiting.map { .job($0.id) })
        #expect(!model.isEmpty && queueModelDouble().isEmpty)
    }

    @Test func aDownloadThatFailedAsksForAttention() {
        let model = queueModelDouble()
        model.apply(.failed(code: "X", message: "No."), of: queueModel("Voices"))
        model.apply(.waiting(.waitingForWiFi), of: queueModel("Words"))
        #expect(model.attention.map(\.id) == [.download(ModelID(rawValue: "Voices"))])
        #expect(model.downloading.map(\.id) == [.download(ModelID(rawValue: "Words"))])
        #expect(model.actions(for: model.attention[0]) == [.setUpModel, .dismiss])
        #expect(model.actions(for: model.downloading[0]) == [.cancel])
    }

    @Test func theButtonsFollowTheJob() {
        let (model, _) = page([])
        #expect(model.actions(for: item(job(.transcription, .running(fraction: 0.2)))) == [.pause, .cancel])
        #expect(model.actions(for: item(job(.transcription, .waiting(.paused), canPause: false))) == [.resume, .cancel])
        var pausing = job(.transcription, .running(fraction: 0.2))
        pausing.isPausing = true
        #expect(model.actions(for: item(pausing)) == [.cancel])
        var waiting = job(.summary, .waiting(.turn))
        waiting.canDoNext = true
        #expect(model.actions(for: item(waiting)) == [.pause, .doNext, .cancel])
        #expect(model.actions(for: item(job(.summary, .saving, canPause: false))) == [])
        #expect(model.actions(for: item(Scene.failed)) == [.retry, .dismiss])
    }

    @Test func savedWorkThatCouldNotBeReadIsNeverCalledEmpty() async {
        var snapshot = WorkSnapshot(isUnreadable: true)
        #expect(!queueModelDouble(snapshot).isEmpty)
        #expect(queueModelDouble(snapshot).row == QueueRowLine(text: "The list of tasks could not be read. Nothing was deleted.", hasFailure: true))
        snapshot = WorkSnapshot(hasSetAside: true)
        #expect(!queueModelDouble(snapshot).isEmpty)
        #expect(queueModelDouble(snapshot).row?.text == "A saved task could not be read and was set aside.")
        let (model, work) = page([])
        await model.setAsideWasSeen()
        #expect(await work.commands == [.setAsideWasSeen])
    }

    @Test func aJobWithoutItsModelLeadsToTheSetup() {
        let (model, _) = page([])
        #expect(model.actions(for: item(job(.summary, .waiting(.needsModel(nil))))) == [.setUpModel, .pause, .cancel])
    }

    /// Its model is on its way, so there is nothing to set up.
    @Test func speakersThatFollowADownloadOnlyWait() {
        let model = queueModelDouble(Scene.afterDownload.snapshot)
        let waiting = Scene.afterDownload.snapshot.jobs[0]
        #expect(model.actions(for: item(waiting)) == [.setUpModel, .pause, .cancel])
        let nemotron = ModelDescriptor(
            id: SpeakerModels.recommended, name: "", purpose: "", kind: .pinnedDownload, downloadSize: nil, source: nil, revision: nil, license: nil, attribution: nil
        )
        model.apply(.waiting(.waitingForWiFi), of: nemotron)
        #expect(model.actions(for: item(waiting)) == [.pause, .cancel])
        #expect(model.status(of: waiting) == "Waiting for download" && model.row?.text == "Waiting for download")
        model.apply(.failed(code: "X", message: "No."), of: nemotron)
        #expect(model.actions(for: item(waiting)) == [.setUpModel, .pause, .cancel])
    }

    @Test func aReasonThatTheCardGivesIsNotRepeatedInEachRow() {
        let hot = job(.transcription, .waiting(.tooHot)), other = job(.summary, .waiting(.needs(.speakers)), number: 2)
        let (model, _) = page([hot, other])
        #expect(model.condition == .tooHot)
        #expect(model.status(of: hot) == "Waiting")
        #expect(model.status(of: other) == "Waiting for speaker labels")
    }

    @Test func aCancelThatThrowsNothingAwayIsNotAsked() async {
        let waiting = job(.transcription, .waiting(.turn))
        let speakers = job(.speakers, .waiting(.paused), number: 2)
        let (model, work) = page([waiting, speakers])
        await model.choose(.cancel, on: item(waiting))
        await model.choose(.cancel, on: item(speakers))
        #expect(model.question == nil)
        #expect(await work.commands == [.cancel(waiting.id), .cancel(speakers.id)])
    }

    @Test(arguments: [
        (job(.transcription, .running(fraction: 0.45), saved: 0.4), "Cancel transcription?", "The 40% transcribed so far will be lost."),
        (job(.transcription, .waiting(.paused), saved: 0.4), "Cancel transcription?", "The 40% transcribed so far will be lost."),
        (job(.transcription, .waiting(.paused), saved: 0.003), "Cancel transcription?", "The work done so far will be lost."),
        (job(.summary, .waiting(.turn), saved: 0.5), "Cancel summary?", "The 50% of the summary made so far will be lost."),
        (job(.summary, .running(fraction: nil)), "Cancel summary?", "The work done so far will be lost."),
        (job(.speakers, .running(fraction: nil)), "Cancel finding speakers?", "All progress finding speakers will be lost."),
    ])
    func aCancelSaysExactlyWhatIsLost(job: WorkJob, title: String, message: String) async {
        let (model, work) = page([job])
        await model.choose(.cancel, on: item(job))
        #expect(await work.commands == [], "not before the answer")
        let ask = model.question.flatMap(model.ask)
        #expect(ask?.title == title)
        #expect(ask?.message == message)
        #expect(ask?.keep == "Don’t cancel")
        if let question = model.question { await model.confirm(question) }
        #expect(await work.commands == [.cancel(job.id)])
        #expect(model.question == nil)
    }

    @Test func aPauseOfSpeakersSaysFirstThatItLosesProgress() async {
        let speakers = job(.speakers, .running(fraction: nil), pauseLosesProgress: true)
        let (model, work) = page([speakers])
        await model.choose(.pause, on: item(speakers))
        #expect(await work.commands == [])
        #expect(model.question.flatMap(model.ask)?.title == "Pause finding speakers?")
        if let question = model.question { await model.confirm(question) }
        #expect(await work.commands == [.pause(speakers.id)])

        let (other, commands) = page([job(.speakers, .waiting(.turn), pauseLosesProgress: true)])
        await other.choose(.pause, on: other.waiting[0])
        #expect(other.question == nil, "nothing is under way, so nothing is lost")
        #expect(await commands.commands.count == 1)
    }

    @Test func aQuestionGoesWithItsJob() async {
        let running = job(.transcription, .running(fraction: 0.5), saved: 0.4)
        let (model, _) = page([running])
        await model.choose(.cancel, on: item(running))
        model.apply(WorkSnapshot())
        #expect(model.question == nil)
    }

    @Test func aDownloadCancelSaysThatTheFilesAreKept() async {
        let model = queueModelDouble()
        model.apply(.downloading(receivedBytes: 1, totalBytes: 2, fraction: 0.5), of: queueModel("Words"))
        await model.choose(.cancel, on: model.downloading[0])
        let ask = model.question.flatMap(model.ask)
        #expect(ask?.message == "Files downloaded so far are kept.")
        #expect(ask?.keep == "Keep downloading")
        #expect(ask?.isDestructive == false)
    }

    @Test func aChangeThatCannotBeSavedIsSaid() async {
        let running = Scene.running
        let work = ScriptedWorkQueue(WorkSnapshot(jobs: [running]), error: .notSaved)
        let (model, _) = page([running], work: work)
        await model.choose(.pause, on: item(running))
        #expect(model.showsNotSaved)

        let gone = ScriptedWorkQueue(WorkSnapshot(jobs: [running]), error: .notThere)
        let (other, _) = page([running], work: gone)
        await other.choose(.pause, on: item(running))
        #expect(!other.showsNotSaved)
    }

    @Test func aMoveIsAnnouncedOnceAndOnlyWhenItWasMade() async {
        var waiting = job(.summary, .waiting(.turn))
        waiting.canDoNext = true
        let heard = Heard()
        let (model, _) = page([waiting], heard: heard)
        await model.choose(.doNext, on: item(waiting))
        model.apply(WorkSnapshot(jobs: [waiting]))
        #expect(heard.words == ["Runs next: Summary, Recording"])

        let (failing, _) = page([waiting], work: ScriptedWorkQueue(WorkSnapshot(jobs: [waiting]), error: .notSaved), heard: heard)
        await failing.choose(.doNext, on: item(waiting))
        #expect(heard.words.count == 1)
    }

    @Test func onlyAPauseByHandMakesAPausedQueue() {
        #expect(queueModelDouble(Scene.allPaused.snapshot).isQueuePaused)
        #expect(!queueModelDouble(Scene.hot.snapshot).isQueuePaused)
        #expect(!queueModelDouble(Scene.onlyFailed.snapshot).isQueuePaused)
    }

    @Test func heatWinsAndLowPowerIsOfferedOnlyWhereWorkWouldGoOn() {
        #expect(queueModelDouble(Scene.hot.snapshot).condition == .tooHot)
        #expect(queueModelDouble(Scene.lowPowerPaused.snapshot).condition == .pausedInLowPower)
        #expect(queueModelDouble(Scene.lowPower.snapshot).condition == .lowPowerAhead)
        var allowed = Scene.lowPower.snapshot
        allowed.allowsLowPower = true
        #expect(queueModelDouble(allowed).condition == nil)
        var stays = Scene.lowPower.snapshot
        for index in stays.jobs.indices { stays.jobs[index].runsAfterLeaving = false }
        #expect(queueModelDouble(stays).condition == nil, "it pauses on leaving anyway")
        var hot = Scene.lowPower.snapshot
        hot.jobs.append(ScriptedWorkQueue.Scene.job(8, .summary, .waiting(.tooHot)))
        #expect(queueModelDouble(hot).condition == .tooHot)
    }

    @Test func aWaitIsSaidInWordsAndNothingIsSaidToRun() {
        let model = queueModelDouble()
        let spoken = Scene.everyWait.map { model.status(of: job(.summary, .waiting($0))) }
        #expect(!spoken.contains("Making summary"))
        #expect(spoken.allSatisfy { !$0.isEmpty })
        var next = job(.summary, .waiting(.turn))
        next.isNext = true
        #expect(model.status(of: next) == "Waiting · Next")
        #expect(model.status(of: job(.summary, .waiting(.needs(.speakers)))) == "Waiting for speaker labels")
    }

    @Test func aDownloadSaysItsBytes() {
        let size = { (bytes: Int64) in bytes.formatted(.byteCount(style: .file)) }
        let text = QueueWording.progress(.downloading(receivedBytes: 84_000_000, totalBytes: 200_000_000, fraction: 0.42))
        #expect(text == "Downloading · 42% · \(size(84_000_000)) of \(size(200_000_000))")
    }
}
