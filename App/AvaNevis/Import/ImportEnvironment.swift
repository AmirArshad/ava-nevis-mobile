import Foundation
import Synchronization

/// What the Import tab takes from the system, so that tests and the debug host never need a
/// real file of another app.
struct ImportEnvironment: Sendable {
    /// Opens the access to a file of another app. False when there is nothing to close.
    var openAccess: @MainActor @Sendable (URL) -> Bool
    var closeAccess: @MainActor @Sendable (URL) -> Void
    /// Where the file has to come from. `nil` when it is on the device.
    var source: @Sendable (URL) async -> ImportState.Source?
    /// Returns once the whole file is on the device. Cancel the task to give up.
    var fetch: @Sendable (URL) async throws -> Void
    /// Asks for time in the background, and returns what gives it back.
    var holdTime: @MainActor @Sendable () -> @MainActor () -> Void
    /// Between a refusal by Photos and the second try.
    var pauseBeforeSecondTry: Duration = .seconds(2)

    static let live = ImportEnvironment(
        openAccess: { $0.startAccessingSecurityScopedResource() },
        closeAccess: { $0.stopAccessingSecurityScopedResource() },
        source: { await Self.source(of: $0) },
        fetch: { try await Self.coordinatedRead($0) },
        holdTime: {
            let time = BackgroundTime("Import a file")
            return { time.end() }
        }
    )

    /// Away from the main actor: the answer can come from another process.
    @concurrent private static func source(of file: URL) async -> ImportState.Source? {
        let values = try? file.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
        if values?.isUbiquitousItem == true {
            return values?.ubiquitousItemDownloadingStatus == .current ? nil : .iCloud
        }
        // Other services leave a file without its data.
        var facts = stat()
        guard stat(file.path(percentEncoded: false), &facts) == 0 else { return nil }
        return facts.st_flags & UInt32(SF_DATALESS) == 0 ? nil : .elsewhere
    }

    /// The system fetches what is missing before it grants the read.
    private static func coordinatedRead(_ file: URL) async throws {
        try await CancellableAnswer<Void>.wait { answer in
            nonisolated(unsafe) let coordinator = NSFileCoordinator()
            answer.onCancel { coordinator.cancel() }
            // It blocks its thread for as long as the download takes.
            DispatchQueue.global(qos: .userInitiated).async {
                var problem: NSError?
                coordinator.coordinate(readingItemAt: file, options: .withoutChanges, error: &problem) { _ in }
                answer.finish(problem.map { .failure($0) } ?? .success(()))
            }
        }
    }
}

/// Waits for something the system answers in its own time. Cancelling answers at once and
/// tells the system to stop, without waiting until it has.
final class CancellableAnswer<Value: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Value, any Error>?
        var stop: (@Sendable () -> Void)?
        var isCancelled = false
    }

    private let state = Mutex(State())

    static func wait(_ begin: (CancellableAnswer) -> Void) async throws -> Value {
        let answer = CancellableAnswer()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let isCancelled = answer.state.withLock { state in
                    if !state.isCancelled { state.continuation = continuation }
                    return state.isCancelled
                }
                if isCancelled { continuation.resume(throwing: CancellationError()) } else { begin(answer) }
            }
        } onCancel: {
            answer.cancel()
        }
    }

    /// How to tell the system to stop.
    func onCancel(_ stop: @escaping @Sendable () -> Void) {
        let isCancelled = state.withLock { state in
            if !state.isCancelled { state.stop = stop }
            return state.isCancelled
        }
        if isCancelled { stop() }
    }

    /// Only the first answer counts. - Returns: whether somebody was still waiting for it.
    @discardableResult
    func finish(_ result: Result<Value, any Error>) -> Bool {
        let continuation = state.withLock { state in
            state.stop = nil
            defer { state.continuation = nil }
            return state.continuation
        }
        continuation?.resume(with: result)
        return continuation != nil
    }

    private func cancel() {
        let stop = state.withLock { state in
            state.isCancelled = true
            defer { state.stop = nil }
            return state.stop
        }
        stop?()
        finish(.failure(CancellationError()))
    }
}
