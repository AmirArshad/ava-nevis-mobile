import AVCore
import AVModels
import SwiftUI

/// The Settings tab, with its own navigation.
struct SettingsScreen: View {
    /// Opens what is folded away, for a look at the whole page.
    var startsUnfolded = false
    @Environment(AppServices.self) private var services
    @Environment(SettingsDependencies.self) private var dependencies
    @Environment(AppPreferences.self) private var preferences

    var body: some View {
        let device = SettingsDependencies.deviceName
        NavigationStack {
            SettingsForm(
                engines: EngineChoiceModel(transcription: services.transcription, preferences: preferences, deviceName: device),
                parakeet: ModelSetupModel(services: services, dependencies: dependencies, preferences: preferences),
                speakers: ModelSetupModel(
                    model: ModelSetupModel.speakers, services: services, dependencies: dependencies, preferences: preferences
                ),
                nemotron: ModelSetupModel(
                    model: ModelCatalogue.speakersNemotron, services: services, dependencies: dependencies, preferences: preferences
                ),
                summaries: ModelCatalogue.summaryModels.map {
                    ModelSetupModel(model: $0, services: services, dependencies: dependencies, preferences: preferences)
                },
                speech: SpeechLanguageModel(speech: dependencies.speech, deviceName: device),
                backup: BackupChoiceModel(backup: dependencies.backup, preferences: preferences),
                exports: ExportsModel(storage: dependencies.storage),
                showsExports: startsUnfolded, showsPrivacy: startsUnfolded
            )
            .brandedTitle("Settings", spaceBelow: AvaTheme.gap)
        }
    }
}

extension View {
    /// The app's background, and on a wide screen a readable width that still
    /// scrolls from edge to edge.
    func settingsForm() -> some View { modifier(ReadableForm()) }

    /// - Parameter orLargeText: also at accessibility sizes, for a title too long for one line.
    func centredTitleWhenWide(orLargeText: Bool = false) -> some View { modifier(CentredTitle(orLargeText: orLargeText)) }
}

/// A large title sits at the window's edge, away from a centred column. On a
/// wide screen the title goes into the bar.
private struct CentredTitle: ViewModifier {
    let orLargeText: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.horizontalSizeClass) private var width
    func body(content: Content) -> some View {
        content.navigationBarTitleDisplayMode(width == .regular || (orLargeText && typeSize.isAccessibilitySize) ? .inline : .automatic)
    }
}

private struct ReadableForm: ViewModifier {
    @State private var width: CGFloat = 0
    private static let readable = AvaTheme.columnWidth

    func body(content: Content) -> some View {
        content
            .contentMargins(.horizontal, width > Self.readable + 40 ? (width - Self.readable) / 2 : nil, for: .scrollContent)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .listSectionSpacing(AvaTheme.section)
            .scrollContentBackground(.hidden)
            .background(AvaTheme.background)
    }
}

/// What the app's folders take, measured when asked.
@MainActor
@Observable
final class StorageUsageModel {
    private(set) var usage: StorageUsage?
    @ObservationIgnored private let measuring = NewestAnswer()

    func refresh(_ storage: any StorageReporting) async {
        await measuring.ask { await storage.usage() } use: { usage = $0 }
    }
}

private struct SettingsForm: View {
    @State var engines: EngineChoiceModel
    @State var parakeet: ModelSetupModel
    @State var speakers: ModelSetupModel
    @State var nemotron: ModelSetupModel
    @State var summaries: [ModelSetupModel]
    @State var speech: SpeechLanguageModel
    @State var backup: BackupChoiceModel
    @State var exports: ExportsModel
    @State private var measured = StorageUsageModel()
    private var usage: StorageUsage? { measured.usage }
    @State private var exportsProblem = false
    @State var showsExports = false
    @State var showsPrivacy = false
    @Environment(SettingsDependencies.self) private var dependencies
    @Environment(AppPreferences.self) private var preferences

    private var device: String { SettingsDependencies.deviceName }

    var body: some View {
        Form {
            Group {
                transcription
                models
                deviceBackup
                storage
                privacy
                about
            }
            .listRowBackground(AvaTheme.surface)
        }
        .settingsForm()
        .task(id: [preferences.transcriptionEngine?.rawValue, preferences.transcriptionLanguage]) { await engines.load() }
        .task { await parakeet.observe() }
        .task { await speakers.observe() }
        .task { await nemotron.observe() }
        .task { await summaries[0].observe() }
        .task { await summaries[1].observe() }
        .task(id: preferences.transcriptionLanguage) { await speech.observe(preferences.transcriptionLanguage) }
        .onChange(of: exportsProblem || exports.problem != nil) { _, failed in
            if failed { showsExports = true }
        }
        .onChange(of: ModelNews(parakeet.state, engine: engines.availability[.parakeetV3])) { refresh(from: $0, to: $1) }
        .onChange(of: ModelNews(speakers.state)) { refresh(from: $0, to: $1) }
        .onChange(of: ModelNews(nemotron.state)) { refresh(from: $0, to: $1) }
        .onChange(of: ModelNews(summaries[0].state)) { refresh(from: $0, to: $1) }
        .onChange(of: ModelNews(summaries[1].state)) { refresh(from: $0, to: $1) }
        .onChange(of: ModelNews(speech.state, engine: engines.availability[.appleSpeech])) { refresh(from: $0, to: $1) }
        .task {
            do { try await dependencies.storage.prepareExports() } catch { exportsProblem = true }
            await exports.load()
            await measured.refresh(dependencies.storage)
        }
    }

    private func refresh(from old: ModelNews, to new: ModelNews) {
        guard new.needsReading(after: old) else { return }
        Task {
            await engines.load()
            await measured.refresh(dependencies.storage)
        }
    }

    // MARK: Transcription

    private var transcription: some View {
        @Bindable var preferences = preferences
        return Section {
            Toggle("Record audio only", isOn: $preferences.recordAudioOnly).tint(AvaTheme.deep)
            NavigationLink { EngineChoiceScreen() } label: {
                LabeledContent("Engine") {
                    Text(engines.chosen?.name ?? preferences.transcriptionEngine?.rawValue ?? String(localized: "Not chosen"))
                        .foregroundStyle(AvaTheme.secondary)
                }
            }
            NavigationLink { LanguageScreen(engine: preferences.transcriptionEngine) } label: {
                LabeledContent("Language") { Text(LanguageNames.value(of: preferences)).foregroundStyle(AvaTheme.secondary) }
            }
            if let message = engines.unsupportedLanguageMessage { StatusLine(text: message, tone: .warning) }
        } header: { Text("Transcription").foregroundStyle(AvaTheme.secondary) } footer: {
            Text(engines.summary).foregroundStyle(AvaTheme.secondary)
        }
    }

    // MARK: Models

    private var models: some View {
        Section {
            NavigationLink { ModelSetupScreen(engine: .appleSpeech) } label: { speechRow }
            NavigationLink { ModelSetupScreen(engine: .parakeetV3) } label: { downloadRow(String(localized: "Parakeet v3"), parakeet) }
            NavigationLink { SpeakerSetupScreen() } label: {
                chosenRow(
                    String(localized: "Find speakers"), preferences.speakerModel == ModelCatalogue.speakersNemotron ? nemotron : speakers,
                    name: SpeakerModels.name(preferences.speakerModel)
                )
            }
            NavigationLink { SummaryModelScreen() } label: { summaryRow }
        } header: { Text("Models").foregroundStyle(AvaTheme.secondary) } footer: {
            Text("Nothing is downloaded until you agree to it.").foregroundStyle(AvaTheme.secondary)
        }
    }

    @ViewBuilder private var summaryRow: some View {
        let writer = preferences.summaryWriter
        if let chosen = summaries.first(where: { $0.model == writer.downloadedModel }) {
            chosenRow(String(localized: "Summary model"), chosen, name: SummaryModels.name(writer))
        } else {
            ModelRow(name: String(localized: "Summary model")) {
                Text(verbatim: SummaryModels.name(writer)).foregroundStyle(AvaTheme.secondary)
            }
        }
    }

    /// The chosen model by name once it can be used, and until then what is missing.
    @ViewBuilder private func chosenRow(_ title: String, _ model: ModelSetupModel, name: String) -> some View {
        if model.state?.isUsable == true {
            ModelRow(name: title) { Text(verbatim: name).foregroundStyle(AvaTheme.secondary) }
        } else if model.state == .notInstalled, model.presentation?.title == nil {
            statusRow(title, String(localized: "Not set up"), symbol: "arrow.down.circle")
        } else {
            downloadRow(title, model)
        }
    }

    @ViewBuilder private func downloadRow(_ name: String, _ model: ModelSetupModel) -> some View {
        if model.presentation?.title != nil, model.state == .notInstalled {
            statusRow(name, String(localized: "Partly downloaded"), symbol: "arrow.down.circle.dotted")
        } else if let state = model.state {
            ModelRow(name: name, state: state)
        } else {
            statusRow(name, String(localized: "Checking"), symbol: "hourglass")
        }
    }

    @ViewBuilder private var speechRow: some View {
        if !speech.isDeviceSupported {
            statusRow(String(localized: "Apple Speech"), String(localized: "Not available on this \(device)"), symbol: "xmark.circle")
        } else if let language = preferences.transcriptionLanguage {
            if speech.isUnsupported {
                statusRow(String(localized: "Apple Speech"), String(localized: "Doesn’t support \(LanguageNames.name(language))"), symbol: "xmark.circle")
            } else if let state = speech.state {
                ModelRow(name: speech.descriptor?.name ?? String(localized: "Apple Speech"), state: state)
            } else {
                statusRow(String(localized: "Apple Speech"), String(localized: "Checking"), symbol: "hourglass")
            }
        } else {
            statusRow(String(localized: "Apple Speech"), String(localized: "Choose a language"), symbol: "globe")
        }
    }

    private func statusRow(_ name: String, _ status: String, symbol: String) -> some View {
        ModelRow(name: name) { StatusLine(text: status, symbol: symbol).font(AvaTheme.metadata) }
    }

    // MARK: Device backup

    private var deviceBackup: some View {
        Section {
            Toggle("Include recordings in device backup", isOn: Binding {
                backup.isIncluded
            } set: { included in
                Task { await backup.choose(included) }
            })
            .tint(AvaTheme.deep)
            .disabled(backup.isApplying)
            if let problem = backup.problem { StatusLine(text: problem, tone: .error) }
        } header: { Text("Device backup").foregroundStyle(AvaTheme.secondary) } footer: {
            VStack(alignment: .leading, spacing: AvaTheme.gap) {
                Text(backup.isAnswered ? BackupWording.short(included: backup.isIncluded, device: device) : BackupWording.unanswered)
                Text(BackupWording.neverIncluded)
            }
            .foregroundStyle(AvaTheme.secondary)
        }
    }

    // MARK: Storage

    private var storage: some View {
        Section {
            size("Recordings", usage?.recordings)
            NavigationLink { RecentlyDeletedScreen() } label: {
                if let usage, usage.recentlyDeleted == nil {
                    LabeledContent("Recently Deleted") { Text("Could not be measured").foregroundStyle(AvaTheme.secondary) }
                } else {
                    size("Recently Deleted", usage?.recentlyDeleted)
                }
            }
            VStack(alignment: .leading, spacing: AvaTheme.small) {
                size("Downloaded models", usage?.models)
                explanation(Text("The system stores Apple Speech packs, so they aren’t counted here."))
            }
            DisclosureGroup(isExpanded: $showsExports) { exportsContent } label: {
                // Who can open them is said here, so that it is read without unfolding anything.
                VStack(alignment: .leading, spacing: AvaTheme.small) {
                    size("Exports", usage?.exports)
                    explanation(Text("Anyone using this \(device) can open them. The app lock doesn’t cover them, and they follow this \(device)’s backup, not the choice above."))
                }
            }
            if exportsProblem {
                StatusLine(text: String(localized: "Could not create Exports folder. It appears on your first export."), tone: .warning)
            }
            if let problem = exports.problem { StatusLine(text: problem, tone: .error) }
        } header: { Text("Recordings and storage").foregroundStyle(AvaTheme.secondary) }
    }

    @ViewBuilder private var exportsContent: some View {
        VStack(alignment: .leading, spacing: AvaTheme.small) {
            Text("Find your exports")
            Text("Open Files, then On My \(device), AvaNevis, Exports.")
                .font(.subheadline).foregroundStyle(AvaTheme.secondary)
        }
        if exports.canDelete {
            Button("Delete exported files", role: .destructive) { Task { await exports.ask() } }
                .foregroundStyle(AvaTheme.recording)
                .confirmationDialog("Delete exported files?", isPresented: $exports.isAsking, titleVisibility: .visible) {
                    Button("Delete exported files", role: .destructive) {
                        Task {
                            await exports.delete()
                            await measured.refresh(dependencies.storage)
                        }
                    }
                } message: { Text(exports.question) }
        }
    }

    private func explanation(_ text: Text) -> some View {
        text.font(.footnote).foregroundStyle(AvaTheme.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func size(_ label: LocalizedStringKey, _ bytes: Int64?) -> some View {
        LabeledContent(label) {
            if let bytes { Text(bytes, format: .byteCount(style: .file)).monospacedDigit().foregroundStyle(AvaTheme.secondary) }
            else { ProgressView().accessibilityLabel("Measuring") }
        }
    }

    // MARK: Privacy and About

    private var privacy: some View {
        Section {
            AppLockSetting(lock: dependencies.appLock)
            explanation(Text("When the lock is on, AvaNevis locks after \(Int(AppLockController.gracePeriod.components.seconds)) seconds away. Recording continues while locked."))
            DisclosureGroup("What happens to your recordings", isExpanded: $showsPrivacy) {
                ForEach(PrivacyWording.lines(device: device), id: \.self) { line in
                    Label(line, systemImage: "checkmark").foregroundStyle(AvaTheme.secondary)
                }
            }
        } header: { Text("Privacy").foregroundStyle(AvaTheme.secondary) }
    }

    private var about: some View {
        Section {
            LabeledContent {
                Text(AppVersion.text).foregroundStyle(AvaTheme.secondary)
            } label: {
                HStack(spacing: AvaTheme.gap) {
                    BrandMark(size: 24)
                    Text(verbatim: "AvaNevis")
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Version")
            .accessibilityValue(AppVersion.text)
            NavigationLink("Licences and credits") { LicencesScreen() }
        } header: { Text("About").foregroundStyle(AvaTheme.secondary) } footer: {
            Text("This is a proof of concept, not a release. Keep a copy of recordings you can’t lose.")
                .foregroundStyle(AvaTheme.secondary)
        }
    }
}

enum BackupWording {
    static func short(included: Bool, device: String) -> String {
        included
            ? String(localized: "Included in this \(device)’s backup. With iCloud Backup on, they upload to your iCloud.")
            : String(localized: "Kept only on this \(device). If it’s lost, they’re lost too.")
    }

    static var unanswered: String {
        String(localized: "Not chosen yet. Until you choose, the system includes recordings in backups.")
    }

    static var neverIncluded: String { String(localized: "Models and unfinished recordings are never backed up.") }
}

enum PrivacyWording {
    static func lines(device: String) -> [String] {
        [
            String(localized: "Recording and transcription happen on this \(device). Nothing is processed in the cloud."),
            String(localized: "No analytics, no telemetry and no background uploads."),
            String(localized: "Network is used only for model downloads you start. The system updates installed Apple Speech packs automatically."),
        ]
    }
}

enum AppVersion {
    static var text: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }
}

/// The toggle follows the lock: it moves only after a successful authentication.
struct AppLockSetting: View {
    let lock: AppLockController

    var body: some View {
        Toggle(isOn: Binding { lock.isEnabled } set: { on in
            if on { Task { await lock.enable() } } else { lock.disable() }
        }) {
            switch lock.method {
            case .biometrics(let name): Text("Lock with \(name)")
            case .passcodeOnly, .none: Text("Lock with passcode")
            }
        }
        .tint(AvaTheme.deep)
        .disabled(lock.isAuthenticating || (lock.method == .none && !lock.isEnabled))
        switch lock.method {
        case .biometrics:
            EmptyView()
        case .passcodeOnly:
            Text("Face ID and Touch ID aren’t available, so the lock uses the device passcode.")
                .font(.footnote).foregroundStyle(AvaTheme.secondary)
        case .none:
            Text("Needs a device passcode. Set one in Settings first.")
                .font(.footnote).foregroundStyle(AvaTheme.secondary)
        }
        if let message = lock.message { StatusLine(text: message, tone: .warning) }
    }
}
