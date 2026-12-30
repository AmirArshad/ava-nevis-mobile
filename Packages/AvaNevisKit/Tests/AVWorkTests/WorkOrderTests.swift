import AVCore
import Foundation
import Testing
@testable import AVWork

@Suite struct WorkOrderTests {
    private func place(_ position: Int, _ kind: WorkKind = .transcription, _ seconds: TimeInterval = 0) -> WorkPlace {
        WorkPlace(position: position, kind: kind, asked: Date(timeIntervalSinceReferenceDate: seconds))
    }

    @Test func positionThenKindThenTime() {
        let sorted = [place(2), place(1, .summary, 1), place(1, .speakers, 9), place(1, .speakers, 3), place(-1, .summary)].sorted()
        #expect(sorted == [place(-1, .summary), place(1, .speakers, 3), place(1, .speakers, 9), place(1, .summary, 1), place(2)])
    }

    @Test func aNewJobGoesToTheEndAndDoNextToTheFront() {
        let places = [place(3), place(-2), place(0)]
        #expect(place(WorkPlace.end(of: places)) > places.max()!)
        #expect(place(WorkPlace.front(of: places), .summary, 99) < places.min()!)
        #expect(WorkPlace.end(of: []) == 0)
        #expect(WorkPlace.front(of: []) == 0)
    }
}
