import AVCore
import AVModels
import Foundation
import SwiftUI

// Which model writes summaries and which finds speakers: what is offered, what is chosen
// and what may be removed. Nearly no views, so that it is tested without them.

/// The models that write summaries, as people see them.
enum SummaryModels {
    static let writers: [SummaryWriter] = [.apple] + ModelCatalogue.summaryModels.map(SummaryWriter.downloaded)

    private static let catalogue = try? ModelCatalogue.bundled()

    static func name(_ writer: SummaryWriter) -> String {
        guard let id = writer.downloadedModel else { return "Apple Intelligence" }
        return catalogue?[id]?.name ?? String(localized: "Summary model")
    }

    static func size(_ id: ModelID) -> Int64? { catalogue?[id]?.totalSizeBytes }

    /// What leads the row of a downloaded model: why one would take it, and its size. The
    /// name stands below. The system's model has only its name, and this says what it costs.
    static func lead(_ writer: SummaryWriter) -> String {
        guard let id = writer.downloadedModel else { return String(localized: "No download needed") }
        let reason = id == ModelCatalogue.summaryGemma
            ? String(localized: "Better for Persian") : String(localized: "Smaller download")
        return ModelChoices.line(reason, size(id))
    }

    /// The downloads, the one that fits the language first.
    static func ordered(for language: String?) -> [ModelID] {
        let persian = language.map(LanguageNames.base) == "fa"
        return persian
            ? [ModelCatalogue.summaryGemma, ModelCatalogue.summaryBonsai]
            : [ModelCatalogue.summaryBonsai, ModelCatalogue.summaryGemma]
    }

    /// Why no downloaded model is offered here. `nil` when they are.
    @MainActor
    static func explanation(_ fit: SummaryModelFit) -> String? {
        let device = HistoryText.device
        return switch fit {
        case .fits: nil
        case .tooLittleMemory: String(localized: "This \(device) doesn’t have enough memory to run downloaded summary models.")
        case .unknown:
            String(localized: "Couldn’t check this \(device)’s memory, so downloaded summary models aren’t offered.")
        }
    }

    /// Whether the system's model can be chosen here. It has no answer without a recording,
    /// so this asks about one that does not exist: what speaks of the recording means yes.
    static func isAppleAvailable(_ service: any SummaryService) async -> Bool {
        await appleProblem(service) == nil
    }

    static func appleProblem(_ service: any SummaryService) async -> SummaryAvailability? {
        switch await service.availability(for: RecordingID("no-recording"), with: .apple) {
        case .deviceNotEligible: .deviceNotEligible
        case .turnedOff: .turnedOff
        case .notReady: .notReady
        case .ready, .needsSetup, .tooLittleMemory, .unsupportedLanguage, .tooLittleSpeech: nil
        }
    }
}

/// The models that find speakers, as people see them.
enum SpeakerModels {
    static let all = [ModelCatalogue.speakers, ModelCatalogue.speakersNemotron]

    static func name(_ id: ModelID) -> String {
        id == ModelCatalogue.speakersNemotron ? "Nemotron 3" : "Community-1"
    }

    /// The one for somebody who has none: nobody should have to compare models they do not know.
    static let recommended = ModelCatalogue.speakersNemotron
    /// In the order the list of them has.
    static let offered = [recommended, ModelCatalogue.speakers]

    /// The one to set up or to take. A choice stays, and what is here comes before a download.
    /// - Parameter states: with what each model needs besides itself.
    static func suggested(chosen: ModelID?, wanted: ModelID?, states: [ModelID: ModelSetupState]) -> ModelID {
        if let asked = chosen ?? wanted { return asked }
        switch states[recommended] {
        // One that failed says why, and can be tried again.
        case .ready, .preparing, .updateRequired, .failed: return recommended
        default: break
        }
        switch states[ModelCatalogue.speakers] {
        case .ready, .preparing, .updateRequired: return ModelCatalogue.speakers
        default: return recommended
        }
    }

    /// What leads the row: why one would take it, and the size of what is still to come.
    static func lead(_ id: ModelID, bytes: Int64?) -> String {
        ModelChoices.line(id == recommended ? String(localized: "Recommended") : String(localized: "Smaller download"), bytes)
    }

    /// Below it: the model's name, and for how many people it is.
    static func second(_ id: ModelID) -> String {
        let people = id == recommended
            ? String(localized: "For up to 8 people") : String(localized: "Also for groups of more than 8 people")
        return name(id) + " · " + people
    }

    /// What must be downloaded before this one works, and in which order.
    static func needed(for id: ModelID) -> [ModelID] {
        id == ModelCatalogue.speakersNemotron ? [ModelCatalogue.speakers, id] : [id]
    }

    /// The models that cannot be set up when this one is not.
    static func needing(_ id: ModelID) -> [ModelID] { all.filter { needed(for: $0).contains(id) } }
}

/// What the row of Settings says about finding speakers.
enum SpeakerRow: Hashable {
    /// The chosen one or the one on its way, with what it still needs.
    case model(ModelID)
    /// None is chosen, also when one is installed.
    case notSetUp
    case checking

    init(chosen: ModelID?, wanted: ModelID?, community: ModelSetupState?, nemotron: ModelSetupState?) {
        let wantedState = wanted == ModelCatalogue.speakersNemotron ? nemotron : community
        if let chosen {
            self = .model(chosen)
        } else if let wanted, wantedState?.isBusy != false {
            self = .model(wanted)
        } else if [community, nemotron].contains(where: { $0?.isUsable == true || $0 == .updateRequired }) {
            // Also after a download that stopped and left Community-1, and when it needs an update.
            self = .notSetUp
        } else if let wanted {
            self = .model(wanted)
        } else {
            self = community == nil || nemotron == nil ? .checking : .notSetUp
        }
    }
}

/// Whether a model may be removed, and what removing it does besides.
struct ModelRemoval: Hashable {
    /// Why it cannot be removed now.
    var blocked: String?
    /// Said in the question before it happens.
    var note: String?
    /// The choice goes back to the default when it is removed.
    var resetsChoice = false

    /// - Parameters:
    ///   - isChosen: it is the chosen one.
    ///   - hasOtherChoice: something else can be chosen instead.
    ///   - nemotron: the state of the second speaker model; only Community-1 asks.
    static func of(
        _ model: ModelID, isChosen: Bool, hasOtherChoice: Bool, nemotron: ModelSetupState? = nil, isNemotronChosen: Bool = false
    ) -> ModelRemoval {
        if ModelCatalogue.summaryModels.contains(model) {
            guard isChosen else { return ModelRemoval() }
            if hasOtherChoice { return ModelRemoval(blocked: String(localized: "Choose another summary model before removing this one.")) }
            return ModelRemoval(note: String(localized: "Summaries go back to Apple Intelligence."), resetsChoice: true)
        }
        if model == ModelCatalogue.speakersNemotron {
            guard isChosen else { return ModelRemoval() }
            if hasOtherChoice { return ModelRemoval(blocked: String(localized: "Choose Community-1 before removing Nemotron 3.")) }
            return ModelRemoval(resetsChoice: true)
        }
        if model == ModelCatalogue.speakers {
            switch nemotron {
            case .ready, .preparing, .updateRequired, .downloading, .waiting, .verifying, .removing,
                 .failed(code: ModelSetupPresentation.removeFailedCode, _):
                return ModelRemoval(blocked: String(localized: "Nemotron 3 needs Community-1. Remove Nemotron 3 first."))
            case .notInstalled, .failed, nil:
                break
            }
            if isNemotronChosen { return ModelRemoval(blocked: String(localized: "Nemotron 3 is chosen and needs Community-1. Choose Community-1 first.")) }
            return ModelRemoval(resetsChoice: isChosen)
        }
        return ModelRemoval()
    }
}

/// What stands where the system's summary model cannot be chosen. There is no way from
/// the app to its switch, so the way is written out.
struct AppleModelNotice: Hashable {
    var reason: String
    var directions: String?
    var canCheckAgain = false

    @MainActor init?(_ problem: SummaryAvailability) {
        switch problem {
        case .turnedOff:
            reason = String(localized: "Apple Intelligence is off.")
            directions = String(localized: "In the Settings app, open Apple Intelligence & Siri and turn on Apple Intelligence.")
        case .notReady:
            reason = String(localized: "Apple Intelligence is getting ready.")
            canCheckAgain = true
        default:
            guard let words = SummaryWording.unavailable(problem) else { return nil }
            reason = words
        }
    }
}

/// What a row of a chooser says on its right.
enum ChoiceStatus: Hashable {
    case chosen
    /// Chosen, and its files are not there.
    case chosenNeedsSetup
    case ready, notSetUp, partly
    /// Downloading, checking or failed.
    case state(ModelSetupState)
    case checking

    init(state: ModelSetupState?, isPartly: Bool, isChosen: Bool) {
        self = switch state {
        case nil: .checking
        case .ready?, .preparing?: isChosen ? .chosen : .ready
        case .notInstalled?: isChosen ? .chosenNeedsSetup : isPartly ? .partly : .notSetUp
        case let state?: .state(state)
        }
    }

    /// The system's summary model. `nil` when it cannot be used: the reason stands below the row.
    static func apple(isKnown: Bool, problem: SummaryAvailability?, isChosen: Bool) -> ChoiceStatus? {
        guard isKnown else { return .checking }
        guard problem == nil else { return nil }
        return isChosen ? .chosen : .ready
    }
}

enum ModelChoices {
    /// A purpose and its size on one line.
    static func line(_ reason: String, _ bytes: Int64?) -> String {
        guard let bytes else { return reason }
        return reason + " · " + ModelSetupPresentation.bytes(bytes)
    }

    /// Where only one is offered, so that there is nothing to compare it with.
    static func download(_ bytes: Int64?) -> String { line(String(localized: "One-time download"), bytes) }

    /// What the model's own page says besides, for the models that find speakers or write
    /// summaries. Only what our tests of 29 December 2026 showed.
    static func about(_ id: ModelID) -> String? {
        switch id {
        case ModelCatalogue.speakers:
            String(localized: "No set limit on speakers. In our tests with real meetings of 5 to 7 people, the recommended model counted them correctly more often.")
        case ModelCatalogue.speakersNemotron:
            String(localized: "With more than 8 speakers, some people will share a label.")
        case ModelCatalogue.summaryBonsai:
            String(localized: "In our tests it did about as well as the larger model in English. Its Persian often read unnaturally.")
        case ModelCatalogue.summaryGemma:
            String(localized: "In our tests its Persian was clearly better than the smaller model’s. It needs more memory.")
        default: nil
        }
    }

    /// Chooses what a "Download and use" asked for, once its files are checked. The wish is
    /// kept across launches and dropped by a cancel or another choice.
    @MainActor
    static func adopt(_ preferences: AppPreferences, models: any ModelSetupService) async {
        if let wanted = preferences.wantedSummaryModel, await models.state(of: wanted).isUsable,
           preferences.wantedSummaryModel == wanted {
            choose(.downloaded(wanted), preferences)
        }
        await keepEarlierSpeakerDefault(preferences, models: models)
        if let wanted = preferences.wantedSpeakerModel {
            for id in SpeakerModels.needed(for: wanted) where await !models.state(of: id).isUsable { return }
            if preferences.wantedSpeakerModel == wanted { chooseSpeakers(wanted, preferences) }
        }
    }

    /// Whoever has Community-1 from when it was the standard one keeps it, and whoever does
    /// not has no model chosen. While its files are on their way the question stays open.
    @MainActor
    private static func keepEarlierSpeakerDefault(_ preferences: AppPreferences, models: any ModelSetupService) async {
        guard preferences.hasEarlierSpeakerDefault else { return }
        let state = await models.state(of: ModelCatalogue.speakers)
        guard preferences.hasEarlierSpeakerDefault else { return }
        switch state {
        case .ready, .preparing, .updateRequired, .failed(code: ModelSetupPresentation.removeFailedCode, _):
            preferences.speakerModel = ModelCatalogue.speakers
        case .notInstalled, .failed:
            preferences.speakerModel = nil
        case .waiting, .downloading, .verifying, .removing:
            break
        }
    }

    /// `service` starts nothing in a launch before it was told here: it begins with the
    /// model a finished "Download and use" asked for, not with the one before.
    @MainActor
    static func prepare(_ service: any SpeakerService, _ preferences: AppPreferences, models: any ModelSetupService) async {
        await adopt(preferences, models: models)
        await service.setModel(preferences.speakerModel)
        await service.setAutomatic(preferences.findsSpeakersAutomatically)
    }

    /// For downloads that no page follows, such as one that goes on after the app was closed:
    /// takes the model once it is there, and ends what waited for one that came to nothing.
    /// Until the task is cancelled.
    @MainActor
    static func followSpeakerDownloads(_ service: any SpeakerService, _ preferences: AppPreferences, models: any ModelSetupService) async {
        await withTaskGroup(of: Void.self) { group in
            for id in SpeakerModels.all { group.addTask { await follow(id, service, preferences, models: models) } }
        }
    }

    @MainActor
    private static func follow(_ id: ModelID, _ service: any SpeakerService, _ preferences: AppPreferences, models: any ModelSetupService) async {
        var wasArriving = false
        for await state in await models.stateStream(of: id) {
            if state.isUsable {
                await adopt(preferences, models: models)
            } else if wasArriving, !state.isArriving {
                await service.dropAfterSetup(of: SpeakerModels.needing(id))
            }
            wasArriving = state.isArriving
        }
    }

    @MainActor
    static func choose(_ writer: SummaryWriter, _ preferences: AppPreferences) {
        preferences.summaryWriter = writer
        preferences.wantedSummaryModel = nil
    }

    @MainActor
    static func chooseSpeakers(_ model: ModelID?, _ preferences: AppPreferences) {
        preferences.speakerModel = model
        preferences.wantedSpeakerModel = nil
    }

    /// Asks for the speakers of one more transcript while the model is on its way.
    @MainActor
    static func label(_ recording: RecordingID, after model: ModelID, _ preferences: AppPreferences, _ service: any SpeakerService) {
        // Without the wish it would arrive and not be taken, and the transcript would wait on.
        if preferences.speakerModel != model { preferences.wantedSpeakerModel = model }
        Task { await service.start(recording, SpeakerRequest(isAfterSetup: true, setupOf: model)) }
    }

    /// Takes a speaker model that is here.
    /// - Parameter recording: the transcript the setup was opened from, which gets its speakers now.
    @MainActor
    static func useSpeakers(_ model: ModelID, labelling recording: RecordingID?, _ preferences: AppPreferences, _ service: any SpeakerService) {
        chooseSpeakers(model, preferences)
        if let recording { Task { await service.start(recording, SpeakerRequest(isAfterSetup: true, setupOf: model)) } }
    }
}

extension EnvironmentValues {
    /// The transcript the setup of the speakers was opened from, which has none yet. It gets them
    /// when the setup is done. `nil`: opened from somewhere else.
    @Entry var recordingToLabel: RecordingID?
    /// That transcript waits for its labels already.
    @Entry var labelsAreAskedFor = false
}

/// Says before the download what happens after it.
struct LabellingNote: View {
    /// Of the model on the page. `nil`: not known yet.
    let state: ModelSetupState?
    @Environment(\.recordingToLabel) private var recording
    @Environment(\.labelsAreAskedFor) private var isAskedFor

    /// A download that runs already was begun for something else. Every other state has a button
    /// that asks for the labels too.
    static func isTrue(_ state: ModelSetupState?, isAskedFor: Bool) -> Bool {
        isAskedFor || state.map { !$0.isArriving } ?? false
    }

    var body: some View {
        if recording != nil, Self.isTrue(state, isAskedFor: isAskedFor) {
            Text("This recording gets speaker labels too, as soon as setup is done.").foregroundStyle(AvaTheme.secondary)
        }
    }
}
