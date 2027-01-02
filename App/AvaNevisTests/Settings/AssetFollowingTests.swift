import AVCore
import AVModels
import Foundation
import Observation
import Testing
@testable import AvaNevis

/// A wait that is over is not kept.
@Suite(.timeLimit(.minutes(1))) @MainActor struct LanguageSwitchEndTests {
    private func states() -> (AsyncStream<ModelSetupState>, AsyncStream<ModelSetupState>.Continuation) {
        AsyncStream.makeStream(of: ModelSetupState.self)
    }

    @Test(arguments: [ModelSetupState.ready, .failed(code: "X", message: "No.")])
    func aWaitThatEndedByItselfIsTakenOff(end: ModelSetupState) async {
        let switches = LanguageSwitches()
        let (stream, continuation) = states()
        let wait = switches.wait(for: "fa", states: { stream }) {}
        #expect(switches.isWaiting(for: "fa"))
        continuation.yield(.notInstalled)
        continuation.yield(end)
        await wait.value
        #expect(!switches.isWaiting(for: "fa"))
    }

    @Test func anEarlierWaitThatEndsLateLeavesTheNewerOne() async {
        let switches = LanguageSwitches()
        let (first, _) = states()
        let (second, continuation) = states()
        let earlier = switches.wait(for: "fa", states: { first }) {}
        let later = switches.wait(for: "fa", states: { second }) {}
        await earlier.value
        #expect(switches.isWaiting(for: "fa"))
        continuation.yield(.ready)
        await later.value
        #expect(!switches.isWaiting(for: "fa"))
    }
}
