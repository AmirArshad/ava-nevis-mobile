import Testing
@testable import AVCore

@Suite struct AwakeTimeTests {
    /// As in the trial on an iPhone: 44 minutes in the middle of a round of one second.
    @Test func aFreezeCountsForOneGapAtMost() {
        let start = ContinuousClock.now
        var time = AwakeTime(gap: .seconds(5), now: start)
        time.look(now: start + .seconds(1))
        time.look(now: start + .seconds(2))
        #expect(time.passed == .seconds(2))
        time.look(now: start + .seconds(2 + 2_653))
        #expect(time.passed == .seconds(7))
        time.look(now: start + .seconds(2 + 2_653 + 1))
        #expect(time.passed == .seconds(8))
    }

    @Test func aStopwatchMeasuresWhatIsShorterThanALook() async throws {
        let watch = AwakeStopwatch()
        try await Task.sleep(for: .milliseconds(20))
        #expect(watch.seconds >= 0.02 && watch.seconds < 5)
    }
}
