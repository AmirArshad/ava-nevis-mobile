import Testing
@testable import AvaNevis

@Suite struct CopyPercentTests {
    @Test func onlyANewWholePercentIsPassedOn() {
        let steps = CopyPercent()
        let ticks = [0, 0.001, 0.009, 0.01, 0.0101, 0.5, 0.4, 0.5, 0.509, 1, 1, 1.2]
        #expect(ticks.compactMap(steps.new) == [0, 1, 50, 100])
    }

    @Test func aThousandTicksAreAtMostOneHundredAndOneSteps() {
        let steps = CopyPercent()
        #expect((0...5000).compactMap { steps.new(Double($0) / 5000) }.count == 101)
    }
}
