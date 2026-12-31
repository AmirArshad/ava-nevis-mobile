import AVCore
import AVModels
import SwiftUI

/// The Settings tab, with its own navigation.
struct SettingsScreen: View {
    /// Opens what is folded away, for a look at the whole page.
    private let startsUnfolded: Bool
    /// The list of models to stand on at the start.
    @State private var path: [ModelList]
    @Environment(AppServices.self) private var services
    @Environment(SettingsDependencies.self) private var dependencies
    @Environment(AppPreferences.self) private var preferences

    init(startsUnfolded: Bool = false, opening: ModelList = .all) {
        self.startsUnfolded = startsUnfolded
        _path = State(initialValue: opening == .all ? [] : [opening])
    }

    var body: some View {
        NavigationStack(path: $path) {
            SettingsForm(
                speakers: ModelSetupModel(
                    model: ModelSetupModel.speakers, services: services, dependencies: dependencies, preferences: preferences
                ),
                nemotron: ModelSetupModel(
                    model: ModelCatalogue.speakersNemotron, services: services, dependencies: dependencies, preferences: preferences
                ),
                summaries: ModelCatalogue.summaryModels.map {
                    ModelSetupModel(model: $0, services: services, dependencies: dependencies, preferences: preferences)
                },
                backup: BackupChoiceModel(backup: dependencies.backup, preferences: preferences),
                exports: ExportsModel(storage: dependencies.storage),
                showsExports: startsUnfolded, showsPrivacy: startsUnfolded
            )
            .brandedTitle("Settings", spaceBelow: AvaTheme.gap)
            .navigationDestination(for: ModelList.self) { list in
                switch list {
                case .all: EmptyView()
                case .transcription: AllModelsScreen()
                case .speakers: SpeakerSetupScreen()
                case .summaries: SummaryModelScreen()
                }
            }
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

    /// Which models or language packs are on their way, before and now. Files change when one
    /// starts or ends. Hearing of one for the first time, as on opening, changes none.
    func refresh<Key: Hashable>(
        _ storage: any StorageReporting, after before: [Key: Bool], became now: [Key: Bool]
    ) async {
        guard now.contains(where: { key, isBusy in before[key].map { $0 != isBusy } ?? false }) else { return }
        await refresh(storage)
    }
}

private struct SettingsForm: View {
    @State var speakers: ModelSetupModel
    @State var nemotron: ModelSetupModel
    @State var summaries: [ModelSetupModel]
    @State var backup: BackupChoiceModel
    @State var exports: ExportsModel
    @State private var assets = AssetStates()
    @State private var setupFacts = SetupFacts()
    @State private var measured = StorageUsageModel()
    private var usage: StorageUsage? { measured.usage }
    @State private var exportsProblem = false
    @State var showsExports = false
    @State var showsPrivacy = false
    @Environment(SettingsDependencies.self) private var dependencies
    @Environment(AppPreferences.self) private var preferences
    @Environment(AppServices.self) private var services

    private var device: String { SettingsDependencies.deviceName }
    private var shown: [ModelSetupModel] { [speakers, nemotron] + summaries }

    var body: some View {
        Form {
            Group {
                SetupSection(assets: assets, models: shown, facts: setupFacts)
                transcription
                models
                if dependencies.canWorkInBackground { backgroundWork }
                deviceBackup
                storage
                privacy
                appearance
                about
            }
            .listRowBackground(AvaTheme.surface)
        }
        .settingsForm()
        .task { await preferences.readSystemLanguages(services.transcription) }
        .task(id: needed.map(\.asset)) { await assets.follow(needed.map(\.asset), services: services, speech: dependencies.speech) }
        .task {
            await withTaskGroup(of: Void.self) { group in
                for model in shown { group.addTask { await model.observe(forRow: true) } }
            }
        }
        .onChange(of: exportsProblem || exports.problem != nil) { _, failed in
            if failed { showsExports = true }
        }
        .onChange(of: assets.states.mapValues(\.isBusy)) { measure(after: $0, became: $1) }
        .onChange(of: busyModels) { measure(after: $0, became: $1) }
        .task {
            do { try await dependencies.storage.prepareExports() } catch { exportsProblem = true }
            await exports.load()
            await measured.refresh(dependencies.storage)
        }
    }

    /// Without those whose state has not been heard yet.
    private var modelStates: [ModelID: ModelSetupState] {
        Dictionary(shown.compactMap { model in model.state.map { (model.model, $0) } }, uniquingKeysWith: { first, _ in first })
    }

    private var busyModels: [ModelID: Bool] { modelStates.mapValues(\.isBusy) }

    private func measure<Key: Hashable>(after before: [Key: Bool], became now: [Key: Bool]) {
        Task { await measured.refresh(dependencies.storage, after: before, became: now) }
    }

    // MARK: Transcription

    private var needed: [(asset: SpeechAsset, languages: [String])] {
        LanguageDownloads.needed(preferences.languages, table: preferences.table)
    }

    private var transcription: some View {
        @Bindable var preferences = preferences
        let missing = needed.count { assets.states[$0.asset].map { !$0.isUsable } ?? false }
        return Section {
            Toggle("Record audio only", isOn: $preferences.recordAudioOnly).tint(AvaTheme.deep)
            NavigationLink { LanguagesScreen() } label: {
                ModelRow(name: String(localized: "Languages"), detail: downloadsNeeded(missing)) {
                    Text(verbatim: LanguageNames.summary(preferences.languages, table: preferences.table))
                        .foregroundStyle(AvaTheme.secondary)
                }
            }
            .modelRowLink()
        } header: { Text("Transcription").foregroundStyle(AvaTheme.secondary) }
    }

    private func downloadsNeeded(_ count: Int) -> String? {
        switch count {
        case 0: nil
        case 1: String(localized: "1 download needed")
        default: String(localized: "\(count) downloads needed")
        }
    }

    // MARK: Models

    private var models: some View {
        Section {
            NavigationLink { SpeakerSetupScreen() } label: { speakerRow }
                .modelRowLink()
            NavigationLink { SummaryModelScreen() } label: { summaryRow }
                .modelRowLink()
        } header: { Text("Models").foregroundStyle(AvaTheme.secondary) } footer: {
            Text("Nothing is downloaded until you agree to it.").foregroundStyle(AvaTheme.secondary)
        }
    }

    private var speakerChoice: SpeakerRow {
        SpeakerRow(
            chosen: preferences.speakerModel, wanted: preferences.wantedSpeakerModel,
            community: speakers.state, nemotron: nemotron.state
        )
    }

    private var chosenSpeakerModel: ModelSetupModel? {
        guard case .model(let id) = speakerChoice else { return nil }
        return id == ModelCatalogue.speakersNemotron ? nemotron : speakers
    }

    @ViewBuilder private var speakerRow: some View {
        let title = String(localized: "Find speakers")
        if let model = chosenSpeakerModel {
            chosenRow(title, model, name: SpeakerModels.name(model.model), isChosen: preferences.speakerModel == model.model)
        } else if speakerChoice == .chooseOne {
            markRow(title, MarkLine(
                symbol: "internaldrive", text: String(localized: "Choose a model"),
                symbolColor: AvaTheme.companion, textColor: AvaTheme.ink
            ))
        } else if speakerChoice == .checking {
            statusRow(title, String(localized: "Checking"), symbol: "hourglass")
        } else {
            statusRow(title, String(localized: "Not set up"), symbol: "arrow.down.circle")
        }
    }

    private var chosenSummaryModel: ModelSetupModel? {
        summaries.first { $0.model == preferences.summaryWriter.downloadedModel }
    }

    @ViewBuilder private var summaryRow: some View {
        let writer = preferences.summaryWriter
        if let chosen = chosenSummaryModel {
            chosenRow(String(localized: "Summary model"), chosen, name: SummaryModels.name(writer), isChosen: true)
        } else {
            ModelRow(name: String(localized: "Summary model")) {
                Text(verbatim: SetupValue.summaryModel(writer, apple: setupFacts.apple)).foregroundStyle(AvaTheme.secondary)
            }
        }
    }

    /// The chosen model by name once it can be used, and until then what is missing.
    @ViewBuilder private func chosenRow(_ title: String, _ model: ModelSetupModel, name: String, isChosen: Bool) -> some View {
        if model.state?.isUsable == true {
            ModelRow(name: title) { Text(verbatim: name).foregroundStyle(AvaTheme.secondary) }
        } else if model.state == .notInstalled, isChosen {
            ModelRow(name: title, detail: model.facts?.downloadBytes.map(ModelSetupPresentation.bytes)) {
                MarkLine.downloadNeeded.font(AvaTheme.metadata)
            }
        } else if model.state == .notInstalled, model.presentation?.title == nil {
            statusRow(title, String(localized: "Not set up"), symbol: "arrow.down.circle")
        } else if model.state == .notInstalled {
            markRow(title, .partly)
        } else if let state = model.state {
            ModelRow(name: title, state: state)
        } else {
            statusRow(title, String(localized: "Checking"), symbol: "hourglass")
        }
    }

    private func markRow(_ name: String, _ mark: MarkLine) -> some View {
        ModelRow(name: name) { mark.font(AvaTheme.metadata) }
    }

    private func statusRow(_ name: String, _ status: String, symbol: String) -> some View {
        ModelRow(name: name) { StatusLine(text: status, symbol: symbol).font(AvaTheme.metadata) }
    }

    // MARK: Background work

    private var backgroundWork: some View {
        @Bindable var preferences = preferences
        return Section {
            Toggle("Allow in background", isOn: $preferences.allowsBackgroundWork).tint(AvaTheme.deep)
                .accessibilityLabel("Allow transcription and summaries in background")
        } header: { Text("Transcription and summaries").foregroundStyle(AvaTheme.secondary) } footer: {
            Text("Transcription, speakers and Apple Intelligence summaries may continue when you leave AvaNevis, if the system allows. Downloaded summary models pause.")
                .foregroundStyle(AvaTheme.secondary)
        }
    }

    // MARK: Device backup

    private var deviceBackup: some View {
        Section {
            Toggle("Include recordings", isOn: Binding {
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
            size(String(localized: "Recordings"), usage?.recordings)
            NavigationLink { RecentlyDeletedScreen() } label: {
                if let usage, usage.recentlyDeleted == nil {
                    ModelRow(name: String(localized: "Recently Deleted")) {
                        Text("Could not be measured").foregroundStyle(AvaTheme.secondary)
                    }
                } else {
                    size(String(localized: "Recently Deleted"), usage?.recentlyDeleted)
                }
            }
            .modelRowLink()
            VStack(alignment: .leading, spacing: AvaTheme.small) {
                size(String(localized: "Downloaded models"), usage?.models)
                explanation(Text("The system stores Apple Speech packs, so they aren’t counted here."))
            }
            DisclosureGroup(isExpanded: $showsExports) { exportsContent } label: {
                // Who can open them is said here, so that it is read without unfolding anything.
                VStack(alignment: .leading, spacing: AvaTheme.small) {
                    size(String(localized: "Exports"), usage?.exports)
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

    private func size(_ name: String, _ bytes: Int64?) -> some View {
        ModelRow(name: name) {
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
                    Text(line).foregroundStyle(AvaTheme.secondary)
                }
            }
        } header: { Text("Privacy").foregroundStyle(AvaTheme.secondary) }
    }

    private var appearance: some View {
        @Bindable var preferences = preferences
        return Section {
            Picker("Appearance", selection: $preferences.look) {
                ForEach(AppLook.allCases) { Text($0.name).tag($0) }
            }
        }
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
            webPage("Privacy policy", WebPages.privacy)
            webPage("Support", WebPages.support)
            NavigationLink("Licences and credits") { LicencesScreen() }
        } header: { Text("About").foregroundStyle(AvaTheme.secondary) }
    }

    /// Opens in the browser. The app itself loads nothing.
    private func webPage(_ name: LocalizedStringKey, _ address: URL) -> some View {
        Link(destination: address) {
            HStack {
                Text(name).foregroundStyle(AvaTheme.ink)
                Spacer()
                Image(systemName: "arrow.up.right").foregroundStyle(AvaTheme.secondary).accessibilityHidden(true)
            }
            .contentShape(.rect)
        }
        .accessibilityHint("Opens in your browser")
    }
}

enum WebPages {
    static let privacy = URL(string: "https://avanevis.com/privacy.html")!
    static let support = URL(string: "https://avanevis.com/support.html")!
}

enum BackupWording {
    static func short(included: Bool, device: String) -> String {
        included
            ? String(localized: "Included in this \(device)’s backup. With iCloud Backup on, they upload to iCloud.")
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
