import AVCore
import ActivityKit
import Foundation

/// Where the controller sends what it wants shown. `LiveActivitySink` is the real
/// one; tests use their own, because ActivityKit does not run in them.
@MainActor
protocol RecordingActivitySink {
    /// False when the user has turned Live Activities off for AvaNevis.
    var isEnabled: Bool { get }
    /// Activities that have not ended, also from an earlier run of the app.
    func openActivities() -> [String]
    func request(sessionID: CaptureSessionID, startedAt: Date, state: RecordingActivityState) throws -> String
    func update(_ id: String, to state: RecordingActivityState) async
    func end(_ id: String, with state: RecordingActivityState?, dismissal: RecordingActivityDismissal) async
}

enum RecordingActivityDismissal: Equatable {
    case immediate
    case after(TimeInterval)
    /// The system's own rule: up to four hours, or when the user removes it.
    case system
}

@MainActor
struct LiveActivitySink: RecordingActivitySink {
    private typealias RecordingActivity = Activity<RecordingActivityAttributes>

    var isEnabled: Bool { ActivityAuthorizationInfo().areActivitiesEnabled }

    /// Each change of `isEnabled` while the app runs.
    nonisolated static func enablementChanges() -> AsyncStream<Bool> {
        AsyncStream { continuation in
            let task = Task {
                for await isEnabled in ActivityAuthorizationInfo().activityEnablementUpdates {
                    continuation.yield(isEnabled)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func openActivities() -> [String] {
        RecordingActivity.activities.filter { [.active, .stale, .pending].contains($0.activityState) }.map(\.id)
    }

    func request(sessionID: CaptureSessionID, startedAt: Date, state: RecordingActivityState) throws -> String {
        try RecordingActivity.request(
            attributes: RecordingActivityAttributes(sessionID: sessionID.rawValue, startedAt: startedAt),
            content: Self.content(state)
        ).id
    }

    func update(_ id: String, to state: RecordingActivityState) async {
        await Self.send(state, to: id)
    }

    func end(_ id: String, with state: RecordingActivityState?, dismissal: RecordingActivityDismissal) async {
        let policy: ActivityUIDismissalPolicy = switch dismissal {
        case .immediate: .immediate
        case .after(let seconds): .after(.now + seconds)
        case .system: .default
        }
        await Self.finish(id, with: state, policy)
    }

    // `Activity` is not `Sendable`, so it is found and used in one place, away from
    // the main actor.

    @concurrent private nonisolated static func send(_ state: RecordingActivityState, to id: String) async {
        await activity(id)?.update(content(state))
    }

    @concurrent private nonisolated static func finish(
        _ id: String, with state: RecordingActivityState?, _ policy: ActivityUIDismissalPolicy
    ) async {
        await activity(id)?.end(state.map(content), dismissalPolicy: policy)
    }

    private nonisolated static func activity(_ id: String) -> RecordingActivity? {
        RecordingActivity.activities.first { $0.id == id }
    }

    private nonisolated static func content(_ state: RecordingActivityState) -> ActivityContent<RecordingActivityState> {
        ActivityContent(state: state, staleDate: state.staleDate)
    }
}
