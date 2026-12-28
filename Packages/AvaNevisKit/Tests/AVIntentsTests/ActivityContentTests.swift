import AVCore
import AVIntents
import Foundation
import Testing

private let now = Date(timeIntervalSince1970: 1_800_000_000)

private func status(
    _ phase: RecorderPhase, arriving: Bool = false, warnings: Set<RecorderWarning> = []
) -> RecorderStatus {
    RecorderStatus(phase: phase, capturedDuration: 90, audioArriving: arriving, warnings: warnings)
}

private func display(_ status: RecorderStatus, isStale: Bool = false) -> RecordingActivityDisplay {
    RecordingActivityDisplay(RecordingActivityState(status: status, levels: [0.5], at: now), isStale: isStale)
}

private func text(_ resource: LocalizedStringResource?) -> String { resource.map { String(localized: $0) } ?? "" }

@Suite struct ActivityContentTests {
    @Test(arguments: allPhases, [false, true])
    func onlyRecordingWithAudioIsLive(_ phase: RecorderPhase, _ arriving: Bool) {
        let state = RecordingActivityState(status: status(phase, arriving: arriving), levels: [0.5], at: now)
        let isLive = phase == .recording && arriving
        #expect(state.isLive == isLive)
        #expect(state.levels == (isLive ? [0.5] : []))
        let shown = RecordingActivityDisplay(state, isStale: false)
        #expect(shown.isLive == isLive)
        #expect((shown.tone == .recording) == isLive)
        #expect((text(shown.title) == "Recording") == isLive)
        #expect(shown.levels.isEmpty == !isLive)
    }

    @Test(arguments: [
        (RecorderWarning.noAudioArriving, false, "No audio arriving"),
        (.writeFailed, false, "Audio cannot be written"),
        (.storageSlow, false, "Storage is not keeping up"),
        (.storageCritical, true, "Storage is almost full."),
        (.storageLow, true, "Storage is running low."),
        (.liveEncodingFailed, true, "Recording"),
    ])
    func everyWarning(_ warning: RecorderWarning, _ isLive: Bool, _ expected: String) {
        // `arriving` stays true: the warning alone must be enough.
        let shown = display(status(.recording, arriving: true, warnings: [warning]))
        #expect(shown.isLive == isLive)
        #expect([text(shown.title), text(shown.detail)].contains(expected))
    }

    /// As on the Record screen: a failed write stays set, so it must not hide what is happening now.
    @Test(arguments: [
        (RecorderPhase.recording, true, [.storageSlow, .writeFailed], "Storage is not keeping up"),
        (.recording, true, [.storageSlow, .writeFailed, .noAudioArriving, .storageLow], "Storage is not keeping up"),
        (.paused, false, [.storageSlow, .writeFailed], "Storage is not keeping up"),
        (.recording, true, [.noAudioArriving, .writeFailed], "No audio arriving"),
        (.recording, false, [.writeFailed], "No audio arriving"),
        (.recording, true, [.writeFailed, .storageCritical], "Audio cannot be written"),
    ] as [(RecorderPhase, Bool, Set<RecorderWarning>, String)])
    func whatIsHappeningNowComesFirst(_ phase: RecorderPhase, _ arriving: Bool, _ warnings: Set<RecorderWarning>, _ title: String) {
        let shown = display(status(phase, arriving: arriving, warnings: warnings))
        #expect(text(shown.title) == title)
        #expect(!shown.isLive)
    }

    /// A pause does not take a failed write away, and the Record screen says both.
    @Test func aPauseAfterAFailedWriteSaysSo() {
        let shown = display(status(.paused, warnings: [.writeFailed]))
        #expect(text(shown.title) == "Audio cannot be written")
        #expect(text(shown.detail) == "Paused. Open AvaNevis.")
        #expect(shown.tone == .warning)
        #expect(shown.timer == .still(90))
        #expect(shown.controls == [.resume, .stop])
    }

    @Test(arguments: [
        (RecorderPhase.recording, false, [RecordingActivityDisplay.Control.pause, .stop]),
        (.recording, true, [.pause, .stop]),
        (.paused, false, [.resume, .stop]),
    ])
    func slowStorageNeverLooksLive(
        _ phase: RecorderPhase, _ arriving: Bool, _ controls: [RecordingActivityDisplay.Control]
    ) {
        // With no audio too: slow storage is the reason, so the advice is not the microphone's.
        let shown = display(status(phase, arriving: arriving, warnings: [.storageSlow, .noAudioArriving, .storageLow]))
        #expect(!shown.isLive)
        #expect(shown.levels.isEmpty)
        #expect(shown.timer == .still(90))
        #expect(shown.tone == .warning)
        #expect(shown.symbol == "exclamationmark.triangle.fill")
        #expect(text(shown.title) == "Storage is not keeping up")
        #expect(text(shown.detail) == "Audio is held in memory and some may be lost.")
        #expect(shown.controls == controls)
    }

    @Test(arguments: [
        (RecorderPhase.recording, [RecordingActivityDisplay.Control.pause, .stop]),
        (.paused, [.resume, .stop]),
        (.interrupted, [.resume, .stop]),
        (.idle, []), (.starting, []), (.stopping, []), (.cancelling, []),
    ])
    func buttonsFitTheState(_ phase: RecorderPhase, _ controls: [RecordingActivityDisplay.Control]) {
        #expect(display(status(phase, arriving: true)).controls == controls)
    }

    @Test func theRunningTimerContinuesFromTheCapturedTimeAndStopsWithTheTrust() throws {
        guard case .running(let range) = display(status(.recording, arriving: true)).timer else {
            Issue.record("not running"); return
        }
        #expect(range.lowerBound == now.addingTimeInterval(-90))
        #expect(range.upperBound == now.addingTimeInterval(RecordingActivityState.trustedFor))
    }

    @Test(arguments: [RecorderPhase.paused, .interrupted, .stopping])
    func otherTimersStandStill(_ phase: RecorderPhase) {
        #expect(display(status(phase)).timer == .still(90))
    }

    @Test(arguments: allPhases)
    func aStaleStateIsNeverLive(_ phase: RecorderPhase) {
        let shown = display(status(phase, arriving: true), isStale: true)
        #expect(!shown.isLive)
        #expect(shown.controls.isEmpty)
        #expect(shown.timer == .none)
        #expect(text(shown.title) == "AvaNevis is not running")
        #expect(text(shown.detail) == "Open it to check your recording.")
    }

    @Test func statesThatClaimActivityGoStale() {
        for phase in [RecorderPhase.starting, .recording, .stopping, .cancelling] {
            #expect(RecordingActivityState(status: status(phase), at: now).staleDate == now.addingTimeInterval(60))
        }
        // A paused app may be suspended, and "Paused" is still true then.
        for phase in [RecorderPhase.paused, .interrupted] {
            #expect(RecordingActivityState(status: status(phase), at: now).staleDate == nil)
        }
    }

    @Test(arguments: [
        (RecordingActivityState.Outcome.saved, "Saved", true),
        (.endedEarlySaved, "Ended early, saved", true),
        (.endedEarlyKept, "Ended early, kept for recovery", true),
        (.notSavedKept, "Not saved, kept for recovery", true),
        (.ended, "Recording ended", false),
        (.cutOff, "AvaNevis was closed while a recording was open", false),
        (.continuesInApp, "Open AvaNevis to see your recording", false),
    ])
    func finalStates(_ outcome: RecordingActivityState.Outcome, _ title: String, _ hasDuration: Bool) {
        let state = RecordingActivityState(outcome: outcome, duration: 90, at: now)
        #expect(!state.isLive)
        #expect(state.staleDate == nil)
        let shown = RecordingActivityDisplay(state, isStale: false)
        #expect(text(shown.title) == title)
        #expect(shown.controls.isEmpty)
        #expect(shown.timer == (hasDuration ? .still(90) : .none))
    }

    @Test func anUpdateIsDueOnlyWhenTheUserWouldSeeADifference() {
        let live = RecordingActivityState(status: status(.recording, arriving: true), levels: [0.1], at: now)
        var later = RecordingActivityState(status: status(.recording, arriving: true), levels: [0.9], at: now + 1)
        later.capturedDuration += 1
        #expect(live.showsSame(as: later))
        for other in [status(.recording), status(.paused), status(.recording, arriving: true, warnings: [.storageLow])] {
            #expect(!live.showsSame(as: RecordingActivityState(status: other, at: now)))
        }
        // Slow storage shows also where nothing was live before.
        for phase in [RecorderPhase.recording, .paused] {
            let before = RecordingActivityState(status: status(phase), at: now)
            #expect(!before.showsSame(as: RecordingActivityState(status: status(phase, warnings: [.storageSlow]), at: now)))
        }
    }

    @Test func theStateStaysFarBelowTheSystemsLimit() throws {
        var history = LevelHistory()
        for index in 0..<1000 { history.append(AudioLevel(peak: Float(index % 97) / 97, rms: 0)) }
        #expect(history.levels.count == LevelHistory.barCount)
        let state = RecordingActivityState(status: status(.recording, arriving: true), levels: history.levels, at: now)
        let data = try JSONEncoder().encode(state)
        #expect(data.count < 1024)
        #expect(try JSONDecoder().decode(RecordingActivityState.self, from: data) == state)
    }

    /// Whoever looks at the kept levels now and then sees what a follower would.
    @Test(arguments: [0, 1, 5, 6, 7, 130, 1_001])
    func barsFromTheKeptLevelsAreThoseOfAFollower(_ begin: Int) {
        var recent = RecentAudioLevels()
        var followed = LevelHistory()
        for index in 0..<begin + 400 {
            #expect(index < begin || LevelHistory(recent, after: begin).levels == followed.levels)
            let level = AudioLevel(peak: Float((index * 37) % 101) / 100, rms: 0)
            recent.levels.append(level)
            if recent.levels.count > RecentAudioLevels.kept { recent.levels.removeFirst() }
            recent.total += 1
            if index >= begin { followed.append(level) }
        }
        #expect(LevelHistory(recent, after: begin).levels.count == LevelHistory.barCount)
        #expect(LevelHistory(recent, after: recent.total).levels.isEmpty)
        // Never more than there is, also when the recorder keeps nothing.
        #expect(LevelHistory(RecentAudioLevels(), after: begin).levels.isEmpty)
    }

    @Test func barsShowTheLoudestReadingAndNothingInvented() {
        var history = LevelHistory()
        #expect(history.levels.isEmpty)
        for peak in [0.1, 0.8, 0.2, .nan, 2, 0] as [Float] { history.append(AudioLevel(peak: peak, rms: 0)) }
        for _ in 0..<6 { history.append(.silence) }
        #expect(history.levels == [1, 0])
    }
}
