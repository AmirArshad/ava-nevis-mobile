import AVCore
import Foundation
import Synchronization

/// Waits for work that may block for ever: a file on a drive that does not answer, or the
/// system's reader. The answer comes when the work is done, at once when the calling task is
/// cancelled, and after `ImportLimits.stallTime` without either. Work that still blocks then is
/// left to itself, and what it returns is dropped.
///
/// The time is counted in ticks, not by a clock. When iOS suspends the app, the hours until the
/// user comes back count as one tick. A tick during a recording does not count: the import may
/// have to stand back then.
struct Patience: Sendable {
    var tick: Duration = .seconds(5)
    var limit = Int(ImportLimits.stallTime / 5)
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    var isRecording: @Sendable () async -> Bool = { false }

    func wait<Value: Sendable>(for work: @escaping @Sendable () async throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        let (answers, continuation) = AsyncStream<Result<Value, any Error>>.makeStream(bufferingPolicy: .bufferingOldest(1))
        func answer(_ result: Result<Value, any Error>) {
            continuation.yield(result)
            continuation.finish()
        }
        let task = Task.detached(priority: .utility) {
            do { answer(.success(try await work())) } catch { answer(.failure(error)) }
        }
        let watch = Task.detached(priority: .utility) {
            var ticks = 0
            while ticks < limit {
                guard (try? await sleep(tick)) != nil else { return }
                if await !isRecording() { ticks += 1 }
            }
            answer(.failure(ImportError.stalled))
        }
        defer {
            watch.cancel()
            task.cancel()
        }
        for await result in answers { return try result.get() }
        throw CancellationError()
    }
}

extension Patience {
    /// Looks after the reads of one `Watch`, tick by tick, until the returned task is cancelled.
    func watchdog(over watch: Watch) -> Task<Void, Never> {
        Task.detached(priority: .utility) {
            while (try? await sleep(tick)) != nil {
                if await !isRecording() { watch.tick(limit: limit) }
            }
        }
    }

    /// The same patience for many pieces of blocking work one after the other, with one
    /// watchdog for all of them. Only the time in which a piece is running counts, and each
    /// piece begins at zero.
    final class Watch: Sendable {
        private struct Pending {
            var number: Int
            /// The first tick was already partly over when the work began, so it counts for nothing.
            var ticks = -1
            var fail: @Sendable (any Error) -> Void
        }

        private struct State {
            var number = 0
            var isCancelled = false
            /// Whoever takes this out answers it, so it is answered once.
            var pending: Pending?
        }

        private let state = Mutex(State())

        /// Runs blocking work on the queue, so that it never holds a thread that tasks share.
        /// Answers at once when the calling task is cancelled, and with `ImportError.stalled`
        /// when the work takes too long. The work goes on then, and what it returns is dropped.
        /// One call at a time.
        func run<Value: Sendable>(on queue: DispatchQueue, _ work: @escaping @Sendable () throws -> Value) async throws -> Value {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let number: Int? = state.withLock { state in
                        guard !state.isCancelled else { return nil }
                        state.number += 1
                        state.pending = Pending(number: state.number) { continuation.resume(throwing: $0) }
                        return state.number
                    }
                    guard let number else { return continuation.resume(throwing: CancellationError()) }
                    queue.async {
                        let result = Result { try autoreleasepool(invoking: work) }
                        if self.take(number) { continuation.resume(with: result) }
                    }
                }
            } onCancel: {
                let pending = state.withLock { state in
                    state.isCancelled = true
                    defer { state.pending = nil }
                    return state.pending
                }
                pending?.fail(CancellationError())
            }
        }

        fileprivate func tick(limit: Int) {
            let stalled: Pending? = state.withLock { state in
                state.pending?.ticks += 1
                guard let pending = state.pending, pending.ticks >= limit else { return nil }
                state.pending = nil
                return pending
            }
            stalled?.fail(ImportError.stalled)
        }

        private func take(_ number: Int) -> Bool {
            state.withLock { state in
                guard state.pending?.number == number else { return false }
                state.pending = nil
                return true
            }
        }
    }
}
