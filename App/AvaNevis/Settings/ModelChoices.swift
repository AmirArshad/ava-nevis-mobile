import AVCore
import AVModels
import Foundation

// Which model writes summaries and which finds speakers: what is offered, what is chosen
// and what may be removed. No views, so that it is tested without them.

/// The models that write summaries, as people see them.
enum SummaryModels {
    static let writers: [SummaryWriter] = [.apple] + ModelCatalogue.summaryModels.map(SummaryWriter.downloaded)

    private static let catalogue = try? ModelCatalogue.bundled()

    static func name(_ writer: SummaryWriter) -> String {
        guard let id = writer.downloadedModel else { return "Apple Intelligence" }
        return catalogue?[id]?.name ?? String(localized: "Summary model")
    }

    static func size(_ id: ModelID) -> Int64? { catalogue?[id]?.totalSizeBytes }

    /// Its size, and what it is better at.
    static func detail(_ writer: SummaryWriter) -> String {
        guard let id = writer.downloadedModel else { return String(localized: "No download") }
        let bytes = size(id).map(ModelSetupPresentation.bytes) ?? ""
        return id == ModelCatalogue.summaryGemma ? bytes + " · " + String(localized: "Better for Persian") : bytes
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
        id == ModelCatalogue.speakersNemotron ? String(localized: "Nemotron 3 (trial)") : "Community-1"
    }

    /// The size says what it includes: both models, what is still missing, or itself.
    static func nemotronDetail(_ bytes: Int64?, isInstalled: Bool, hasOther: Bool) -> String {
        let limit = String(localized: "Up to 8 speakers")
        guard let bytes else { return limit }
        let size = ModelSetupPresentation.bytes(bytes)
        let what = switch (isInstalled, hasOther) {
        case (true, true): size
        case (false, false): String(localized: "\(size) including Community-1")
        case (false, true), (true, false): String(localized: "\(size) more")
        }
        return what + " · " + limit
    }

    /// What must be downloaded before this one works, and in which order.
    static func needed(for id: ModelID) -> [ModelID] {
        id == ModelCatalogue.speakersNemotron ? [ModelCatalogue.speakers, id] : [id]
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
            case .ready, .preparing, .updateRequired, .downloading, .waiting, .verifying:
                return ModelRemoval(blocked: String(localized: "Nemotron 3 needs Community-1. Remove Nemotron 3 first."))
            case .notInstalled, .removing, .failed, nil:
                break
            }
            if isNemotronChosen { return ModelRemoval(blocked: String(localized: "Nemotron 3 is chosen and needs Community-1. Choose Community-1 first.")) }
            return ModelRemoval(resetsChoice: isChosen)
        }
        return ModelRemoval()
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

    /// - Parameter isDefault: it is the choice before anybody has made one, so without its
    ///   files nothing is wrong. Whether it was there before is not known.
    init(state: ModelSetupState?, isPartly: Bool, isChosen: Bool, isDefault: Bool = false) {
        self = switch state {
        case nil: .checking
        case .ready?, .preparing?: isChosen ? .chosen : .ready
        case .notInstalled?: isChosen && !isDefault ? .chosenNeedsSetup : isPartly ? .partly : .notSetUp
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

    /// Before the first transcript of a launch is given to `service`: it starts with the
    /// model a finished "Download and use" asked for, not with the one before.
    @MainActor
    static func prepare(_ service: any SpeakerService, _ preferences: AppPreferences, models: any ModelSetupService) async {
        await adopt(preferences, models: models)
        await service.setModel(preferences.speakerModel)
        await service.setAutomatic(preferences.findsSpeakersAutomatically)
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
}
