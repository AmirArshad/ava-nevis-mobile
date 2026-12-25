import SwiftUI

/// The way from an intent to the Record screen. An intent puts a request here; the
/// Record screen takes it and goes through its normal start.
///
/// A request that nobody takes is withdrawn. It must never wait around and open the
/// microphone when the user next looks at the app.
@MainActor
@Observable
final class RecordingStartRequests {
    struct Request: Equatable, Identifiable {
        let id = UUID()
        /// `nil` means the user's own setting.
        var audioOnly: Bool?
    }

    private(set) var pending: Request?

    func submit(audioOnly: Bool?) -> Request {
        let request = Request(audioOnly: audioOnly)
        pending = request
        return request
    }

    /// Hands out the request once.
    func take() -> Request? {
        defer { pending = nil }
        return pending
    }

    /// - Returns: false when the request had been taken already.
    func withdraw(_ request: Request) -> Bool {
        guard pending?.id == request.id else { return false }
        pending = nil
        return true
    }
}

extension View {
    /// Runs `start` for a start that was asked for by Siri, a shortcut, the Action
    /// Button or Control Center. Put it on the Record screen, inside whatever the app
    /// lock covers: it takes a request only while the screen is there and active.
    func onRecordingStartRequest(
        _ requests: RecordingStartRequests, start: @escaping @MainActor (_ audioOnly: Bool?) async -> Void
    ) -> some View {
        modifier(RecordingStartRequestModifier(requests: requests, start: start))
    }
}

private struct RecordingStartRequestModifier: ViewModifier {
    let requests: RecordingStartRequests
    let start: @MainActor (Bool?) async -> Void
    @Environment(\.scenePhase) private var scenePhase

    private struct Trigger: Equatable {
        var request: UUID?
        var isActive: Bool
    }

    func body(content: Content) -> some View {
        content.onChange(of: Trigger(request: requests.pending?.id, isActive: scenePhase == .active), initial: true) { _, now in
            guard now.isActive, let request = requests.take() else { return }
            Task { await start(request.audioOnly) }
        }
    }
}
