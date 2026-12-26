import AVCore
import Foundation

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

extension DispatchQueue {
    /// Runs blocking work here, so that it never holds a thread that tasks share.
    func result<Value: Sendable>(of work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            async { continuation.resume(with: Result { try autoreleasepool(invoking: work) }) }
        }
    }
}
