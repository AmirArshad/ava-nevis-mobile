import AVCore
import Foundation
import Testing
@testable import AvaNevis

/// The trace is moved by readings and by nothing else.
@Suite struct LevelTraceTests {
    private func buffer(_ peaks: [Float], skipped: Int = 0) -> WaveformBuffer {
        var buffer = WaveformBuffer(skipped: skipped)
        for peak in peaks { buffer.append(AudioLevel(peak: peak, rms: 0)) }
        return buffer
    }

    private func trace(_ peaks: [Float], skipped: Int = 0) -> LevelTrace { buffer(peaks, skipped: skipped).trace }

    private func bars(_ trace: LevelTrace) -> [Double] { (0..<trace.barCount).map(trace.bar) }

    private func speech(_ count: Int) -> [Float] { (0..<count).map { Float($0 * 37 % 100) / 100 } }

    @Test func startsEmptyAndFlat() {
        let trace = WaveformBuffer().trace
        #expect(trace.barCount == 0 && trace.envelope == 0 && trace.latest == 0)
    }

    @Test func fourReadingsLeaveThreeBars() {
        let counts = (0...12).map { trace(Array(repeating: 0.5, count: $0)).barCount }
        #expect(counts == [0, 0, 1, 2, 3, 3, 4, 5, 6, 6, 7, 8, 9])
    }

    @Test func everyReadingMovesTheBarsByTheSameStep() {
        var buffer = buffer(speech(20))
        for peak in speech(40) {
            let before = buffer.trace
            let oldest = before.distance(ofBar: before.barCount - 1)
            buffer.append(AudioLevel(peak: peak, rms: 0))
            #expect(buffer.trace.distance(ofBar: buffer.trace.barCount - 1) == oldest + 3.75)
        }
    }

    @Test func theEnvelopeFollowsTheDesktopsTimes() {
        // 50 ms at a time constant of 40 ms up and 90 ms down.
        var buffer = buffer([1])
        #expect(abs(buffer.trace.envelope - (1 - exp(-50.0 / 40))) < 1e-12)
        let loud = buffer.trace.envelope
        buffer.append(AudioLevel(peak: 0, rms: 0))
        #expect(abs(buffer.trace.envelope - loud * exp(-50.0 / 90)) < 1e-12)
    }

    @Test func risesFasterThanItFalls() {
        let up = trace([1]).envelope
        let full = trace(Array(repeating: 1, count: 40))
        let down = trace(Array(repeating: 1, count: 40) + [0])
        #expect(full.envelope > 0.999)
        #expect(up > full.envelope - down.envelope)
        #expect(full.envelope - down.envelope > 0)
    }

    @Test func aBarHoldsTheEnvelopeOfItsOwnMoment() {
        // The first bar ends 16⅔ ms into the second reading.
        let trace = trace([1, 0])
        let expected = (1 - exp(-50.0 / 40)) * exp(-(50.0 / 3) / 90)
        #expect(trace.barCount == 1)
        #expect(abs(trace.bar(0) - expected) < 1e-12)
    }

    @Test func silenceComesDownToExactlyNothing() {
        let trace = trace(Array(repeating: 1, count: 10) + Array(repeating: 0, count: 40))
        #expect(trace.envelope == 0 && trace.latest == 0)
        #expect(bars(trace).prefix(20).allSatisfy { $0 == 0 })
        #expect(bars(trace).last! > 0)
        // The noise of a quiet room is no sound either.
        #expect(bars(self.trace(Array(repeating: 0.015, count: 50))).allSatisfy { $0 == 0 })
    }

    @Test(arguments: [Float.nan, .infinity, -.infinity, -3])
    func whatIsNoLevelIsSilence(peak: Float) {
        let trace = trace([peak, peak, peak, peak])
        #expect(trace.latest == 0 && trace.envelope == 0 && bars(trace) == [0, 0, 0])
    }

    @Test func aPeakAboveFullScaleIsFullScale() {
        #expect(trace([7, 7]) == trace([1, 1]))
        #expect(trace([7]).latest == 1)
    }

    @Test func theLatestLevelHasNoEnvelope() {
        #expect(trace([1, 1, 0.08]).latest == LevelCurve.height(ofPeak: Double(Float(0.08))))
    }

    @Test func withoutAReadingNothingChanges() async throws {
        let buffer = buffer(speech(33))
        let before = buffer.trace
        try await Task.sleep(for: .milliseconds(120))
        #expect(buffer.trace == before)
        #expect(bars(buffer.trace) == bars(before))
    }

    @Test func aBatchGivesWhatSingleReadingsGive() {
        var one = buffer(speech(10))
        for peak in speech(90).dropFirst(10) { one.append(AudioLevel(peak: peak, rms: 0)) }
        #expect(one.trace == trace(speech(90)))
    }

    /// Bars stand where they stood for a screen that never left, and after a moment they
    /// are as tall.
    @Test(arguments: [128, 129, 130, 131, 500])
    func aRefillAgreesWithAScreenThatNeverLeft(total: Int) {
        let all = speech(total)
        let stayed = trace(all)
        let refilled = trace(all.suffix(128), skipped: total - 128)
        #expect(refilled.distance(ofBar: 0) == stayed.distance(ofBar: 0))
        #expect(abs(refilled.barCount - 96) <= 1)
        #expect(abs(refilled.envelope - stayed.envelope) < 1e-9)
        for age in 0..<80 { #expect(abs(refilled.bar(age) - stayed.bar(age)) < 1e-3) }
    }

    @Test func aNewBufferForgetsEverything() {
        var buffer = buffer(speech(300))
        buffer = WaveformBuffer()
        #expect(buffer.trace == LevelTrace())
        #expect(buffer.trace.barCount == 0)
    }

    @Test func theHistoryIsAsWideAsTheTraceAndNeverLonger() {
        #expect(LevelTrace.capacity(width: 361) == 73 + 3)
        #expect(LevelTrace.capacity(width: 720) == 144 + 3)
        #expect([0, -5, .nan, .infinity].map(LevelTrace.capacity) == [0, 0, 0, 0])
        #expect(LevelTrace.capacity(width: 1e9) == LevelTrace.limit)

        // Fills a wide screen, and then keeps the newest.
        #expect(trace(speech(400)).barCount == 300)
        let long = trace(speech(1_000))
        #expect(long.barCount == LevelTrace.limit)
        #expect(long.bar(0) == trace(speech(1_000).suffix(600)).bar(0))
        let shorter = trace(speech(996))
        #expect((0..<100).allSatisfy { long.bar($0 + 3) == shorter.bar($0) })
    }
}
