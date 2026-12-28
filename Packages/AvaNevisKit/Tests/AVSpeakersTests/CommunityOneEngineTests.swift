import AVCore
@testable import AVSpeakers
import Foundation
import Testing

/// Only what needs no real model: how the engine treats the files it loads.
@Suite struct CommunityOneEngineTests {
    private actor FakeSetup: ModelSetupService {
        var current = ModelSetupState.ready
        let folder: URL?
        private(set) var calls: [String] = []

        init(folder: URL?) { self.folder = folder }

        func set(_ state: ModelSetupState) { current = state }
        func models() -> [ModelDescriptor] { [] }
        func state(of model: ModelID) -> ModelSetupState { current }
        func stateStream(of model: ModelID) -> AsyncStream<ModelSetupState> { AsyncStream { $0.finish() } }
        func install(_ model: ModelID) async throws(ModelSetupError) { Issue.record("The engine must never install") }
        func cancel(_ model: ModelID) {}
        func remove(_ model: ModelID) async throws(ModelSetupError) { Issue.record("The engine must never remove") }
        func installedLocation(of model: ModelID) -> URL? { folder }
        func verifiedLocation(of model: ModelID) -> URL? {
            calls.append("verify")
            return folder
        }
        func markPreparing(_ model: ModelID) async { calls.append("preparing") }
        func markReady(_ model: ModelID) async { calls.append("ready") }
    }

    private final class Silence: AudioFileReader {
        let format = PCMFormat(sampleRate: 16_000, channels: 1)
        let frameCount: Int64 = 16_000
        func seek(toFrame frame: Int64) {}
        func read(maxFrames: Int) -> [Int16] { [Int16](repeating: 0, count: min(maxFrames, 16_000)) }
        func close() {}
    }

    private struct Decoder: AudioFileDecoding {
        func openReader(for url: URL) -> any AudioFileReader { Silence() }
    }

    private func turns(_ setup: FakeSetup) async throws {
        _ = try await CommunityOneEngine(setup: setup, decoder: Decoder()).turns(in: URL(filePath: "/nowhere"), speakers: nil) { _ in }
    }

    @Test func modelsBeingLoadedAreStillReady() async {
        let setup = FakeSetup(folder: nil)
        let engine = CommunityOneEngine(setup: setup, decoder: Decoder())
        await setup.set(.preparing)
        #expect(await engine.isReady())
        for state in [ModelSetupState.updateRequired, .notInstalled, .verifying] {
            await setup.set(state)
            #expect(await engine.isReady() == false)
        }
    }

    @Test func theFilesAreUnmarkedAfterALoadThatFails() async {
        let empty = FakeSetup(folder: URL(filePath: "/nowhere"))
        await #expect(throws: SpeakerEngineError.missingFile(SpeakerRuntime.segmentation)) { try await turns(empty) }
        #expect(await empty.calls == ["preparing", "verify", "ready"])

        let gone = FakeSetup(folder: nil)
        await #expect(throws: SpeakerEngineError.notInstalled) { try await turns(gone) }
        #expect(await gone.calls == ["preparing", "verify", "ready"])
    }
}
