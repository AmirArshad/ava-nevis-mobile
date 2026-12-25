import AVCore
import SwiftUI

enum AppTab: Hashable {
    case record
    case history
    case settings
}

/// The three tabs of the first version. Chat is added only on devices where a
/// model has qualified, so it is not here.
struct RootView: View {
    @Environment(AppPreferences.self) private var preferences
    @State private var tab = AppTab.record
    @State private var historyHost: HistoryHost?
    /// A recording Record asked History to open, and a token that makes History
    /// start again on it.
    @State private var historyOpening: HistorySelection?
    @State private var historyToken = 0
    @Environment(AppServices.self) private var services

    var body: some View {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-DesignGallery") {
            DesignGallery()
        } else if HistoryDebugHost.isRequested {
            HistoryDebugHost()
        } else if let host = RecordDebugHost.requested {
            host
        } else {
            tabs
        }
        #else
        tabs
        #endif
    }

    private var tabs: some View {
        TabView(selection: $tab) {
            Tab("Record", systemImage: "waveform", value: AppTab.record) {
                RecordScreen()
            }
            Tab("History", systemImage: "clock", value: AppTab.history) {
                HistoryScreen(selection: historyOpening)
                    .id(historyToken)
                    .environment(historyHost)
            }
            Tab("Settings", systemImage: "gearshape", value: AppTab.settings) {
                NotBuiltYetView(name: "Settings")
            }
        }
        .onAppear {
            if historyHost == nil { historyHost = makeHistoryHost() }
        }
        .recoveryOffer(when: preferences.firstLaunchDone || !firstLaunchExists)
        .onOpenRecording { id in
            historyOpening = HistorySelection(id)
            historyToken += 1
            tab = .history
        }
        .damagedCaptureCount { [damaged = LiveServices.damagedCaptureCount] in await damaged() }
    }

    /// The first-launch flow is not built yet, so nothing can collide with the
    /// recovery offer.
    private var firstLaunchExists: Bool { false }

    /// What History asks the rest of the app for.
    private func makeHistoryHost() -> HistoryHost {
        let preferences = preferences
        return HistoryHost(
            openModelSetup: { tab = .settings },
            preferredRequest: { await MainActor.run { preferences.transcriptionRequest } }
        )
    }
}

/// Stands in for a screen until it is built. It says so; it shows no sample data.
private struct NotBuiltYetView: View {
    let name: String

    var body: some View {
        NavigationStack {
            ContentUnavailableView(
                "\(name) is not built yet",
                systemImage: "hammer",
                description: Text("This screen arrives in a later step of the proof of concept.")
            )
            .background(Color(.background))
            .navigationTitle(name)
        }
    }
}
