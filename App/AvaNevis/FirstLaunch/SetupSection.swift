import AVCore
import AVModels
import SwiftUI

/// The short value of a step in Settings. Pure.
enum SetupValue {
    static var notSetUp: String { String(localized: "Not set up") }
    static var onDevice: String { String(localized: "On device") }

    /// - Parameter state: `nil`: not known yet.
    static func files(_ state: ModelSetupState?) -> String {
        switch state {
        case nil: String(localized: "Checking")
        case .ready?, .preparing?: onDevice
        case .notInstalled?, .removing?: notSetUp
        case .updateRequired?: String(localized: "Update required")
        case .waiting(let reason)?: QueueWording.download(reason)
        case .downloading(_, _, let fraction)?: QueueWording.percent(fraction)
        case .verifying?: String(localized: "Checking download…")
        case .failed?: QueueWording.downloadFailed
        }
    }

    static func speech(_ content: SetupSpeech.Content, _ state: ModelSetupState?) -> String {
        switch content {
        case .chooseLanguage: notSetUp
        case .checking: files(nil)
        case .unsupported: String(localized: "Not available")
        case .download, .ready: files(state)
        }
    }

    /// - Parameters:
    ///   - state: of the wanted or chosen model.
    ///   - isChosen: one is in use. Files alone do not find speakers.
    static func speakers(_ model: ModelID?, _ state: ModelSetupState?, isChosen: Bool) -> String {
        guard model != nil else { return notSetUp }
        return state?.isUsable == true && !isChosen ? String(localized: "Choose a model") : files(state)
    }

    static func summaries(_ writer: SummaryWriter, wanted: ModelID?, apple: SummaryAvailability?, state: ModelSetupState?) -> String {
        // The state is that of the download, where there is one.
        if wanted != nil || writer.downloadedModel != nil { return files(state) }
        return switch apple {
        case nil: files(nil)
        case .ready: onDevice
        case .turnedOff: String(localized: "Off")
        case .deviceNotEligible, .unsupportedLanguage: notSetUp
        default: String(localized: "Getting ready")
        }
    }

    static func tryOut(_ state: TextState?, device: String) -> String {
        state?.line(device: device) ?? String(localized: "Not tried yet")
    }
}

/// The steps of the first setup, each on its own, first in Settings. For everybody: who skipped
/// them and who never saw them.
struct SetupSection: View {
    let assets: AssetStates
    /// Of the models Settings follows anyway.
    let states: [ModelID: ModelSetupState]
    @Environment(AppPreferences.self) private var preferences
    @Environment(AppServices.self) private var services
    @Environment(\.summaryProbe) private var probe
    @Environment(\.scenePhase) private var scenePhase
    @State private var apple: SummaryAvailability?

    private struct Question: Equatable {
        var isActive: Bool
        var language: String?
    }

    var body: some View {
        Section {
            row(.language, String(localized: "Language")) {
                value(LanguageNames.summary(preferences.languages, table: preferences.table))
            }
            row(.speech, String(localized: "Transcription")) { value(speech) }
            row(.speakers, String(localized: "Find speakers")) { value(speakers) }
            row(.tryOut, String(localized: "Try recording")) {
                if let id = preferences.tryOutRecording {
                    TryOutValue(result: RecordingDetailModel(id: id, library: services.library, transcription: services.transcription)).id(id)
                } else {
                    value(SetupValue.tryOut(nil, device: SettingsDependencies.deviceName))
                }
            }
            row(.summaries, String(localized: "Summaries")) { value(summaries) }
        } header: { Text("Set up AvaNevis").foregroundStyle(AvaTheme.secondary) }
        .task(id: Question(isActive: scenePhase == .active, language: preferences.languages.usual)) {
            let found = await probe.readApple(for: preferences.languages.usual, service: services.summaryService)
            if !Task.isCancelled { apple = found }
        }
    }

    private func row(_ step: SetupStep, _ name: String, @ViewBuilder _ status: @escaping () -> some View) -> some View {
        NavigationLink { SetupStepPage(step: step) } label: { ModelRow(name: name, status: status) }.modelRowLink()
    }

    private func value(_ text: String) -> some View { Text(verbatim: text).foregroundStyle(AvaTheme.secondary).monospacedDigit() }

    private var speech: String {
        let speech = SetupSpeech(preferences.languages, table: preferences.table)
        let state = speech.asset.flatMap { assets.states[$0] }
        return SetupValue.speech(speech.content(state, table: preferences.table), state)
    }

    private var speakers: String {
        let model = preferences.wantedSpeakerModel ?? preferences.speakerModel
        return SetupValue.speakers(model, model.flatMap { states[$0] }, isChosen: preferences.speakerModel != nil)
    }

    private var summaries: String {
        let model = preferences.wantedSummaryModel ?? preferences.summaryWriter.downloadedModel
        return SetupValue.summaries(
            preferences.summaryWriter, wanted: preferences.wantedSummaryModel, apple: apple, state: model.flatMap { states[$0] }
        )
    }
}

/// What became of the try-out recording, while it is looked at.
private struct TryOutValue: View {
    @State var result: RecordingDetailModel
    @Environment(TextSetup.self) private var texts: TextSetup?

    var body: some View {
        Text(verbatim: SetupValue.tryOut(result.textState(texts), device: SettingsDependencies.deviceName))
            .foregroundStyle(AvaTheme.secondary)
            .monospacedDigit()
            .multilineTextAlignment(.trailing)
            .task { await result.run() }
    }
}

extension RecordingDetailModel {
    /// Where its text stands. `nil`: it is not read yet, or it was deleted.
    func textState(_ texts: TextSetup?) -> TextState? {
        guard let row else { return nil }
        let state = texts?.state(of: row.recording, job: row.job) ?? TextState(row.recording, job: row.job)
        return state == .ready && transcript?.segments.isEmpty == true ? .noSpeech : state
    }
}

extension TextState {
    /// Without the app's downloads, which previews do not follow.
    init(_ recording: Recording, job: TranscriptionJobState?) {
        if recording.audioOnly {
            self = .audioOnly
        } else if let job {
            self.init(job: job, wait: nil, download: nil)
        } else {
            self = switch recording.transcription {
            case .completed: .ready
            case .failed(TranscriptionStatus.audioOnlyCode, _): .audioOnly
            case .failed: .failed
            case .pending: .notStarted
            }
        }
    }
}
