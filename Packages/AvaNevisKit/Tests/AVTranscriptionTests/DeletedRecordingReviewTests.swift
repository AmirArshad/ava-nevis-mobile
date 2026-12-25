import AVCore
import Foundation
import Testing
@testable import AVTranscription

/// Findings of a review. Each test describes what should hold.
@Suite(.timeLimit(.minutes(1))) struct DeletedRecordingReviewTests {
    /// The app deletes and then cancels. The cancel waits for the queue's lock, and the
    /// user, or another window, has restored the recording when it gets its turn.
    @Test func aLateCancelOfTheDeleteDoesNotFailARestoredRecording() async throws {
        let world = try World()
        try await world.add()
        let queue = await world.launch(active: false)
        try await queue.enqueue(World.id, request: World.request)
        let recording = try #require(await world.library.recording(World.id))
        await world.library.remove(World.id)
        try await world.library.add(recording)
        await queue.cancel(World.id)
        await queue.resumePending()
        #expect(await world.library.status(World.id) == .pending)
    }
}
