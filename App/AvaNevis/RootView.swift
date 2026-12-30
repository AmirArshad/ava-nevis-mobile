import AVCore
import SwiftUI

enum AppTab: Hashable {
    case record
    case importing
    case history
    case settings

    /// The symbol of the Library tab, which is `history` in code.
    static let librarySymbol = "rectangle.stack"
}

/// Record, Import, Library and Settings. Chat is added only on devices where a
/// model has qualified, so it is not here.
struct RootView: View {
    @Environment(AppPreferences.self) private var preferences
    @State private var tab = AppTab.record
    @State private var historyHost: HistoryHost?
    /// A page Record or a notification asked Library to open, and a token that makes
    /// Library start again on it.
    @State private var historyOpening: HistoryPage?
    @State private var historyToken = 0
    @Environment(AppServices.self) private var services
    @Environment(NeedsAttentionModel.self) private var attention
    @Environment(WaitingFilesModel.self) private var waiting: WaitingFilesModel?
    @Environment(SettingsDependencies.self) private var settings: SettingsDependencies?
    @Environment(RecordingStartRequests.self) private var startRequests: RecordingStartRequests?
    @Environment(ImportModel.self) private var imports: ImportModel?
    /// The model a tap on "Download ready" opens.
    @State private var notifiedModel: NotifiedModel?
    private let routes = NotificationRoutes.shared

    /// Not earlier: asked for in the app's own `init`, UIKit starts without the accent colour
    /// and the tab bar turns blue.
    init() { AvaTheme.setUpBarTitles() }

    var body: some View {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-DesignGallery") {
            DesignGallery()
        } else if HistoryDebugHost.isRequested {
            HistoryDebugHost()
        } else if let host = RecordDebugHost.requested {
            host
        } else if let host = ImportDebugHost.requested {
            host
        } else if SettingsDebugHost.isRequested {
            SettingsDebugHost()
        } else {
            tabs
        }
        #else
        tabs
        #endif
    }

    private var tabs: some View {
        TabView(selection: $tab) {
            Tab("Record", systemImage: "mic", value: AppTab.record) {
                RecordScreen()
            }
            Tab("Import", systemImage: "tray.and.arrow.down", value: AppTab.importing) {
                ImportScreen(openSettings: { tab = .settings })
            }
            .badge(waitingBadgeCount)
            Tab("Library", systemImage: AppTab.librarySymbol, value: AppTab.history) {
                HistoryScreen(page: historyOpening)
                    .id(historyToken)
                    .environment(historyHost)
            }
            // Only a number: what it counts is behind the app lock with the rest of Library.
            .badge(attention.count)
            Tab("Settings", systemImage: "gearshape", value: AppTab.settings) {
                SettingsScreen()
            }
        }
        // A sidebar on iPad, the tab bar on iPhone.
        .tabViewStyle(.sidebarAdaptable)
        .onAppear {
            if historyHost == nil { historyHost = makeHistoryHost() }
        }
        // A start asked for from outside the app is carried out by the Record screen.
        .onChange(of: startRequests?.ready?.id, initial: true) { _, request in
            if request != nil { tab = .record }
        }
        .onChange(of: waiting?.tabSwitchToken, initial: true) { _, token in
            if token != nil, waiting?.takeTabSwitch() == true { tab = .importing }
        }
        .onChange(of: imports?.recordingToOpen, initial: true) { _, id in
            // Not over another page the person went to during a long import.
            if id != nil, let id = imports?.takeRecordingToOpen(), tab == .importing { open(id) }
        }
        // A tap on a notification. A running recording goes on, as with a tap on a shared file's.
        .onChange(of: routes.ready, initial: true) { _, ready in
            if ready != nil, let destination = routes.take() { Task { await show(destination) } }
        }
        .sheet(item: $notifiedModel) { notified in
            NavigationStack {
                NotifiedModelPage(model: notified.id)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { notifiedModel = nil } } }
            }
        }
        .recoveryOffer(when: preferences.firstLaunchDone)
        .fullScreenCover(isPresented: firstLaunchShown) {
            FirstLaunchFlow(onFinished: { Task { await waiting?.actOnArrivals() } })
        }
        .onOpenRecording { open($0) }
    }

    private func open(_ id: RecordingID) { openLibrary(.recording(HistorySelection(id))) }

    private func openLibrary(_ page: HistoryPage?) {
        historyOpening = page
        historyToken += 1
        tab = .history
    }

    private func show(_ destination: NotificationDestination) async {
        switch await destination.resolved(library: services.library, models: services.models) {
        case .recording(let id): open(id)
        case .library: openLibrary(nil)
        case .queue: openLibrary(.queue)
        case .model(let id): notifiedModel = NotifiedModel(id: id)
        case .models: tab = .settings
        }
    }

    /// First launch is shown until it is finished or skipped. It sets
    /// `firstLaunchDone` itself.
    private var firstLaunchShown: Binding<Bool> {
        Binding { !preferences.firstLaunchDone } set: { _ in }
    }

    private var waitingBadgeCount: Int {
        guard let waiting else { return 0 }
        return WaitingFilesDisplay(
            files: waiting.files,
            isUnreadable: waiting.isUnreadable,
            alreadySaved: waiting.alreadySaved,
            isLocked: settings?.appLock.isLocked ?? false,
            excluding: imports?.currentSharedID
        ).badgeCount
    }

    /// What History asks the rest of the app for.
    private func makeHistoryHost() -> HistoryHost {
        HistoryHost(openModelSetup: { tab = .settings })
    }
}

private struct NotifiedModel: Identifiable {
    let id: ModelID
}
