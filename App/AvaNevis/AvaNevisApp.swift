import SwiftUI

@main
struct AvaNevisApp: App {
    @State private var preferences = AppPreferences()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            switch LiveServices.shared {
            case .success(let live):
                RootView()
                    .environment(live.services)
                    .environment(preferences)
                    .task { await live.launch(preferences: preferences) }
                    .onChange(of: scenePhase, initial: true) { _, phase in
                        Task { await live.sceneBecameActive(phase == .active) }
                    }
            case .failure(let error):
                // The app's own folders could not be opened. Nothing can be
                // recorded safely, so say so and show nothing else.
                ContentUnavailableView(
                    "AvaNevis cannot open its storage",
                    systemImage: "externaldrive.badge.exclamationmark",
                    description: Text(error.localizedDescription)
                )
            }
        }
    }
}
