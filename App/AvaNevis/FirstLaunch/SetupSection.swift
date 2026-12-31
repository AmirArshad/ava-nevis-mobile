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

    /// The chosen model in Settings. Apple's is not named as if it worked where it does not: the
    /// steps of the setup say the same.
    static func summaryModel(_ writer: SummaryWriter, apple: SummaryAvailability?) -> String {
        guard writer.downloadedModel == nil, let apple, apple != .ready else { return SummaryModels.name(writer) }
        return summaries(writer, wanted: nil, apple: apple, state: nil)
    }

    /// - Parameter hasRecordings: who has recorded needs no try-out, and the row in Settings counts it so.
    static func tryOut(_ state: TextState?, hasRecordings: Bool = false, device: String) -> String {
        state?.line(device: device) ?? (hasRecordings ? String(localized: "Done") : String(localized: "Not tried yet"))
    }
}

/// Which steps of the setup still have something to do. Pure.
struct SetupProgress: Equatable {
    /// `nil`: not known yet.
    var open: [SetupStep: Bool?]

    /// - Parameters:
    ///   - speech: what the page about the download shows.
    ///   - hasRecordings: who has recorded needs no try-out.
    ///   - summariesFit: whether a downloaded model can run here.
    init(
        language: String?, speech: SetupSpeech.Content, speakers: ModelID?, speakerState: ModelSetupState?, hasRecordings: Bool?,
        writer: SummaryWriter, writerState: ModelSetupState?, apple: SummaryAvailability?, summariesFit: Bool
    ) {
        let isSpeechOpen: Bool? = switch speech {
        case .checking: nil
        case .ready: false
        default: true
        }
        let areSpeakersOpen: Bool? = speakers == nil ? true : speakerState.map { !$0.isUsable }
        let areSummariesOpen: Bool? = if writer.downloadedModel != nil, summariesFit {
            writerState.map { !$0.isUsable }
        } else {
            // Where nothing can make summaries, nothing is left to do.
            apple.map { $0 != .ready && ($0 != .deviceNotEligible || summariesFit) }
        }
        open = [
            .language: language == nil, .speech: isSpeechOpen, .speakers: areSpeakersOpen,
            .tryOut: hasRecordings.map { !$0 }, .summaries: areSummariesOpen,
        ]
    }

    /// The value of the row in Settings.
    var line: String {
        let known = open.values.compactMap(\.self)
        guard known.count == SetupStep.allCases.count else { return String(localized: "Checking") }
        let done = known.count { !$0 }
        return done == known.count ? String(localized: "Done") : String(localized: "\(done) of \(known.count) done")
    }
}

/// What the row in Settings and its page know besides the models.
@MainActor
@Observable
final class SetupFacts {
    var apple: SummaryAvailability?
    private(set) var hasRecordings: Bool?

    /// Until the task is cancelled.
    func followLibrary(_ library: any RecordingLibrary) async {
        var isInDoubt = false
        for await change in await library.changes() {
            // Once there is one, only a delete or a read of everything anew can end that.
            if hasRecordings == true, !isInDoubt {
                switch change {
                case .deleted, .reloaded: break
                case .added, .updated, .recentlyDeletedChanged: continue
                }
            }
            // What cannot be read says nothing about it.
            do {
                hasRecordings = try await !library.recordings().isEmpty
                isInDoubt = false
            } catch { isInDoubt = true }
        }
    }
}

/// The steps of the first setup behind one row, first in Settings. For everybody: who skipped
/// them and who never saw them.
struct SetupSection: View {
    let assets: AssetStates
    /// Those Settings follows anyway.
    let models: [ModelSetupModel]
    let facts: SetupFacts
    @Environment(AppPreferences.self) private var preferences
    @Environment(\.summaryProbe) private var probe

    var body: some View {
        Section {
            NavigationLink { SetupOverview(assets: assets, models: models, facts: facts) } label: {
                ModelRow(name: String(localized: "Set up AvaNevis")) {
                    Text(verbatim: progress.line).foregroundStyle(AvaTheme.secondary).monospacedDigit()
                }
            }
            .modelRowLink()
        }
        .modifier(SetupFactsReader(facts: facts))
    }

    private var progress: SetupProgress {
        let speech = SetupSpeech(preferences.languages, table: preferences.table)
        let writer = preferences.summaryWriter
        return SetupProgress(
            language: preferences.languages.usual, speech: speech.content(speech.asset.flatMap { assets.states[$0] }, table: preferences.table),
            speakers: preferences.speakerModel, speakerState: models.state(of: preferences.speakerModel), hasRecordings: facts.hasRecordings,
            writer: writer, writerState: models.state(of: writer.downloadedModel), apple: facts.apple, summariesFit: probe.fit == .fits
        )
    }
}

/// The five steps with where each stands. Each opens its own page.
struct SetupOverview: View {
    let assets: AssetStates
    let models: [ModelSetupModel]
    let facts: SetupFacts
    @Environment(AppPreferences.self) private var preferences
    @Environment(AppServices.self) private var services
    @Environment(SettingsDependencies.self) private var dependencies

    var body: some View {
        Form {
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
                        value(SetupValue.tryOut(nil, hasRecordings: facts.hasRecordings == true, device: SettingsDependencies.deviceName))
                    }
                }
                row(.summaries, String(localized: "Summaries")) { value(summaries) }
            }
            .listRowBackground(AvaTheme.surface)
        }
        .settingsForm()
        .navigationTitle("Set up AvaNevis")
        .navigationBarTitleDisplayMode(.inline)
        .modifier(SetupFactsReader(facts: facts))
        // Settings follows them only while it is on screen itself.
        .task(id: asset) { if let asset { await assets.follow([asset], services: services, speech: dependencies.speech) } }
        .task {
            await withTaskGroup(of: Void.self) { group in
                for model in models { group.addTask { await model.observe(forRow: true) } }
            }
        }
    }

    private var asset: SpeechAsset? { SetupSpeech(preferences.languages, table: preferences.table).asset }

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
        return SetupValue.speakers(model, models.state(of: model), isChosen: preferences.speakerModel != nil)
    }

    private var summaries: String {
        let model = preferences.wantedSummaryModel ?? preferences.summaryWriter.downloadedModel
        return SetupValue.summaries(
            preferences.summaryWriter, wanted: preferences.wantedSummaryModel, apple: facts.apple, state: models.state(of: model)
        )
    }
}

@MainActor
private extension [ModelSetupModel] {
    func state(of model: ModelID?) -> ModelSetupState? { model.flatMap { id in first { $0.model == id }?.state } }
}

private struct SetupFactsReader: ViewModifier {
    let facts: SetupFacts
    @Environment(AppPreferences.self) private var preferences
    @Environment(AppServices.self) private var services
    @Environment(\.summaryProbe) private var probe
    @Environment(\.scenePhase) private var scenePhase

    private struct Question: Equatable {
        var isActive: Bool
        var language: String?
    }

    func body(content: Content) -> some View {
        content
            .task(id: Question(isActive: scenePhase == .active, language: preferences.languages.usual)) {
                let found = await probe.readApple(for: preferences.languages.usual, service: services.summaryService)
                if !Task.isCancelled { facts.apple = found }
            }
            .task { await facts.followLibrary(services.library) }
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
