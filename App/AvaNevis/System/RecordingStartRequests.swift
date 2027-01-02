import AVCore
import SwiftUI

/// The way from an intent to the Record screen. An intent puts a request here; the
/// Record screen takes it and goes through its normal start.
///
/// A request must never wait around and open the microphone when the user next looks
/// at the app. So one that nobody takes is withdrawn, one that waits for the unlock
/// expires, and every request is dropped when the user leaves the app.
@MainActor
@Observable
final class RecordingStartRequests {
    /// Each request knows what became of it, so that nobody takes the start of
    /// another request for their own.
    @MainActor
    final class Request: Identifiable {
        enum State {
            case waiting
            /// The app is locked. Nobody waits for the outcome any more.
            case waitingForUnlock(until: ContinuousClock.Instant)
            /// The Record screen has it.
            case taken
            /// The recorder opened this recording for it.
            case started(CaptureSessionID)
            /// The user cancelled it before it recorded.
            case cancelled
            /// The Record screen was busy with another start, or a recording was open.
            case declined
            /// Withdrawn, replaced, expired or left behind.
            case dropped
        }

        nonisolated let id = UUID()
        /// `nil` means the user's own setting.
        let audioOnly: Bool?
        fileprivate(set) var state = State.waiting

        fileprivate init(audioOnly: Bool?) { self.audioOnly = audioOnly }
    }

    /// What the Record screen made of a request.
    enum Answer: Equatable {
        case started(CaptureSessionID)
        /// It shows the reminder or asks for the microphone, or it explains a problem.
        case waiting
        case cancelled
        /// It did not act on the request.
        case declined
    }

    enum Submission {
        case accepted(Request)
        case waitsForUnlock
        /// An earlier start is still on its way.
        case alreadyStarting
        case needsSetup
    }

    /// Long enough for Face ID or the passcode, too short to be forgotten.
    static let unlockLimit = Duration.seconds(60)

    private(set) var pending: Request?
    /// Taken, and the Record screen has not finished with it.
    private var starting: Request?

    @ObservationIgnored private let access: @MainActor () -> RecordingStartAccess
    @ObservationIgnored private let now: @MainActor () -> ContinuousClock.Instant

    init(
        now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now },
        access: @escaping @MainActor () -> RecordingStartAccess = { .open }
    ) {
        self.now = now
        self.access = access
    }

    /// Between the wish to record and the answer of the Record screen, which may show a sheet.
    var isUnderWay: Bool { ready != nil || starting != nil }

    /// The request that may be carried out now. Read in a view body, it follows the
    /// lock and the start of the app.
    var ready: Request? {
        guard access() == .open, let pending, !isExpired(pending) else { return nil }
        return pending
    }

    // MARK: For the intent

    func submit(audioOnly: Bool?) -> Submission {
        if let pending, isExpired(pending) { drop() }
        let access = access()
        guard access != .needsSetup else { return .needsSetup }
        guard starting == nil else { return .alreadyStarting }
        if access == .locked {
            // The newest one counts: whoever asked before was told to unlock, not
            // that a recording runs.
            drop()
        } else if pending != nil {
            return .alreadyStarting
        }
        let request = Request(audioOnly: audioOnly)
        pending = request
        guard access == .locked else { return .accepted(request) }
        holdForUnlock(request)
        return .waitsForUnlock
    }

    /// The app may lock after a request came in: when it comes to the front, for example.
    func state(of request: Request) -> Request.State {
        if case .waiting = request.state, access() == .locked { holdForUnlock(request) }
        return request.state
    }

    /// - Returns: false when the request had been taken already.
    @discardableResult
    func withdraw(_ request: Request) -> Bool {
        guard pending === request else { return false }
        drop()
        return true
    }

    // MARK: For the Record screen

    /// Hands out the request once, and only while a start is allowed.
    func take() -> Request? {
        guard let request = ready else { return nil }
        pending = nil
        starting = request
        request.state = .taken
        return request
    }

    func finish(_ request: Request, _ answer: Answer) {
        if starting === request { starting = nil }
        switch answer {
        case .started(let session): request.state = .started(session)
        case .waiting: break
        case .cancelled: request.state = .cancelled
        case .declined: request.state = .declined
        }
    }

    // MARK: For the app

    /// The user left the app without unlocking it, or before the Record screen came up.
    func userLeftApp() { drop() }

    private func holdForUnlock(_ request: Request) {
        request.state = .waitingForUnlock(until: now() + Self.unlockLimit)
    }

    private func isExpired(_ request: Request) -> Bool {
        guard case .waitingForUnlock(let until) = request.state else { return false }
        return now() >= until
    }

    private func drop() {
        pending?.state = .dropped
        pending = nil
    }
}

extension View {
    /// Runs `start` for a start that was asked for by Siri, a shortcut, the Action
    /// Button or Control Center. Put it on the Record screen. `RecordingStartRequests`
    /// hands a request out only when nothing covers that screen.
    func onRecordingStartRequest(
        _ requests: RecordingStartRequests, start: @escaping @MainActor (_ audioOnly: Bool?) async -> RecordingStartRequests.Answer
    ) -> some View {
        modifier(RecordingStartRequestModifier(requests: requests, start: start))
    }
}

private struct RecordingStartRequestModifier: ViewModifier {
    let requests: RecordingStartRequests
    let start: @MainActor (Bool?) async -> RecordingStartRequests.Answer
    @Environment(\.scenePhase) private var scenePhase

    private struct Trigger: Equatable {
        var request: UUID?
        var isActive: Bool
    }

    func body(content: Content) -> some View {
        content.onChange(of: Trigger(request: requests.ready?.id, isActive: scenePhase == .active), initial: true) { _, now in
            guard now.isActive, let request = requests.take() else { return }
            Task { requests.finish(request, await start(request.audioOnly)) }
        }
    }
}
