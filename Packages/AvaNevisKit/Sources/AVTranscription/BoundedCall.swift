import Foundation

struct TimeLimitExceeded: Error {}

/// One call into an engine that may never return.
///
/// A hung task cannot be killed inside one process. When the time is up the call
/// is cancelled and abandoned: the caller goes on, and whatever the task still
/// returns is ignored. `waitForExit` tells when it really ended.
///
/// Time is counted in ticks of one second, not by the clock on the wall. When iOS
/// suspends the app in the middle of a window, the hours until the user returns
/// count as one tick at most and do not use up the limit.
final class BoundedCall: @unchecked Sendable {
    static let tick: Duration = .seconds(1)

    private let lock = NSLock()
    private var limit: Int
    private var ticks = 0
    private var cancelled = false
    private var cancelWork: (@Sendable () -> Void)?
    private var exit: (@Sendable () async -> Void)?

    init(limit: Int) { self.limit = limit }

    var secondsUsed: Int { lock.withLock { ticks } }

    /// Asks the work to stop and gives it at most `grace` more seconds.
    func cancel(grace: Int = 60) {
        let work = lock.withLock {
            cancelled = true
            limit = min(limit, ticks + grace)
            return cancelWork
        }
        work?()
    }

    /// Returns when the work has ended, which may be long after `run` gave up on it,
    /// or never. At once when the work was not started.
    func waitForExit() async { await lock.withLock { exit }?() }

    /// Throws `TimeLimitExceeded` without starting the work when no time is left.
    func run<T: Sendable>(
        sleep: @escaping @Sendable (Duration) async throws -> Void,
        _ work: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        guard lock.withLock({ ticks < limit }) else { throw TimeLimitExceeded() }
        let (stream, continuation) = AsyncStream<Result<T, any Error>>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let task = Task.detached(priority: .utility) {
            let result: Result<T, any Error>
            do { result = .success(try await work()) } catch { result = .failure(error) }
            continuation.yield(result)
            continuation.finish()
        }
        let alreadyCancelled = lock.withLock {
            cancelWork = { task.cancel() }
            exit = { await task.value }
            return cancelled
        }
        if alreadyCancelled { task.cancel() }

        let watch = Task.detached(priority: .utility) { [self] in
            while !lock.withLock({ ticks >= limit }) {
                guard (try? await sleep(Self.tick)) != nil else { return }
                lock.withLock { ticks += 1 }
            }
            continuation.yield(.failure(TimeLimitExceeded()))
            continuation.finish()
            task.cancel()
        }
        defer { watch.cancel() }

        for await result in stream { return try result.get() }
        // Only when the queue's own task is cancelled, which it never is.
        task.cancel()
        throw CancellationError()
    }
}
