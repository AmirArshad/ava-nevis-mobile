#if DEBUG
import AVCore
import SwiftUI

/// Shows one scripted screen. Launch with `-SettingsPreview <page>`; the root
/// view must return this host when `SettingsDebugHost.isRequested`.
struct SettingsDebugHost: View {
    enum Page: String, CaseIterable {
        case settings, engines, languages, persian, licences
        case consent, storage, waiting, downloading, verifying, preparing, failed, partial, ready, update, updatepartial
        case speech, speechlanguage, speechprogress, speechready
        case firstlaunch, firstbackup, firstchoice
        case lock, lockrecording
        /// Unlocks once, with a sheet open. Leave for 15 seconds and return.
        case lockreturn
    }

    static var isRequested: Bool { ProcessInfo.processInfo.arguments.contains("-SettingsPreview") }

    private let page: Page
    @State private var script: SettingsScript
    @State private var attention: NeedsAttentionModel
    @State private var finished = false

    init(page: Page? = nil) {
        let page = page ?? UserDefaults.standard.string(forKey: "SettingsPreview").flatMap(Page.init) ?? .settings
        self.page = page
        let script = Self.script(page)
        _script = State(initialValue: script)
        _attention = State(initialValue: NeedsAttentionModel(services: script.services))
    }

    var body: some View {
        content
            .environment(script.preferences)
            .environment(script.services)
            .environment(script.dependencies)
            .environment(attention)
            .tint(AvaTheme.accent)
    }

    @ViewBuilder private var content: some View {
        switch page {
        case .settings, .persian:
            TabView(selection: .constant(2)) {
                Tab("Record", systemImage: "mic", value: 0) { Color(.background) }
                Tab("History", systemImage: "clock.arrow.circlepath", value: 1) { Color(.background) }
                Tab("Settings", systemImage: "gearshape", value: 2) { SettingsScreen() }
            }
        case .engines: NavigationStack { ModelSetupScreen() }
        case .languages: NavigationStack { LanguageScreen(engine: nil) }
        case .licences: NavigationStack { LicencesScreen() }
        case .speech, .speechlanguage, .speechprogress, .speechready:
            NavigationStack { ModelSetupScreen(engine: .appleSpeech) }
        case .firstlaunch, .firstbackup, .firstchoice:
            if finished { SettingsScreen() } else {
                FirstLaunchFlow(startingAt: page == .firstbackup ? [.backup] : page == .firstchoice ? [.transcription] : []) {
                    finished = true
                }
            }
        case .lock, .lockrecording: SettingsScreen().appLock()
        case .lockreturn:
            SettingsScreen()
                .sheet(isPresented: .constant(true)) { Text("Private text in a sheet").font(.title) }
                .appLock()
        default: NavigationStack { ModelSetupScreen(engine: .parakeetV3) }
        }
    }

    private static func script(_ page: Page) -> SettingsScript {
        let total: Int64 = 632_169_729
        let received: Int64 = 187_400_000
        switch page {
        case .settings, .engines, .languages, .licences, .firstlaunch, .firstbackup:
            return SettingsScript()
        case .firstchoice:
            return SettingsScript { $0.transcriptionLanguage = "en-GB" }
        case .persian:
            return SettingsScript(models: ScriptedModelStore(.ready)) {
                $0.transcriptionEngine = .parakeetV3
                $0.transcriptionLanguage = "fa"
            }
        case .consent: return SettingsScript()
        case .storage: return SettingsScript(storage: ScriptedStorage(free: 640_000_000))
        case .waiting: return SettingsScript(models: ScriptedModelStore(.waiting(.waitingForWiFi)))
        case .downloading:
            return SettingsScript(models: ScriptedModelStore(
                .downloading(receivedBytes: received, totalBytes: total, fraction: Double(received) / Double(total))
            ))
        case .verifying: return SettingsScript(models: ScriptedModelStore(.verifying))
        case .preparing: return SettingsScript(models: ScriptedModelStore(.preparing))
        case .failed:
            return SettingsScript(models: ScriptedModelStore(
                .failed(code: "MODEL_DOWNLOAD_FAILED",
                        message: "The download stopped: the source could not be reached. What has arrived is kept. Try again to continue."),
                staged: received
            ))
        case .partial: return SettingsScript(models: ScriptedModelStore(staged: received))
        case .ready: return SettingsScript(models: ScriptedModelStore(.ready))
        case .update: return SettingsScript(models: ScriptedModelStore(.updateRequired))
        case .updatepartial: return SettingsScript(models: ScriptedModelStore(.updateRequired, staged: received))
        case .speech: return SettingsScript { $0.transcriptionLanguage = "en-GB" }
        case .speechlanguage: return SettingsScript()
        case .speechprogress:
            return SettingsScript(speech: ScriptedSpeech(.downloading(receivedBytes: 0, totalBytes: nil, fraction: 0.42))) {
                $0.transcriptionLanguage = "en-GB"
            }
        case .speechready:
            return SettingsScript(speech: ScriptedSpeech(.ready)) { $0.transcriptionLanguage = "en-GB" }
        case .lock:
            return SettingsScript { $0.appLockEnabled = true }
        case .lockreturn:
            return SettingsScript(authenticator: ScriptedAuthenticator(answers: [.success])) { $0.appLockEnabled = true }
        case .lockrecording:
            return SettingsScript(recorder: RecorderStatus(
                phase: .recording, sessionID: CaptureSessionID(), startedAt: .now, capturedDuration: 754, audioArriving: true
            )) { $0.appLockEnabled = true }
        }
    }
}

#Preview("Settings") { SettingsDebugHost(page: .settings) }
#Preview("Consent") { SettingsDebugHost(page: .consent) }
#Preview("Downloading") { SettingsDebugHost(page: .downloading) }
#Preview("Failed") { SettingsDebugHost(page: .failed) }
#Preview("Partly downloaded") { SettingsDebugHost(page: .partial) }
#Preview("Update required") { SettingsDebugHost(page: .update) }
#Preview("Language pack") { SettingsDebugHost(page: .speech) }
#Preview("First launch") { SettingsDebugHost(page: .firstlaunch) }
#endif
