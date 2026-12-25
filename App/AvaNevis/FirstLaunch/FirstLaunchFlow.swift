import AVCore
import SwiftUI

/// Where the first-launch flow is. It holds no download and starts none.
@MainActor
@Observable
final class FirstLaunchModel {
    enum Step: Hashable { case backup, transcription }

    /// The steps after the first one, in the order they were opened.
    var path: [Step]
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
        case nil: path.append(preferences.includeRecordingsInDeviceBackup == nil ? .backup : .transcription)
        case .backup: path.append(.transcription)
        case .transcription: finish()
        }
    }

    /// Finishes from any step. What was not answered stays open in Settings.
    func finish() {
        guard !preferences.firstLaunchDone else { return }
        preferences.firstLaunchDone = true
        onFinished()
    }
}

/// Three short steps on first launch: what AvaNevis is, the backup question and
/// the choice of how to transcribe. Every step can be skipped.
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
                    case .transcription: TranscriptionStep(model: model)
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
            Group {
                if isMain {
                    Button(action: action) {
                        Text(title).frame(maxWidth: 508, minHeight: AvaTheme.target).foregroundStyle(AvaTheme.background)
                    }
                    .buttonStyle(.borderedProminent).tint(AvaTheme.accent)
                } else {
                    Button(action: action) {
                        Text(title).frame(maxWidth: 508, minHeight: AvaTheme.target).foregroundStyle(AvaTheme.ink)
                    }
                    .buttonStyle(.bordered)
                }
            }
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
                Image(systemName: "waveform")
                    .font(.largeTitle.scaled(by: 2))
                    .foregroundStyle(AvaTheme.accent)
                    .frame(maxWidth: .infinity)
                    .padding(.bottom, AvaTheme.inset)
                    .accessibilityHidden(true)
            }
            point("mic", "It records what the microphone hears", "A room, a lecture, an interview or your own notes.")
            point("phone.down", "It can’t record other apps or calls", "iOS keeps the sound of calls and other apps on the same \(device) away from every app.")
            point("lock", "Your recordings stay on this \(device)", "Recordings are saved and transcribed here. Nothing is processed in the cloud. You decide next whether your device backup includes them.")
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
                Text(title).font(width == .regular ? .title3.bold() : .headline).foregroundStyle(AvaTheme.ink)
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
                purpose: String(localized: "Include them, and a backup can bring them back if this \(device) is lost. With iCloud Backup on, they are uploaded to your iCloud.")
            ) {
                Text("Keep them out, and they exist only on this \(device). If it is lost, they are lost too.").foregroundStyle(AvaTheme.secondary)
                Button("Include recordings") { choose(true) }.cardButton()
                Button("Keep out of backups") { choose(false) }.cardButton()
                if let problem = backup.problem { StatusLine(text: problem, tone: .error) }
            }
            .disabled(backup.isApplying)
            Text(BackupWording.neverIncluded).foregroundStyle(AvaTheme.secondary)
            Text("You can change this in Settings. If you skip it, iOS includes recordings in the backup.")
                .foregroundStyle(AvaTheme.secondary)
            Button("Decide later") { model.next() }.frame(minHeight: AvaTheme.target)
        }
        .navigationTitle("Device backup")
        .centredTitleWhenWide()
        .skipButton(model)
    }

    private func choose(_ included: Bool) {
        Task { if await backup.choose(included) { model.next() } }
    }
}

private struct TranscriptionStep: View {
    let model: FirstLaunchModel
    @Environment(AppServices.self) private var services
    @Environment(SettingsDependencies.self) private var dependencies
    @Environment(AppPreferences.self) private var preferences

    var body: some View {
        let device = SettingsDependencies.deviceName
        SetupPage {
            Text("Choose how recordings become text. Both ways run on this \(device). You can also record now and decide later.")
                .foregroundStyle(AvaTheme.secondary)
            chosenLine
            SpeechSetup(model: SpeechLanguageModel(speech: dependencies.speech, deviceName: device)) {
                preferences.transcriptionEngine = .appleSpeech
            }
            Hairline()
            ParakeetSetup(model: ModelSetupModel(services: services, dependencies: dependencies, preferences: preferences)) {
                preferences.transcriptionEngine = .parakeetV3
            }
        }
        .navigationTitle("Transcription")
        .centredTitleWhenWide()
        // One button for both, so nobody has to find the way past the downloads.
        .stepButton(
            preferences.transcriptionEngine == nil ? "Decide later and record now" : "Done",
            isMain: preferences.transcriptionEngine != nil
        ) { model.finish() }
    }

    @ViewBuilder private var chosenLine: some View {
        switch preferences.transcriptionEngine {
        case .appleSpeech?: StatusLine(text: String(localized: "Apple Speech is chosen for new recordings."), tone: .success)
        case .parakeetV3?: StatusLine(text: String(localized: "Parakeet v3 is chosen for new recordings."), tone: .success)
        default: StatusLine(text: String(localized: "Recordings are saved and wait until you choose."), symbol: "clock")
        }
    }
}
