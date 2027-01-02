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
    /// A recording Record asked Library to open, and a token that makes Library
    /// start again on it.
    @State private var historyOpening: HistorySelection?
    @State private var historyToken = 0
    /// The list of models a notification asked Settings to open, and the same token for it.
    @State private var settingsOpening = ModelList.all
    @State private var settingsToken = 0
    @Environment(AppServices.self) private var services
    @Environment(NeedsAttentionModel.self) private var attention
    @Environment(WaitingFilesModel.self) private var waiting: WaitingFilesModel?
    @Environment(SettingsDependencies.self) private var settings: SettingsDependencies?
    @Environment(RecordingStartRequests.self) private var startRequests: RecordingStartRequests?
    @Environment(ImportModel.self) private var imports: ImportModel?
    /// The model a tap on "Download ready" opens.
    @State private var notifiedModel: NotifiedModel?
    /// The first setup's, whose try-out Record goes on to tell about.
    @State private var setupRecord: RecordModel?
    /// Destination chosen while finishing first launch, consumed once on cover dismissal.
    @State private var pendingSetupDestination: SetupDestination?
    @State private var didFinishSetup = false
    private let routes = NotificationRoutes.shared
    @Environment(\.scenePhase) private var scenePhase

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
        } else if let host = SetupDebugHost.requested {
            host
        } else if let host = TryOutDebugHost.requested {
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
                // The setup has the recorder until then.
                Group {
                    if preferences.firstLaunchDone {
                        RecordScreen(model: setupRecord)
                    } else {
                        AvaTheme.background.ignoresSafeArea()
                    }
                }
                .tint(nil)
            }
            Tab("Import", systemImage: "tray.and.arrow.down", value: AppTab.importing) {
                ImportScreen()
                    .tint(nil)
            }
            .badge(waitingBadgeCount)
            Tab("Library", systemImage: AppTab.librarySymbol, value: AppTab.history) {
                HistoryScreen(selection: historyOpening)
                    .id(historyToken)
                    .environment(historyHost)
                    .tint(nil)
            }
            // Only a number: what it counts is behind the app lock with the rest of Library.
            .badge(attention.count)
            Tab("Settings", systemImage: "gearshape", value: AppTab.settings) {
                SettingsScreen(opening: settingsOpening)
                    .id(settingsToken)
                    .tint(nil)
            }
        }
        // A sidebar on iPad, the tab bar on iPhone.
        .tabViewStyle(.sidebarAdaptable)
        // iOS 26 does not take the app's accent colour here: the selected tab was blue. For the
        // bar only (`tint(nil)` above): it would also colour the symbols in the pages' toolbars.
        .tint(AvaTheme.accent)
        .onAppear {
            if historyHost == nil { historyHost = makeHistoryHost() }
        }
        // A start asked for from outside the app is carried out by the Record screen.
        .onChange(of: startRequests?.ready?.id, initial: true) { _, request in
            if request != nil { tab = .record }
        }
        .onChange(of: waiting?.tabSwitchToken, initial: true) { _, token in
            guard SetupFinishRoute.canSwitchToImport(
                firstLaunchDone: preferences.firstLaunchDone,
                didFinishSetup: didFinishSetup
            ) else { return }
            if token != nil, waiting?.takeTabSwitch() == true { tab = .importing }
        }
        .onChange(of: imports?.recordingToOpen, initial: true) { _, id in
            // Not over another page the person went to during a long import.
            if id != nil, let id = imports?.takeRecordingToOpen(), tab == .importing { open(id) }
        }
        // A tap on a notification. A running recording goes on, as with a tap on a shared file's.
        // Only in the window in use: another one in the background may have a sheet open.
        .task(id: scenePhase == .active ? routes.ready : nil) {
            guard scenePhase == .active else { return }
            let page = await routes.takeWhenClear(resolved: { await $0.resolved(library: services.library, models: services.models) })
            if let page { show(page) }
        }
        .sheet(item: $notifiedModel) { notified in
            NavigationStack {
                NotifiedModelPage(model: notified.id)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { notifiedModel = nil } } }
            }
        }
        .recoveryOffer(when: preferences.firstLaunchDone)
        .fullScreenCover(isPresented: firstLaunchShown, onDismiss: handleSetupDismissed) {
            SetupScreen { record, destination in
                setupRecord = record
                pendingSetupDestination = destination
                didFinishSetup = true
            }
        }
        // For the whole life of the app: a try-out can also be stopped on the cover of the app
        // lock, or be recovered after the setup.
        .task {
            await TryOutLink(preferences: preferences, library: services.library, directories: services.directories).follow()
        }
        .onOpenRecording { open($0) }
    }

    private func handleSetupDismissed() {
        guard didFinishSetup else { return }
        let destination = pendingSetupDestination
        pendingSetupDestination = nil
        didFinishSetup = false
        let hasExternalStart = SetupFinishRoute.hasExternalStart(
            requestIsUnderWay: startRequests?.isUnderWay == true,
            recordControls: setupRecord?.display.controls,
            recordIsBeginning: setupRecord?.isBeginning == true
        )
        let route = SetupFinishRoute.resolve(destination: destination, hasExternalStart: hasExternalStart)
        if route.shouldClearTabSwitch {
            _ = waiting?.takeTabSwitch()
            if let waiting {
                Task { await waiting.acknowledgeArrivalsWithoutSwitching() }
            }
        }
        switch route.action {
        case .openLibrary(let selection):
            historyOpening = selection
            historyToken += 1
            tab = .history
        case .openImport:
            tab = .importing
        case .showRecord:
            tab = .record
        case .keepExternalStart:
            break
        }
        if route.shouldActOnArrivals {
            Task { await waiting?.actOnArrivals() }
        }
    }

    private func open(_ id: RecordingID) {
        historyOpening = HistorySelection(id)
        historyToken += 1
        tab = .history
    }

    /// Library goes there as it stands.
    private func goInLibrary(to page: HistoryPage?) {
        if historyHost == nil { historyHost = makeHistoryHost() }
        historyHost?.requested = HistoryHost.Request(page: page)
        tab = .history
    }

    private func show(_ destination: NotificationDestination) {
        switch destination {
        case .recording(let id): goInLibrary(to: .recording(HistorySelection(id)))
        case .library: goInLibrary(to: nil)
        case .queue: goInLibrary(to: .queue)
        case .model(let id): notifiedModel = NotifiedModel(id: id)
        case .models(let list):
            // Settings starts again: it can stand on any page.
            settingsOpening = list
            settingsToken += 1
            tab = .settings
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
