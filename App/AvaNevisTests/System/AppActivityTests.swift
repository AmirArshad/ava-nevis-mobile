import Testing
@testable import AvaNevis

@MainActor @Suite struct AppActivityTests {
    /// Takes as long as the test wants, like a transcription that is in the middle of something.
    @MainActor private final class Worker {
        var states: [Bool] = []
        var waiting: [CheckedContinuation<Void, Never>] = []
        func take(_ state: Bool) async {
            await withCheckedContinuation { waiting.append($0) }
            states.append(state)
        }
        func goOn() { if !waiting.isEmpty { waiting.removeFirst().resume() } }
    }

    @Test(arguments: [[true, false, true], [true, false], [false, true, false, true, false]])
    func theLastStateIsTheOneThatStays(_ changes: [Bool]) async {
        let worker = Worker()
        let activity = AppActivity { await worker.take($0) }
        var tasks: [Task<Void, Never>] = []
        for change in changes {
            tasks.append(Task { await activity.changed(to: change) })
            await Task.yield()
        }
        #expect(await eventually { worker.waiting.count == 1 })
        // Never two at a time.
        while worker.states.last != changes.last || !worker.waiting.isEmpty {
            #expect(worker.waiting.count <= 1)
            worker.goOn()
            await Task.yield()
            if worker.states.count > changes.count { break }
        }
        for task in tasks { await task.value }
        #expect(worker.states.last == changes.last && worker.states.first == changes.first)
        #expect(worker.states.count <= changes.count)
    }
}
