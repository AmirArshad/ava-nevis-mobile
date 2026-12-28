import SwiftUI
import Testing
@testable import AvaNevis

@MainActor @Suite struct ReadingPlaceTests {
    @Test func aNewScrollTakesThePlaceOfTheOneOnItsWay() async {
        let place = ReadingPlace()
        var scrolls: [String] = []
        place.keep { scrolls.append("keep") }
        place.open { scrolls.append("open") }
        #expect(place.isOpening && !place.isKept)
        // Keeping the place does not cancel a hit that was not reached yet.
        place.keep { scrolls.append("keep again") }
        #expect(await eventually { !place.isOpening })
        #expect(scrolls == ["open"])
    }

    @Test func aCancelledScrollDoesNotEndItsSuccessor() async {
        let place = ReadingPlace()
        var first = 0
        var kept: [Bool] = []
        place.keep { first += 1 }
        place.cancel()
        #expect(!place.isKept)
        place.keep { kept.append(place.isKept) }
        #expect(await eventually { !place.isKept })
        #expect(first == 0)
        #expect(kept == [true, true, true])
    }

    /// Speakers can arrive in the middle of a drag.
    @Test(arguments: [ScrollPhase.tracking, .interacting, .decelerating])
    func thePageIsLeftAloneWhileItIsMovedByHand(phase: ScrollPhase) async {
        let place = ReadingPlace()
        var scrolls: [String] = []
        place.phaseChanged(to: phase)
        place.keep { scrolls.append("during") }
        #expect(!place.isKept)
        // A drag that ends without running on is idle at once.
        place.phaseChanged(to: .idle)
        place.keep { scrolls.append("after") }
        #expect(await eventually { !place.isKept })
        #expect(scrolls == ["after", "after", "after"])
    }

    @Test func nothingScrollsAfterACancel() async throws {
        let place = ReadingPlace()
        var scrolls = 0
        place.open { scrolls += 1 }
        place.cancel()
        #expect(!place.isOpening)
        // Longer than the wait before the scroll; a slower machine only makes this pass.
        try await Task.sleep(for: .milliseconds(100))
        #expect(scrolls == 0)
    }
}
