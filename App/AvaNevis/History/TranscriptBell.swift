import SwiftUI

/// The quiet offer to be told when a recording's text is there, only while the system was
/// never asked. Nothing asks before the tap.
struct TranscriptBell: View {
    /// Only for a transcript that is agreed to and on its way.
    static func isWaiting(_ state: TextState) -> Bool {
        switch state {
        case .waitingForDownload, .downloading, .checkingDownload, .waiting, .preparing, .transcribing: true
        default: false
        }
    }

    var system = RecordEnvironment.live
    @Environment(\.scenePhase) private var scenePhase
    @State private var canAsk = false

    var body: some View {
        VStack(spacing: 0) {
            if canAsk {
                Button("Notify me when the transcript is ready", systemImage: "bell") {
                    Task {
                        _ = await system.requestNotifications()
                        canAsk = await system.canAskForNotifications()
                    }
                }
                .contentButton(.quiet)
                .font(.subheadline)
            }
        }
        // Again after a visit to Settings or another page that asked.
        .task(id: scenePhase) { canAsk = await system.canAskForNotifications() }
    }
}
