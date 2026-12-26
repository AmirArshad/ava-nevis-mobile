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

/// Bursts of readings become an even movement that never runs ahead of the sound.
@Suite struct TracePacerTests {
    private static let frame = 1.0 / 60

    /// How far the picture is after each frame, for two readings every 100 ms.
    private func positions(frames: Int, late: (Int) -> Double = { _ in 0 }, until end: Double = .infinity) -> [(shown: Double, readings: Int)] {
        var pacer = TracePacer()
        return (0..<frames).map { index in
            let now = Double(index) * Self.frame
            let bursts = (0...).prefix { Double($0) * 0.1 + late($0) <= min(now, end) + 1e-9 }.count
            let readings = 100 + 2 * bursts
            return (Double(readings) - pacer.lag(at: now, readings: readings), readings)
        }
    }

    @Test func burstsMoveThePictureEvenly() {
        let shown = positions(frames: 600).map(\.shown).dropFirst(300)
        let steps = zip(shown.dropFirst(), shown).map { $0 - $1 }
        // A third of a reading in each frame. On arrival it would be 0, 0, 0, 0, 0, 2.
        #expect(steps.allSatisfy { abs($0 - 1.0 / 3) < 0.05 })
    }

    /// Nearer to the newest reading the head would stand on a height that the next burst changes.
    @Test func itStaysMoreThanAReadingBehind() {
        #expect(positions(frames: 600).dropFirst(300).allSatisfy { Double($0.readings) - $0.shown >= 1 })
    }

    @Test func aSlightlyLateBurstDoesNotStopIt() {
        let shown = positions(frames: 600) { $0 % 3 == 0 ? 0.03 : 0 }.map(\.shown).dropFirst(300)
        #expect(zip(shown.dropFirst(), shown).allSatisfy { $0 - $1 > 0.2 })
    }

    @Test func itNeverPassesTheNewestReadingAndNeverGoesBack() {
        let all = positions(frames: 600) { Double($0 * 37 % 9) / 100 }
        #expect(all.allSatisfy { $0.shown <= Double($0.readings) })
        #expect(zip(all.dropFirst(), all).allSatisfy { $0.shown >= $1.shown })
    }

    @Test func itRestsSoonAfterTheReadingsStop() {
        let all = positions(frames: 600, until: 5)
        // 5 s are 300 frames; a quarter of a second later nothing moves.
        #expect(all[316...].allSatisfy { $0.shown == Double($0.readings) })
    }

    @Test func aNewRecordingAndAReturningScreenAreNotChased() {
        var pacer = TracePacer()
        _ = pacer.lag(at: 0, readings: 500)
        #expect(pacer.lag(at: 1, readings: 0) == 0)
        #expect(pacer.lag(at: 1.1, readings: 300) == 2.25)
    }
}

/// A picture that is behind shows what the trace was then.
@Suite struct LaggingTraceTests {
    @Test(arguments: 1...6)
    func aWholeReadingBehindTheBarsStandWhereTheyStood(lag: Int) {
        let peaks = (0..<40).map { Float($0 * 37 % 100) / 100 }
        func trace(_ count: Int) -> LevelTrace {
            var trace = LevelTrace()
            for peak in peaks.prefix(count) { trace.append(peak: peak) }
            return trace
        }
        let then = trace(40 - lag), now = trace(40)
        let newer = now.barCount - then.barCount
        for age in 0..<then.barCount {
            #expect(abs(now.distance(ofBar: age + newer, lag: Double(lag)) - then.distance(ofBar: age)) < 1e-9)
        }
        // The bars after that moment are not there yet.
        for age in 0..<newer { #expect(now.distance(ofBar: age, lag: Double(lag)) < 0) }
    }

    @Test func theHeadOfAMomentKeepsItsHeightWhenMoreReadingsArrive() {
        var trace = LevelTrace()
        for index in 0..<60 {
            trace.append(peak: Float(index * 37 % 100) / 100)
            // The first 50 ms have no bar to stand on yet.
            guard trace.barCount > 0 else { continue }
            let before = trace.envelope(lag: 1)
            var later = trace
            for peak in [1, 0] as [Float] { later.append(peak: peak) }
            #expect(abs(later.envelope(lag: 3) - before) < 1e-9)
        }
    }

    @Test func theHeadMovesFromBarToBarWithoutAJump() {
        var trace = LevelTrace()
        for peak in [0.2, 0.9, 0.1, 0.8, 0.4, 0.6] as [Float] { trace.append(peak: peak) }
        #expect(trace.envelope(lag: 0) == trace.envelope)
        let heights = stride(from: 0.0, through: 4, by: 0.01).map { trace.envelope(lag: $0) }
        #expect(zip(heights.dropFirst(), heights).allSatisfy { abs($0 - $1) < 0.02 })
        // Exactly at a bar the head has that bar's height.
        let atBar = trace.distance(ofBar: 0) / LevelTrace.pitch * 4 / 3
        #expect(abs(trace.envelope(lag: atBar) - trace.bar(0)) < 1e-9)
    }
}
