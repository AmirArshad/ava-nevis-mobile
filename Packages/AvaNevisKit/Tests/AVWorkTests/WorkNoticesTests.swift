import AVCore
import Foundation
import Testing
@testable import AVWork

/// What is said about model work and downloads once the app has been left.
@Suite struct WorkNoticesTests {
    private func job(
        _ number: Int, _ kind: WorkKind = .transcription, _ state: WorkState = .running(fraction: nil), carried: Bool = false
    ) -> WorkJob {
        WorkJob(
            id: WorkJobID(rawValue: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, UInt8(number)))),
            recordingID: RecordingID("r\(number)"), kind: kind, state: state, runsAfterLeaving: carried
        )
    }

    private func failure() -> WorkFailure { WorkFailure(code: "X", remedy: .retry) }

    private func ended(_ job: WorkJob, _ result: WorkEnding.Result = .done) -> WorkEnding { WorkEnding(job: job, result: result) }

    // MARK: A batch

    @Test(arguments: [
        (WorkKind.transcription, WorkKind.transcription), (.speakers, .speakers), (.summary, .summary),
    ])
    func oneResultIsNamedByItsKindAndRecording(_ kind: WorkKind, _ same: WorkKind) {
        var notices = WorkNotices()
        let only = job(1, kind)
        notices.saw(WorkSnapshot(jobs: [only]), isActive: false)
        notices.saw(ended(only), isActive: false)
        notices.saw(WorkSnapshot(), isActive: false)
        #expect(notices.look(isActive: false) == .post(.one(same, RecordingID("r1"))))
        #expect(notices.look(isActive: false) == nil)
    }

    @Test func nothingIsSaidUntilNothingCanGoOnByItself() {
        var notices = WorkNotices()
        let first = job(1), second = job(2, .summary, .waiting(.turn))
        notices.saw(WorkSnapshot(jobs: [first, second]), isActive: false)
        notices.saw(ended(first), isActive: false)
        notices.saw(WorkSnapshot(jobs: [second]), isActive: false)
        #expect(notices.look(isActive: false) == nil)
        notices.saw(ended(second), isActive: false)
        notices.saw(WorkSnapshot(), isActive: false)
        #expect(notices.look(isActive: false) == .post(.several(done: 2, failed: 0)))
    }

    /// The speakers that follow a transcript join the list before the transcript's job leaves it.
    @Test func automaticSpeakersBelongToTheBatchOfTheirTranscript() {
        var notices = WorkNotices()
        let text = job(1), speakers = job(2, .speakers, .waiting(.turn))
        notices.saw(WorkSnapshot(jobs: [text, speakers]), isActive: false)
        notices.saw(ended(text), isActive: false)
        notices.saw(WorkSnapshot(jobs: [speakers]), isActive: false)
        #expect(notices.look(isActive: false) == nil)
        notices.saw(ended(speakers), isActive: false)
        notices.saw(WorkSnapshot(), isActive: false)
        #expect(notices.look(isActive: false) == .post(.several(done: 2, failed: 0)))
    }

    /// The end of a job and the list without it can be heard in either order.
    @Test func theOrderOfTheNewsDoesNotMatter() {
        var notices = WorkNotices()
        let only = job(1)
        notices.saw(WorkSnapshot(jobs: [only]), isActive: false)
        notices.saw(WorkSnapshot(), isActive: false)
        notices.saw(ended(only), isActive: false)
        #expect(notices.look(isActive: false) == .post(.one(.transcription, only.recordingID)))
    }

    @Test(arguments: [
        ([true, true, false], [2, 1]), ([false], [0, 1]), ([false, false], [0, 2]), ([true, true, true], [3, 0]),
    ])
    func failuresAreCountedHonestly(_ results: [Bool], _ expected: [Int]) {
        var notices = WorkNotices()
        for (index, isDone) in results.enumerated() {
            let one = job(index + 1, .summary)
            notices.saw(ended(one, isDone ? .done : .failed(failure())), isActive: false)
        }
        notices.saw(WorkSnapshot(), isActive: false)
        let change = notices.look(isActive: false)
        if results == [false] {
            #expect(change == .post(.oneFailed(.summary)))
        } else {
            #expect(change == .post(.several(done: expected[0], failed: expected[1])))
        }
    }

    @Test func cancelledJobsCountForNothing() {
        var notices = WorkNotices()
        notices.saw(ended(job(1), .cancelled), isActive: false)
        notices.saw(ended(job(2, .summary)), isActive: false)
        notices.saw(WorkSnapshot(), isActive: false)
        #expect(notices.look(isActive: false) == .post(.one(.summary, RecordingID("r2"))))
        notices.saw(ended(job(3), .cancelled), isActive: false)
        #expect(notices.look(isActive: false) == nil)
    }

    @Test func whatEndedWhileTheAppWasOpenIsNotSaidAgain() {
        var notices = WorkNotices()
        notices.saw(ended(job(1)), isActive: true)
        notices.saw(ended(job(2, .summary)), isActive: false)
        notices.saw(WorkSnapshot(), isActive: false)
        #expect(notices.look(isActive: false) == .post(.one(.summary, RecordingID("r2"))))
    }

    @Test func nothingIsPostedWhileTheAppIsOpenAndOpeningItEndsTheBatch() {
        var notices = WorkNotices()
        notices.saw(ended(job(1)), isActive: false)
        notices.saw(WorkSnapshot(), isActive: false)
        #expect(notices.look(isActive: true) == nil)
        #expect(notices.look(isActive: false) == nil)

        notices.saw(ended(job(2)), isActive: false)
        notices.opened()
        #expect(notices.look(isActive: false) == nil)
    }

    /// A job held by hand or without its model waits for the person, and so does what needs it.
    @Test(arguments: [
        WorkWait.paused, .leftApp, .endedBySystem, .lowPower, .tooHot, .needsModel(nil), .needs(.transcription),
    ])
    func aWaitThatNeedsThePersonDoesNotHoldTheBatch(_ wait: WorkWait) {
        var notices = WorkNotices()
        let blocked = job(1, .transcription, .waiting(.paused)), waits = job(2, .summary, .waiting(wait))
        var jobs = [waits]
        if wait == .needs(.transcription) { jobs = [blocked, job(1, .summary, .waiting(wait))] }
        notices.saw(ended(job(3)), isActive: false)
        notices.saw(WorkSnapshot(jobs: jobs), isActive: false)
        #expect(notices.look(isActive: false) == .post(.one(.transcription, RecordingID("r3"))))
    }

    @Test(arguments: [WorkWait.recording, .lowMemory, .checkingModel, .turn, .needs(.transcription)])
    func aShortWaitHoldsTheBatch(_ wait: WorkWait) {
        var notices = WorkNotices()
        notices.saw(ended(job(3)), isActive: false)
        notices.saw(WorkSnapshot(jobs: [job(1, .summary, .waiting(wait))]), isActive: false)
        #expect(notices.look(isActive: false) == nil)
    }

    // MARK: Paused

    private func leaves(_ notices: inout WorkNotices, for wait: WorkWait, carried: Bool = true) -> WorkNotices.Change? {
        notices.saw(WorkSnapshot(jobs: [job(1, carried: carried)]), isActive: false)
        _ = notices.look(isActive: false)
        notices.saw(WorkSnapshot(jobs: [job(1, .transcription, .waiting(wait))]), isActive: false)
        return notices.look(isActive: false)
    }

    @Test(arguments: [
        (WorkWait.endedBySystem, WorkNotices.Reason.other), (.lowPower, .lowPower), (.tooHot, .tooHot), (.needsModel(nil), .other),
    ])
    func workThatRanAfterLeavingAndCannotGoOnIsSaid(_ wait: WorkWait, _ reason: WorkNotices.Reason) {
        var notices = WorkNotices()
        #expect(leaves(&notices, for: wait) == .post(.paused(reason)))
        #expect(notices.look(isActive: false) == nil)
    }

    /// The pause at leaving, one by hand, a recording, a turn and short waits are never said.
    @Test(arguments: [WorkWait.leftApp, .paused, .recording, .turn, .lowMemory, .checkingModel])
    func otherWaitsAreNeverSaid(_ wait: WorkWait) {
        var notices = WorkNotices()
        #expect(leaves(&notices, for: wait) == nil)
    }

    @Test func workThatNeverRanAfterLeavingIsNotSaidToBePaused() {
        var notices = WorkNotices()
        #expect(leaves(&notices, for: .lowPower, carried: false) == nil)

        // The promise was taken back while the app was still open.
        notices = WorkNotices()
        notices.saw(WorkSnapshot(jobs: [job(1, carried: true)]), isActive: true)
        notices.saw(WorkSnapshot(jobs: [job(1)]), isActive: true)
        notices.saw(WorkSnapshot(jobs: [job(1, .transcription, .waiting(.endedBySystem))]), isActive: false)
        #expect(notices.look(isActive: false) == nil)
    }

    /// Leaving changes nothing in the list, and the system can end a run before the next news.
    @Test func whatWasPromisedWhenTheAppWasLeftCounts() {
        var notices = WorkNotices()
        notices.saw(WorkSnapshot(jobs: [job(1, carried: true)]), isActive: true)
        notices.saw(WorkSnapshot(jobs: [job(1, .transcription, .waiting(.endedBySystem))]), isActive: false)
        #expect(notices.look(isActive: false) == .post(.paused(.other)))
    }

    @Test func nothingIsSaidToBePausedWhileOtherWorkGoesOn() {
        var notices = WorkNotices()
        notices.saw(WorkSnapshot(jobs: [job(1, carried: true), job(2, .summary, carried: true)]), isActive: false)
        notices.saw(WorkSnapshot(jobs: [job(1), job(2, .summary, .waiting(.needsModel(nil)))]), isActive: false)
        #expect(notices.look(isActive: false) == nil)
    }

    @Test func pausedIsTakenBackOnceItGoesOnOrIsGone() {
        var notices = WorkNotices()
        _ = leaves(&notices, for: .tooHot)
        notices.saw(WorkSnapshot(jobs: [job(1)]), isActive: false)
        #expect(notices.look(isActive: false) == .withdraw)
        #expect(notices.look(isActive: false) == nil)

        notices = WorkNotices()
        _ = leaves(&notices, for: .needsModel(nil))
        notices.saw(WorkSnapshot(), isActive: false)
        #expect(notices.look(isActive: false) == .withdraw)
    }

    @Test func aReasonThatIsNoLongerTrueIsReplaced() {
        var notices = WorkNotices()
        _ = leaves(&notices, for: .lowPower)
        notices.saw(WorkSnapshot(jobs: [job(1, .transcription, .waiting(.leftApp))]), isActive: false)
        #expect(notices.look(isActive: false) == .post(.paused(.other)))
        #expect(notices.look(isActive: false) == nil)
    }

    /// What ended is not lost by a pause in between.
    @Test func theCountSurvivesAPause() {
        var notices = WorkNotices()
        notices.saw(ended(job(2)), isActive: false)
        #expect(leaves(&notices, for: .tooHot) == .post(.paused(.tooHot)))
        notices.saw(ended(job(1)), isActive: false)
        notices.saw(WorkSnapshot(), isActive: false)
        #expect(notices.look(isActive: false) == .post(.several(done: 2, failed: 0)))
    }

    @Test func openingTheAppForgetsWhatWasCarried() {
        var notices = WorkNotices()
        notices.saw(WorkSnapshot(jobs: [job(1, carried: true)]), isActive: false)
        notices.opened()
        // Nothing is promised any more by the time the app is left again.
        notices.saw(WorkSnapshot(jobs: [job(1)]), isActive: true)
        notices.saw(WorkSnapshot(jobs: [job(1, .transcription, .waiting(.endedBySystem))]), isActive: false)
        #expect(notices.look(isActive: false) == nil)
    }

    // MARK: Downloads

    private let first = ModelID(rawValue: "a"), second = ModelID(rawValue: "b")
    private let loading = ModelSetupState.downloading(receivedBytes: 1, totalBytes: 2, fraction: 0.5)

    @Test func aDownloadIsReadyOnlyAfterTheCheck() {
        var notices = DownloadNotices()
        notices.saw(loading, of: first, isActive: false)
        #expect(notices.look(isActive: false) == nil)
        notices.saw(.verifying, of: first, isActive: false)
        #expect(notices.look(isActive: false) == nil)
        notices.saw(.ready, of: first, isActive: false)
        #expect(notices.look(isActive: false) == .one(first))
        #expect(notices.look(isActive: false) == nil)
    }

    @Test func oneNotificationForABatchWithFailuresCounted() {
        var notices = DownloadNotices()
        notices.saw(loading, of: first, isActive: false)
        notices.saw(.waiting(.waitingForWiFi), of: second, isActive: false)
        notices.saw(.ready, of: first, isActive: false)
        #expect(notices.look(isActive: false) == nil)
        notices.saw(.failed(code: "X", message: "No"), of: second, isActive: false)
        #expect(notices.look(isActive: false) == .several(ready: [first], failed: 1, queueShows: true))

        notices.saw(loading, of: second, isActive: false)
        notices.saw(.failed(code: "X", message: "No"), of: second, isActive: false)
        #expect(notices.look(isActive: false) == .oneFailed(update: nil))
    }

    /// A failed update leaves the older set, and the state says only that.
    @Test func aFailedUpdateIsAFailure() {
        var notices = DownloadNotices()
        notices.saw(loading, of: first, isActive: false)
        notices.saw(.updateRequired, of: first, installFailed: true, isActive: false)
        #expect(notices.look(isActive: false) == .oneFailed(update: first))

        notices.saw(loading, of: first, isActive: false)
        notices.saw(loading, of: second, isActive: false)
        notices.saw(.updateRequired, of: first, installFailed: true, isActive: false)
        notices.saw(.ready, of: second, isActive: false)
        // The Queue does not list a failed update.
        #expect(notices.look(isActive: false) == .several(ready: [second], failed: 1, queueShows: false))
    }

    @Test(arguments: [ModelSetupState.notInstalled, .updateRequired])
    func aCancelledDownloadCountsForNothing(_ after: ModelSetupState) {
        var notices = DownloadNotices()
        notices.saw(loading, of: first, isActive: false)
        notices.saw(after, of: first, isActive: false)
        #expect(notices.look(isActive: false) == nil)
    }

    /// A check of files that are installed looks like the last step of a download.
    @Test func aCheckIsNotADownload() {
        var notices = DownloadNotices()
        notices.saw(.ready, of: first, isActive: false)
        notices.saw(.verifying, of: first, isActive: false)
        notices.saw(.failed(code: "X", message: "No"), of: first, isActive: false)
        // One that was asked for before anybody looked.
        notices.saw(.verifying, of: second, isCheck: true, isActive: false)
        notices.saw(.ready, of: second, isActive: false)
        #expect(notices.look(isActive: false) == nil)
    }

    @Test func whatWasThereAlreadyIsNotNews() {
        var notices = DownloadNotices()
        notices.saw(.ready, of: first, isActive: false)
        notices.saw(.failed(code: "X", message: "No"), of: second, isActive: false)
        #expect(notices.look(isActive: false) == nil)
    }

    @Test func aDownloadThatEndedWhileTheAppWasOpenIsNotSaid() {
        var notices = DownloadNotices()
        notices.saw(loading, of: first, isActive: true)
        notices.saw(.ready, of: first, isActive: true)
        #expect(notices.look(isActive: false) == nil)

        notices.saw(loading, of: second, isActive: false)
        notices.saw(.ready, of: second, isActive: false)
        notices.opened()
        #expect(notices.look(isActive: false) == nil)
    }
}
