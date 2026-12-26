import AVCore
import Testing

@Suite struct LevelCurveTests {
    @Test(arguments: [
        (0.016, 0), (0.030, 7.0 / 26), (0.080, 12.0 / 26), (0.220, 20.5 / 26), (0.350, 24.0 / 26), (0.750, 1),
    ] as [(Double, Double)])
    func meetsTheDesktopsAnchors(peak: Double, height: Double) {
        #expect(abs(LevelCurve.height(ofPeak: peak) - height) < 1e-12)
    }

    @Test func growsWithTheLogarithmBetweenAnchors() {
        // Halfway between two anchors by ratio is halfway between their heights.
        let middle = (0.080 * 0.220).squareRoot()
        #expect(abs(LevelCurve.height(ofPeak: middle) - (12 + 20.5) / 2 / 26) < 1e-12)
        let heights = stride(from: 0.016, through: 0.75, by: 0.001).map(LevelCurve.height)
        #expect(zip(heights, heights.dropFirst()).allSatisfy { $0 < $1 })
    }

    @Test(arguments: [-1, 0, 0.0159, -Double.infinity, .infinity, .nan])
    func isFlatForNoiseAndForWhatIsNoLevel(peak: Double) {
        #expect(LevelCurve.height(ofPeak: peak) == 0)
    }

    @Test(arguments: [0.75, 0.9, 1, 40])
    func neverExceedsTheFullHeight(peak: Double) {
        #expect(LevelCurve.height(ofPeak: peak) == 1)
    }
}
