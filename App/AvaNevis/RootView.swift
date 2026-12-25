import SwiftUI

/// The three tabs of the first version. Chat is added only on devices where a
/// model has qualified, so it is not here.
struct RootView: View {
    var body: some View {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-DesignGallery") {
            DesignGallery()
        } else {
            tabs
        }
        #else
        tabs
        #endif
    }

    private var tabs: some View {
        TabView {
            Tab("Record", systemImage: "waveform") {
                NotBuiltYetView(name: "Record")
            }
            Tab("History", systemImage: "clock") {
                NotBuiltYetView(name: "History")
            }
            Tab("Settings", systemImage: "gearshape") {
                NotBuiltYetView(name: "Settings")
            }
        }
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

#Preview {
    RootView()
}
