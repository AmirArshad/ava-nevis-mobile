import AVCore
import SwiftUI

/// Where the first-launch flow is. It holds no download and starts none.
@MainActor
@Observable
final class FirstLaunchModel {
    enum Step: Hashable { case backup, languages }

    /// The steps after the first one, in the order they were opened.
    var path: [Step]
    /// The languages on the last step. Nothing is kept before "Done" or a download.
    var draft = LanguageSettings()
    private var hasProposed = false
    private let preferences: AppPreferences
    private let onFinished: @MainActor () -> Void

    init(preferences: AppPreferences, path: [Step] = [], onFinished: @escaping @MainActor () -> Void) {
        self.path = path
        self.preferences = preferences
        self.onFinished = onFinished
    }

    /// Goes on from the step on screen, answered or not. The backup question is
    /// left out when it was answered before.
    func next() {
        switch path.last {
        case nil: path.append(preferences.includeRecordingsInDeviceBackup == nil ? .backup : .languages)
        case .backup: path.append(.languages)
        case .languages: finish()
        }
    }

    /// The phone's languages, the first of them the usual one. Once: what is taken away
    /// stays away.
    func propose(_ preferred: [String] = Locale.preferredLanguages) {
        guard !hasProposed else { return }
        hasProposed = true
        draft = preferences.languages
        guard draft.languages.isEmpty, draft.kept == nil else { return }
        for language in LanguageNames.ofPhone(preferred, table: preferences.table) { draft.add(language) }
    }

    /// Keeps the languages on the screen.
    func keepLanguages() {
        if hasProposed, draft != preferences.languages { preferences.languages = draft }
    }

    /// Finishes from any step. What was not answered stays open in Settings.
    func finish() {
        guard !preferences.firstLaunchDone else { return }
        preferences.firstLaunchDone = true
        onFinished()
    }
}

/// Three short steps on first launch: what AvaNevis is, the backup question and
/// the languages the person speaks. Every step can be skipped.
struct FirstLaunchFlow: View {
    private let start: [FirstLaunchModel.Step]
    private let onFinished: @MainActor () -> Void
    @Environment(AppPreferences.self) private var preferences
    @Environment(SettingsDependencies.self) private var dependencies

    /// `onFinished` runs once, after `firstLaunchDone` was set.
    init(startingAt start: [FirstLaunchModel.Step] = [], onFinished: @escaping @MainActor () -> Void) {
        self.start = start
        self.onFinished = onFinished
    }

    var body: some View {
        FirstLaunchSteps(
            model: FirstLaunchModel(preferences: preferences, path: start, onFinished: onFinished),
            backup: BackupChoiceModel(backup: dependencies.backup, preferences: preferences)
        )
    }
}

private struct FirstLaunchSteps: View {
    @State var model: FirstLaunchModel
    @State var backup: BackupChoiceModel

    var body: some View {
        NavigationStack(path: $model.path) {
            WelcomeStep(model: model)
                .navigationDestination(for: FirstLaunchModel.Step.self) { step in
                    switch step {
                    case .backup: BackupStep(model: model, backup: backup)
                    case .languages: LanguagesStep(model: model)
                    }
                }
        }
        .background(AvaTheme.background)
        .interactiveDismissDisabled()
    }
}

private extension View {
    /// The one main button of a step, above the bottom edge.
    func stepButton(_ title: LocalizedStringKey, isMain: Bool = true, action: @escaping () -> Void) -> some View {
        safeAreaInset(edge: .bottom) {
            Button(title, action: action)
                .contentButton(isMain ? .primary : .secondary, minSize: RecordControls.soleSize, maxWidth: .infinity)
                .frame(maxWidth: AvaTheme.columnWidth)
                .padding()
                .frame(maxWidth: .infinity)
                .background(AvaTheme.background)
        }
    }

    func skipButton(_ model: FirstLaunchModel) -> some View {
        toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Skip setup") { model.finish() }
            }
        }
    }
}

private struct WelcomeStep: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.horizontalSizeClass) private var width
    let model: FirstLaunchModel
    private let device = SettingsDependencies.deviceName

    var body: some View {
        SetupPage {
            if !typeSize.isAccessibilitySize {
                BrandMark(size: 88, limit: 96)
                    .frame(maxWidth: .infinity)
                    .padding(.bottom, AvaTheme.inset)
            }
            point("mic", "It records what the microphone hears", "A room, a lecture, an interview or your own notes.")
            point("phone.down", "It can’t record other apps or calls", "The system doesn’t allow apps to record them on this \(device).")
            point("lock", "Your recordings stay on this \(device)", "Saved and transcribed here. Nothing is processed in the cloud. Next, choose whether device backups include them.")
        }
        .defaultScrollAnchor(typeSize.isAccessibilitySize ? .top : .center, for: .alignment)
        .id(typeSize)
        .scrollBounceBehavior(.basedOnSize)
        .navigationTitle("Welcome")
        .centredTitleWhenWide()
        .skipButton(model)
        .stepButton("Continue") { model.next() }
    }

    private func point(_ symbol: String, _ title: LocalizedStringKey, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: AvaTheme.inset) {
            Image(systemName: symbol).font(.title2).foregroundStyle(AvaTheme.accent).frame(minWidth: 32).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: AvaTheme.small) {
                Text(title).font(width == .regular ? AvaTheme.heading : .headline).foregroundStyle(AvaTheme.ink)
                Text(text).font(width == .regular ? .title3 : .body).foregroundStyle(AvaTheme.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct BackupStep: View {
    let model: FirstLaunchModel
    let backup: BackupChoiceModel
    private let device = SettingsDependencies.deviceName

    var body: some View {
        SetupPage {
            InfoCard(
                title: String(localized: "Include recordings in device backup?"),
                purpose: String(localized: "Backups can restore them if this \(device) is lost. With iCloud Backup on, they upload to your iCloud.")
            ) {
                Text("If excluded, they stay only on this \(device) and are lost with it.").foregroundStyle(AvaTheme.secondary)
                VStack(spacing: AvaTheme.groupGap) {
                    Button("Include recordings") { choose(true) }.contentButton(.secondary, maxWidth: .infinity)
                    Button("Keep out of backups") { choose(false) }.contentButton(.secondary, maxWidth: .infinity)
                }
                if let problem = backup.problem { StatusLine(text: problem, tone: .error) }
            }
            .disabled(backup.isApplying)
            VStack(alignment: .leading, spacing: AvaTheme.gap) {
                Text(BackupWording.neverIncluded)
                Text("Change this anytime in Settings. If you skip, the system includes recordings in backups.")
            }
            .font(.subheadline)
            .foregroundStyle(AvaTheme.secondary)
            Button("Decide later") { model.next() }.contentButton(.quiet)
        }
        .navigationTitle("Device backup")
        // A large title would be cut off. The question in the card says it in full.
        .centredTitleWhenWide(orLargeText: true)
        .skipButton(model)
    }

    private func choose(_ included: Bool) {
        // A problem is shown on this page only, so it stays. "Decide later" and Skip go on.
        Task { if await backup.choose(included), backup.problem == nil { model.next() } }
    }
}

/// The languages the person speaks and what they need. Nothing is downloaded here without a
/// tap on that download's own consent.
private struct LanguagesStep: View {
    @Bindable var model: FirstLaunchModel
    @Environment(AppServices.self) private var services
    @Environment(SettingsDependencies.self) private var dependencies
    @Environment(AppPreferences.self) private var preferences
    @State private var assets = AssetStates()
    @State private var setUp: Download?

    private struct Download: Identifiable {
        var asset: SpeechAsset
        var languages: [String]
        var id: SpeechAsset { asset }
    }

    private var needed: [(asset: SpeechAsset, languages: [String])] {
        LanguageDownloads.needed(model.draft, table: preferences.table)
    }

    var body: some View {
        let table = preferences.table
        let device = SettingsDependencies.deviceName
        Form {
            Group {
                LanguageSections(
                    settings: $model.draft, table: table, title: String(localized: "Which languages do you speak?"),
                    introduction: String(localized: "Transcription runs on this \(device).")
                )
                if !needed.isEmpty {
                    Section {
                        ForEach(needed, id: \.asset) { download in
                            Button {
                                // The languages are kept only once the download is agreed to.
                                setUp = Download(asset: download.asset, languages: download.languages)
                            } label: {
                                AssetRow(asset: download.asset, languages: download.languages, assets: assets)
                            }
                        }
                    } header: {
                        Text("Downloads").foregroundStyle(AvaTheme.secondary)
                    } footer: {
                        Text("Nothing is downloaded until you agree to it.").foregroundStyle(AvaTheme.secondary)
                    }
                }
            }
            .listRowBackground(AvaTheme.surface)
        }
        .settingsForm()
        .navigationTitle("Languages")
        .centredTitleWhenWide()
        .task {
            await preferences.readSystemLanguages(services.transcription)
            model.propose()
        }
        .task(id: needed.map(\.asset)) { await assets.follow(needed.map(\.asset), services: services, speech: dependencies.speech) }
        .sheet(item: $setUp) { download in
            NavigationStack {
                SpeechAssetScreen(asset: download.asset, languages: download.languages, onAgree: { model.keepLanguages() })
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { setUp = nil } } }
            }
        }
        .skipButton(model)
        .stepButton("Done") {
            model.keepLanguages()
            model.finish()
        }
    }
}
