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
            String(localized: "AvaNevis couldn’t read how much memory this \(device) has, so it doesn’t offer downloaded summary models.")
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
            return ModelRemoval(note: String(localized: "Community-1 is chosen again."), resetsChoice: true)
        }
        if model == ModelCatalogue.speakers {
            switch nemotron {
            case .ready, .preparing, .updateRequired, .downloading, .waiting, .verifying:
                return ModelRemoval(blocked: String(localized: "Remove Nemotron 3 first."))
            case .notInstalled, .removing, .failed, nil:
                break
            }
            if isNemotronChosen { return ModelRemoval(blocked: String(localized: "Nemotron 3 is chosen and needs Community-1.")) }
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

    init(state: ModelSetupState?, isPartly: Bool, isChosen: Bool) {
        self = switch state {
        case nil: .checking
        case .ready?, .preparing?: isChosen ? .chosen : .ready
        case .notInstalled?: isChosen ? .chosenNeedsSetup : isPartly ? .partly : .notSetUp
        case let state?: .state(state)
        }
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
        if let wanted = preferences.wantedSpeakerModel {
            for id in SpeakerModels.needed(for: wanted) where await !models.state(of: id).isUsable { return }
            if preferences.wantedSpeakerModel == wanted { chooseSpeakers(wanted, preferences) }
        }
    }

    @MainActor
    static func choose(_ writer: SummaryWriter, _ preferences: AppPreferences) {
        preferences.summaryWriter = writer
        preferences.wantedSummaryModel = nil
    }

    @MainActor
    static func chooseSpeakers(_ model: ModelID, _ preferences: AppPreferences) {
        preferences.speakerModel = model
        preferences.wantedSpeakerModel = nil
    }
}
