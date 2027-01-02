import AVCore
import AVModels
import SwiftUI

/// Decides whether a download may be offered. The Download button is built from
/// this value, so it cannot be enabled while a fact is missing.
enum DownloadGate: Hashable {
    case allowed
    /// Something the user must be told is not known.
    case factsMissing
    case notEnoughStorage(needed: Int64, free: Int64)

    init(facts: ModelFacts?, details: ModelProgressDetails?, freeBytes: Int64?) {
        guard let facts, let details, let bytes = facts.downloadBytes, bytes > 0, details.neededBytes > 0,
              [facts.name, facts.purpose, facts.source, facts.revision, facts.license]
                  .allSatisfy({ !$0.isEmpty })
        else { self = .factsMissing; return }
        if let freeBytes, freeBytes < details.neededBytes {
            self = .notEnoughStorage(needed: details.neededBytes, free: freeBytes)
        } else {
            // An unknown amount of free space is said on the screen and does not
            // block: the store reports a full disk itself.
            self = .allowed
        }
    }
}

/// What stands in place of the button when a download cannot start.
struct DownloadBlock: Hashable {
    var reason: String
    var hint: String?
    var canCheckAgain = false

    init?(_ gate: DownloadGate) {
        switch gate {
        case .allowed:
            return nil
        case .factsMissing:
            reason = String(localized: "This download can’t start because its details are missing.")
        case .notEnoughStorage(let needed, let free):
            reason = String(localized: "\(ModelSetupPresentation.bytes(needed)) needed · \(ModelSetupPresentation.bytes(free)) available")
            hint = String(localized: "Free some space and try again.")
            canCheckAgain = true
        }
    }
}

/// The plain words of a consent card. Pure.
enum ConsentWords {
    /// `English transcription`. `nil` for none, and for so many that they say nothing.
    private static func spoken(_ languages: [String]) -> String? {
        var names: [String] = []
        for code in languages {
            let name = LanguageNames.name(LanguageNames.base(code))
            if !names.contains(name) { names.append(name) }
        }
        return names.isEmpty || names.count > 3 ? nil : names.formatted(.list(type: .and))
    }

    static func heading(languages: [String]) -> String {
        spoken(languages).map { String(localized: "\($0) transcription") } ?? String(localized: "Transcription")
    }

    /// - Parameter isOneDownload: the app downloads it once. Not so for what is here already, for
    ///   an update, and for the system's packs, which the system goes on updating.
    static func purpose(languages: [String], device: String, isOneDownload: Bool) -> String {
        let names = spoken(languages)
        guard isOneDownload else {
            return names.map { String(localized: "Turns \($0) speech into text on this \(device).") }
                ?? String(localized: "Turns speech into text on this \(device).")
        }
        return names.map { String(localized: "One-time download to turn \($0) speech into text on this \(device).") }
            ?? String(localized: "One-time download to turn speech into text on this \(device).")
    }

    /// The button says the size, and says when nothing will move until there is Wi-Fi.
    /// - Parameter title: what the button says without them.
    static func button(_ title: String, bytes: Int64?, waitsForWiFi: Bool) -> String {
        guard let bytes else { return title }
        let size = ModelSetupPresentation.bytes(bytes)
        if waitsForWiFi { return String(localized: "Download on Wi-Fi · \(size)") }
        if title == ModelSetupPresentation.Action.download.title { return String(localized: "Download \(size)") }
        return String(localized: "\(title) · \(size)")
    }

    static func mobileData(allowed: Bool, bytes: Int64?) -> String {
        guard allowed else { return String(localized: "Waits for Wi-Fi.") }
        guard let bytes else { return String(localized: "Uses mobile data.") }
        return String(localized: "Up to \(ModelSetupPresentation.bytes(bytes)) of mobile data.")
    }
}

/// What the setup screen shows and offers for one state. Pure, so every state
/// is covered by a test.
struct ModelSetupPresentation: Hashable {
    enum Action: Hashable {
        case download, continueDownload, tryAgain, update
        case cancel, checkFiles, remove, deletePartial, tryRemovingAgain

        /// Starts a download, so it belongs under the facts and behind the gate.
        var startsDownload: Bool {
            switch self {
            case .download, .continueDownload, .tryAgain, .update: true
            case .cancel, .checkFiles, .remove, .deletePartial, .tryRemovingAgain: false
            }
        }

        /// Looks after files that are already here, so it stands last, away from what
        /// the user most likely came for.
        var isMaintenance: Bool {
            switch self {
            case .checkFiles, .remove, .deletePartial, .tryRemovingAgain: true
            case .download, .continueDownload, .tryAgain, .update, .cancel: false
            }
        }

        var isDestructive: Bool { isMaintenance && self != .checkFiles }

        var title: String {
            switch self {
            case .download: String(localized: "Download")
            case .continueDownload: String(localized: "Continue download")
            case .tryAgain: String(localized: "Try again")
            case .update: String(localized: "Download update")
            case .cancel: String(localized: "Cancel download")
            case .checkFiles: String(localized: "Check files")
            case .remove: String(localized: "Remove model")
            case .deletePartial: String(localized: "Delete partial download")
            case .tryRemovingAgain: String(localized: "Try removing again")
            }
        }
    }

    /// The row that names the state. `nil` when only the facts are shown.
    var row: ModelSetupState?
    /// Heads the state when the facts are shown as well. The first note belongs to it.
    var title: String?
    var notes: [String] = []
    /// Why the last attempt failed, when `row` does not say it.
    var problem: String?
    var actions: [Action] = []
    var showsMobileData = false

    /// The consent facts stand above every button that starts a download.
    var showsFacts: Bool { actions.contains(where: \.startsDownload) }

    static let removeFailedCode = "MODEL_REMOVE_FAILED"

    /// The words of a button that also chooses the model. `nil`: it says no more than `title`.
    static func titleWithChoice(_ action: Action) -> String? {
        switch action {
        case .download: String(localized: "Download and use")
        case .continueDownload: String(localized: "Continue and use")
        case .tryAgain: String(localized: "Try again and use")
        case .update, .cancel, .checkFiles, .remove, .deletePartial, .tryRemovingAgain: nil
        }
    }

    /// - Parameters:
    ///   - findsSpeakers: the model finds speakers and does not write words down.
    ///   - continueTitle: the words of the button the notes speak of.
    ///   - updateProblem: Why the last update failed. The state does not
    ///     say it: after a failed update it is `updateRequired` again.
    init(state: ModelSetupState, details: ModelProgressDetails?, deviceName: String, findsSpeakers: Bool = false, writesSummaries: Bool = false, updateProblem: String? = nil, continueTitle: String = Action.continueDownload.title) {
        let staged = details?.stagedBytes ?? 0
        let keptNote = String(localized: "If you cancel, files downloaded so far are kept.")
        let openNote = String(localized: "The download continues if you leave AvaNevis. Closing AvaNevis in the app switcher stops it.")
        switch state {
        case .notInstalled where staged > 0:
            title = String(localized: "Partly downloaded")
            notes = [
                Self.staged(details, deviceName: deviceName),
                String(localized: "Continues only when you tap \(continueTitle)."),
                String(localized: "Files downloaded so far are kept."),
            ]
            actions = [.continueDownload, .deletePartial]
            showsMobileData = true
        case .notInstalled:
            actions = [.download]
            showsMobileData = true
        case .waiting(let reason):
            row = state
            notes = [
                reason == .waitingForWiFi
                    ? String(localized: "On mobile data, a hotspot or Low Data Mode.")
                    : String(localized: "Starts when this \(deviceName) is online."),
                openNote, keptNote,
            ]
            actions = [.cancel]
            showsMobileData = true
        case .downloading(let received, let total, _):
            row = state
            if let total {
                notes.append(String(localized: "\(Self.bytes(received)) of \(Self.bytes(total))"))
            }
            notes += [openNote, keptNote]
            actions = [.cancel]
            showsMobileData = true
        case .verifying:
            row = state
            notes = [String(localized: "Checking that the downloaded files are intact before use.")]
        case .preparing:
            row = state
            notes = [String(localized: "Loading on this \(deviceName). The first time can take over a minute.")]
        case .ready:
            row = state
            notes = [String(localized: "Installed and verified. Works offline.")]
            actions = [.checkFiles, .remove]
        case .updateRequired:
            title = String(localized: "Update required")
            problem = updateProblem
            notes = [
                writesSummaries
                    ? String(localized: "The installed model can no longer be used. Update to make summaries.")
                    : findsSpeakers
                    ? String(localized: "The installed speaker models can no longer be used. Update to find speakers.")
                    : String(localized: "The installed files can garble words and are no longer used. Update to transcribe."),
                String(localized: "Current files stay on this \(deviceName) until the update is verified."),
            ]
            if staged > 0, let details {
                notes += [
                    String(localized: "\(Self.bytes(staged)) of \(Self.bytes(details.totalBytes)) update already on this \(deviceName)."),
                    String(localized: "Continues only when you tap \(continueTitle)."),
                ]
            }
            // Deleting only the part is not offered: the store removes a model whole.
            actions = [staged > 0 ? .continueDownload : .update, .remove]
            showsMobileData = true
        case .removing:
            row = state
        case .failed(code: Self.removeFailedCode, _):
            row = state
            actions = [.tryRemovingAgain]
        case .failed:
            row = state
            title = String(localized: "Download failed")
            notes = [String(localized: "Unfinished or damaged files are never used.")]
            if staged > 0 { notes += [Self.staged(details, deviceName: deviceName)] }
            actions = staged > 0 ? [.tryAgain, .deletePartial] : [.tryAgain]
            showsMobileData = true
        }
    }

    static func bytes(_ count: Int64) -> String { count.formatted(.byteCount(style: .file)) }
    static func exactBytes(_ count: Int64) -> String { String(localized: "\(count.formatted()) bytes") }

    /// The store's sentences for the same failures of a first download, which
    /// arrive there as a state. `nil` when nothing failed.
    static func problem(for error: ModelSetupError?) -> String? {
        switch error {
        case .notEnoughStorage(let needed, let free):
            String(localized: "Not enough storage: \(bytes(needed)) needed, \(bytes(free)) free.")
        case .verificationFailed:
            String(localized: "A downloaded file was damaged and deleted. Nothing was installed. Try again.")
        case .downloadFailed(let reason):
            String(localized: "Download stopped: \(reason). Progress is kept. Try again to continue.")
        case .cancelled, .busy, .unknownModel, nil: nil
        }
    }

    private static func staged(_ details: ModelProgressDetails?, deviceName: String) -> String {
        guard let details else { return "" }
        return String(localized: "\(bytes(details.stagedBytes)) of \(bytes(details.totalBytes)) already on this \(deviceName).")
    }
}

/// Why the last download of each model failed. One for the whole app: a download
/// goes on when its screen is closed, and the next screen must still say why.
@MainActor
@Observable
final class ModelDownloadProblems {
    fileprivate(set) var errors: [ModelID: ModelSetupError] = [:]
    /// How often a download of a model was cancelled. A download of two stops on it.
    fileprivate var cancels: [ModelID: Int] = [:]
}

/// Setup of the downloadable model. A download starts in `perform` and nowhere
/// else, so only from a tap. A model that needs another one is set up with it: one
/// consent with the real sum, one tap.
@MainActor
@Observable
final class ModelSetupModel {
    static let speakers = ModelCatalogue.speakers

    let model: ModelID
    let deviceName: String
    private let setup: any ModelSetupService
    private let detailsProvider: any ModelSetupDetailsProviding
    private let storage: any StorageReporting
    private let preferences: AppPreferences
    private let problems: ModelDownloadProblems
    /// Whether a job is using this model right now.
    private let isInUse: @MainActor () async -> Bool
    /// The model this one cannot work without.
    private let dependency: ModelID?
    /// Whether the system's summary model can be chosen in place of this one.
    @ObservationIgnored var isAppleAvailable: @MainActor () async -> Bool = { true }
    /// Labels the transcript the setup was opened from, once a speaker model is there.
    @ObservationIgnored var speakerService: (any SpeakerService)?
    private(set) var removal = ModelRemoval()
    @ObservationIgnored private var isRow = false
    /// Whose first state has come since the page was opened: this model's, the other one's.
    @ObservationIgnored private var heardFrom: Set<Bool> = []
    private var ownState: ModelSetupState?
    private var dependencyState: ModelSetupState?
    /// Of the one that needs this one. It only decides whether this one may be removed.
    private var dependentState: ModelSetupState?
    /// Of this model alone.
    private var ownBytes: Int64?

    /// `nil` until the first answer.
    private(set) var state: ModelSetupState?
    /// A download came to its end while this was followed.
    private(set) var justFinished = false
    @ObservationIgnored private var sawDownload = false
    private(set) var facts: ModelFacts?
    private(set) var details: ModelProgressDetails?
    private(set) var freeBytes: Int64?
    private(set) var hasLoaded = false
    /// An answer that is not a state of the model, for example "busy".
    private(set) var notice: String?
    @ObservationIgnored private let reading = NewestAnswer()

    init(
        model: ModelID = ModelCatalogue.parakeetV3,
        setup: any ModelSetupService,
        details: any ModelSetupDetailsProviding,
        storage: any StorageReporting,
        preferences: AppPreferences,
        deviceName: String,
        problems: ModelDownloadProblems = ModelDownloadProblems(),
        isInUse: @escaping @MainActor () async -> Bool = { false }
    ) {
        self.model = model
        self.setup = setup
        detailsProvider = details
        self.storage = storage
        self.preferences = preferences
        self.deviceName = deviceName
        self.problems = problems
        self.isInUse = isInUse
        dependency = SpeakerModels.needed(for: model).count > 1 ? SpeakerModels.needed(for: model).first : nil
    }

    convenience init(
        model: ModelID = ModelCatalogue.parakeetV3, services: AppServices, dependencies: SettingsDependencies, preferences: AppPreferences
    ) {
        self.init(
            model: model, setup: services.models, details: dependencies.modelDetails, storage: dependencies.storage,
            preferences: preferences, deviceName: SettingsDependencies.deviceName,
            problems: dependencies.downloadProblems,
            isInUse: {
                if SpeakerModels.all.contains(model) { return await Self.isFindingSpeakers(services: services) }
                if ModelCatalogue.summaryModels.contains(model) { return await Self.isSummarising(services: services) }
                if model == ModelCatalogue.parakeetV3 { return await Self.isTranscribing(.parakeetV3, services: services) }
                return await Self.isTranscribing(.tinyASR, model: model, services: services)
            }
        )
        isAppleAvailable = { await SummaryModels.isAppleAvailable(services.summaryService) }
        speakerService = services.speakerService
    }

    var findsSpeakers: Bool { SpeakerModels.all.contains(model) }
    var writesSummaries: Bool { ModelCatalogue.summaryModels.contains(model) }

    /// Setting one of these up chooses it. Not when Community-1 is only fetched for
    /// Nemotron 3, which is chosen and stays so.
    var choosesWhenReady: Bool {
        writesSummaries || findsSpeakers && !(model == Self.speakers && preferences.speakerModel == ModelCatalogue.speakersNemotron)
    }

    var isChosen: Bool {
        writesSummaries ? preferences.summaryWriter == .downloaded(model) : findsSpeakers && preferences.speakerModel == model
    }

    /// Whether the tap also makes this the chosen model. An update only repairs what is there.
    private func alsoChooses(_ action: ModelSetupPresentation.Action) -> Bool {
        // Its own state: that of the pair does not say that an older set is there.
        if ownState == .updateRequired { return false }
        return switch action {
        case .download: choosesWhenReady
        case .continueDownload, .tryAgain: choosesWhenReady && !isChosen
        case .update, .cancel, .checkFiles, .remove, .deletePartial, .tryRemovingAgain: false
        }
    }

    /// The words of the button that starts a download.
    func title(of action: ModelSetupPresentation.Action) -> String {
        guard alsoChooses(action), let title = ModelSetupPresentation.titleWithChoice(action) else { return action.title }
        return title
    }

    /// The words on the consent card's button.
    /// - Parameter isMetered: on mobile data, a hotspot or in Low Data Mode.
    func button(for action: ModelSetupPresentation.Action, isMetered: Bool) -> String {
        ConsentWords.button(
            title(of: action), bytes: facts?.downloadBytes,
            waitsForWiFi: isMetered && !preferences.allowCellularModelDownloads
        )
    }

    /// The chosen languages this download is for.
    var chosenLanguages: [String] {
        guard !findsSpeakers, !writesSummaries else { return [] }
        let asset: SpeechAsset = model == ModelCatalogue.parakeetV3 ? .parakeet : .tinyASR(model)
        return preferences.languages.downloads(preferences.table).first { $0.asset == asset }?.languages ?? []
    }

    /// What the download is for, which heads its card. The model's name is in the details.
    /// - Parameter languages: empty for the chosen ones.
    func heading(languages: [String] = []) -> String {
        if findsSpeakers { return String(localized: "Find speakers") }
        if writesSummaries { return String(localized: "Summaries") }
        return ConsentWords.heading(languages: languages.isEmpty ? chosenLanguages : languages)
    }

    func purpose(languages: [String] = []) -> String {
        if findsSpeakers { return String(localized: "Labels each speaker in new transcripts on this \(deviceName).") }
        if writesSummaries { return String(localized: "Makes summaries on this \(deviceName).") }
        return ConsentWords.purpose(
            languages: languages.isEmpty ? chosenLanguages : languages, device: deviceName,
            isOneDownload: state?.isUsable != true && state != .updateRequired
        )
    }

    /// What leads this speaker model's row. The size is what a tap would still download.
    var speakerLead: String { SpeakerModels.lead(model, bytes: facts?.downloadBytes) }

    var gate: DownloadGate { DownloadGate(facts: facts, details: details, freeBytes: freeBytes) }

    var presentation: ModelSetupPresentation? {
        guard let state else { return nil }
        var shown = ModelSetupPresentation(
            state: state, details: details, deviceName: deviceName, findsSpeakers: findsSpeakers, writesSummaries: writesSummaries,
            updateProblem: ModelSetupPresentation.problem(for: problems.errors[model]), continueTitle: title(of: .continueDownload)
        )
        if dependency != nil, dependencyState?.isUsable != true {
            // Removing the other one is tried again on its own page.
            shown.actions.removeAll { $0 == .tryRemovingAgain }
            // What is wrong with the other one says nothing about removing this one.
            if isInstalled { shown.actions.append(.remove) }
        }
        return shown
    }

    /// This model's own files are there, also when they cannot be used now.
    private var isInstalled: Bool {
        switch ownState {
        case .ready, .preparing, .updateRequired, .failed(code: ModelSetupPresentation.removeFailedCode, _): true
        default: false
        }
    }

    /// What removing deletes. The size of an older set is not known here, so no
    /// size is claimed for it.
    var removalMessage: String {
        [baseRemovalMessage, removal.note].compactMap(\.self).joined(separator: " ")
    }

    private var baseRemovalMessage: String {
        if writesSummaries {
            let size = facts?.downloadBytes.map(ModelSetupPresentation.bytes) ?? ""
            return String(localized: "Deletes the model (\(size)) from this \(deviceName). Recordings, transcripts and summaries stay. Download it again to use it.")
        }
        if model == ModelCatalogue.speakersNemotron {
            guard ownState != .updateRequired, let ownBytes else {
                return String(localized: "Deletes Nemotron 3 from this \(deviceName). Community-1, speaker labels and names stay.")
            }
            return String(localized: "Deletes Nemotron 3 (\(ModelSetupPresentation.bytes(ownBytes))) from this \(deviceName). Community-1, speaker labels and names stay.")
        }
        if findsSpeakers {
            let size = facts?.downloadBytes.map(ModelSetupPresentation.bytes) ?? ""
            return String(localized: "Deletes the speaker models (\(size)) from this \(deviceName). Existing speaker labels and names stay. Download them again to find speakers.")
        }
        if state == .updateRequired {
            return String(localized: "Deletes the installed model and partial update from this \(deviceName). Recordings and transcripts stay. Download it again to use it.")
        }
        let size = facts?.downloadBytes.map(ModelSetupPresentation.bytes) ?? ""
        return String(localized: "Deletes the model (\(size)) from this \(deviceName). Recordings and transcripts stay. Download it again to use it.")
    }

    /// Follows the model until the task is cancelled. Never starts anything.
    /// - Parameter forRow: for a row that shows the state and leads to the page. Free storage and
    ///   whether it can be removed are not asked for then.
    func observe(forRow: Bool = false) async {
        isRow = forRow
        heardFrom = []
        (justFinished, sawDownload) = (false, false)
        // Community-1 follows Nemotron 3 too: it cannot be removed while that one is there.
        let other = dependency ?? (model == Self.speakers ? ModelCatalogue.speakersNemotron : nil)
        await withTaskGroup(of: Void.self) { group in
            if let other {
                group.addTask {
                    for await next in await self.setup.stateStream(of: other) { await self.follow(next, ofOther: true) }
                }
            }
            group.addTask {
                // The stream starts with the current state. Its first value reads the facts
                // again, also when the page is opened again.
                for await next in await self.setup.stateStream(of: self.model) { await self.follow(next, ofOther: false) }
            }
        }
    }

    private func follow(_ next: ModelSetupState, ofOther: Bool) async {
        if ofOther, dependency == nil {
            let previous = dependentState
            dependentState = next
            // Its progress changes nothing here.
            if heardFrom.insert(ofOther).inserted || previous?.isSameKind(as: next) != true { await refresh() }
            return
        }
        let previous = ofOther ? dependencyState : ownState
        if ofOther { dependencyState = next } else { ownState = next }
        // Read before the state is shown, so a kept part is known when
        // "not installed" appears.
        if heardFrom.insert(ofOther).inserted || previous?.isSameKind(as: next) != true { await refresh() }
        state = combined
        switch state {
        case .downloading, .verifying: sawDownload = true
        default: break
        }
        justFinished = sawDownload && state == .ready
        if next.isUsable { await ModelChoices.adopt(preferences, models: setup) }
    }

    /// For a card that comes up over a model that is followed: the free space and whether it
    /// can be removed are read as they are now, and an old answer to a tap is gone.
    func reopen() async {
        notice = nil
        await refresh()
    }

    /// Reads both states, for a page that does not follow them.
    func load() async {
        ownState = await setup.state(of: model)
        if let dependency { dependencyState = await setup.state(of: dependency) }
        await refresh()
        state = combined
    }

    /// One state for the pair: what the one in the way is doing.
    private var combined: ModelSetupState? {
        guard let ownState else { return nil }
        guard dependency != nil else { return ownState }
        guard let dependencyState else { return nil }
        if dependencyState.isUsable { return ownState }
        switch dependencyState {
        case .waiting, .downloading, .verifying, .removing, .failed: return dependencyState
        case .notInstalled, .updateRequired, .ready, .preparing:
            return ownState.isUsable || ownState == .updateRequired ? .notInstalled : ownState
        }
    }

    /// Reads the facts again, for example after the user made room.
    /// - Parameter asksRemoval: `false` where only a download is about to start, which does
    ///   not use the answer.
    func refresh(asksRemoval: Bool = true) async {
        await reading.ask {
            var facts = await detailsProvider.facts(for: model, deviceName: deviceName)
            let ownBytes = facts?.downloadBytes
            var details = await detailsProvider.progressDetails(of: model)
            if let dependency {
                let other = await setup.state(of: dependency)
                if !other.isUsable {
                    let ownIsThere = await setup.state(of: model).isUsable
                    facts = Self.sum(
                        facts, await detailsProvider.facts(for: dependency, deviceName: deviceName),
                        ownIsThere: ownIsThere
                    )
                    details = Self.sum(
                        details, await detailsProvider.progressDetails(of: dependency),
                        ownIsThere: ownIsThere
                    )
                }
            }
            let free = isRow ? nil : await storage.freeBytes()
            let found: ModelRemoval? = if isRow { ModelRemoval() } else if asksRemoval { await removalNow() } else { nil }
            return (facts, ownBytes, details, free, found)
        } use: { (answer: (ModelFacts?, Int64?, ModelProgressDetails?, Int64?, ModelRemoval?)) in
            (facts, ownBytes, details, freeBytes) = (answer.0, answer.1, answer.2, answer.3)
            if let found = answer.4 { removal = found }
            hasLoaded = true
        }
    }

    /// What must be read before downloading both, or only the missing other one.
    private static func sum(_ own: ModelFacts?, _ other: ModelFacts?, ownIsThere: Bool) -> ModelFacts? {
        guard var own, let other, let first = other.downloadBytes, let second = own.downloadBytes else { return nil }
        let one = SpeakerModels.name(ModelCatalogue.speakers)
        if ownIsThere {
            own.name = one
            own.downloadBytes = first
            own.purpose = String(localized: "Needs \(one). Downloads \(one) (\(ModelSetupPresentation.bytes(first))).")
            (own.source, own.revision, own.license, own.attribution) = (other.source, other.revision, other.license, other.attribution)
            return own
        }
        own.name = String(localized: "\(SpeakerModels.name(ModelCatalogue.speakersNemotron)) and \(one)")
        own.downloadBytes = first + second
        own.purpose += "\n" + String(localized: "Downloads \(one) (\(ModelSetupPresentation.bytes(first))) and Nemotron 3 (\(ModelSetupPresentation.bytes(second))).")
        own.source = own.source + "\n" + other.source
        own.revision = own.revision + ", " + other.revision
        own.license = own.license + ", " + other.license
        own.attribution = own.attribution + "\n" + other.attribution
        return own
    }

    static func sum(_ own: ModelProgressDetails?, _ other: ModelProgressDetails?, ownIsThere: Bool) -> ModelProgressDetails? {
        guard var own, let other else { return nil }
        if ownIsThere { return other }
        own.stagedBytes += other.stagedBytes
        own.totalBytes += other.totalBytes
        // Both keep room for the same other downloads. The larger of the two also counts the
        // partner's own download, which is in the sum already.
        own.neededBytes += other.neededBytes - max(own.reservedBytes, other.reservedBytes)
        own.reservedBytes = min(own.reservedBytes, other.reservedBytes)
        return own
    }

    private func removalNow() async -> ModelRemoval {
        var hasOther = false
        var nemotron: ModelSetupState?
        if writesSummaries {
            hasOther = await isAppleAvailable()
            for other in ModelCatalogue.summaryModels where other != model {
                if await setup.state(of: other).isUsable { hasOther = true }
            }
        } else if model == ModelCatalogue.speakersNemotron {
            hasOther = await setup.state(of: Self.speakers).isUsable
        } else if model == Self.speakers {
            nemotron = await setup.state(of: ModelCatalogue.speakersNemotron)
        }
        return .of(
            model, isChosen: isChosen, hasOtherChoice: hasOther, nemotron: nemotron,
            isNemotronChosen: preferences.speakerModel == ModelCatalogue.speakersNemotron
        )
    }

    /// The cancels that had been counted when the running start began; nil without one.
    private var started: [ModelID: Int]?

    /// - Parameter willDownload: called when the checks have let a download through,
    ///   before it starts. Not called when nothing is downloaded.
    /// - Parameter recording: gets its speakers once the download is done.
    func perform(
        _ action: ModelSetupPresentation.Action, labelling recording: RecordingID? = nil, willDownload: () -> Void = {}
    ) async {
        notice = nil
        // Before anything is waited for: a cancel from now on wins, and the button said
        // what it would do.
        let cancels = problems.cancels
        let chooses = alsoChooses(action)
        switch action {
        case .download, .continueDownload, .tryAgain, .update:
            // A second tap before the page shows the first one. After a cancel it is a new start.
            if let started, !isCancelled(since: started) { return }
            started = cancels
            defer { if started == cancels { started = nil } }
            await refresh(asksRemoval: false)
            guard gate == .allowed, !isCancelled(since: cancels) else { return }
            willDownload()
            if chooses { want(model) }
            if findsSpeakers, let recording { await speakerService?.start(recording, SpeakerRequest(isAfterSetup: true, setupOf: model)) }
            await install(cancels: cancels)
            await dropWhatWaitedInVain()
        case .cancel:
            unwant()
            await cancelDownloads()
        case .checkFiles:
            if await isInUse() {
                notice = busyNotice(checking: true)
                return
            }
            do {
                if try await detailsProvider.checkFiles(of: model) {
                    notice = String(localized: "All files verified.")
                }
            } catch { report(error) }
        case .deletePartial:
            unwant()
            await deletePartial()
            await dropWhatWaitedInVain()
            await refresh()
        case .remove, .tryRemovingAgain:
            if await isInUse() {
                notice = busyNotice(checking: false)
                return
            }
            removal = await removalNow()
            if let blocked = removal.blocked {
                notice = blocked
                return
            }
            unwant()
            do {
                try await setup.remove(model)
                if removal.resetsChoice {
                    if writesSummaries { ModelChoices.choose(.apple, preferences) } else { ModelChoices.chooseSpeakers(nil, preferences) }
                }
                // Setting them up again is a new start, with the switch on.
                if model == Self.speakers || findsSpeakers && removal.resetsChoice { preferences.findsSpeakersAutomatically = true }
            } catch { report(error) }
            await refresh()
        }
    }

    /// Of whichever model it belongs to: the page of two shows the parts of both.
    private func deletePartial() async {
        for id in [dependency, model].compactMap(\.self) {
            guard await detailsProvider.progressDetails(of: id)?.stagedBytes ?? 0 > 0 else { continue }
            do {
                try await detailsProvider.deletePartial(of: id)
            } catch {
                if error == .busy { report(error) } else {
                    notice = String(localized: "The partial download could not be deleted. Try again.")
                }
            }
        }
    }

    private func busyNotice(checking: Bool) -> String {
        if findsSpeakers {
            return checking
                ? String(localized: "Finding speakers now. Wait until it finishes to check the models.")
                : String(localized: "Finding speakers now. Wait until it finishes to remove the models.")
        }
        if writesSummaries {
            return checking
                ? String(localized: "Making a summary now. Wait until it finishes to check the model.")
                : String(localized: "Making a summary now. Wait until it finishes to remove the model.")
        }
        return checking
            ? String(localized: "Model is transcribing. Wait until it finishes to check it.")
            : String(localized: "Model is transcribing. Wait until it finishes to remove it.")
    }

    private func want(_ id: ModelID) {
        if writesSummaries { preferences.wantedSummaryModel = id } else { preferences.wantedSpeakerModel = id }
    }

    /// Only the wish for this one: another download keeps its own.
    private func unwant() {
        if preferences.wantedSummaryModel == model { preferences.wantedSummaryModel = nil }
        if let wanted = preferences.wantedSpeakerModel, SpeakerModels.needed(for: wanted).contains(model) {
            preferences.wantedSpeakerModel = nil
        }
    }

    /// The download failed or was cancelled. Not when another one has begun since.
    private func dropWhatWaitedInVain() async {
        guard findsSpeakers else { return }
        for id in [dependency, model].compactMap(\.self) {
            let state = await setup.state(of: id)
            if state.isArriving { return }
            if !state.isUsable {
                await speakerService?.dropAfterSetup(of: SpeakerModels.needing(id))
                return
            }
        }
    }

    private func cancelDownloads() async {
        let ids = [dependency, model].compactMap(\.self)
        for id in ids { problems.cancels[id, default: 0] += 1 }
        for id in ids { await setup.cancel(id) }
    }

    private func isCancelled(since cancels: [ModelID: Int]) -> Bool {
        [dependency, model].compactMap(\.self).contains { problems.cancels[$0] != cancels[$0] }
    }

    /// The store takes the setting to every download that runs or waits, whoever started
    /// it. None begins here.
    func setMobileData(_ allowed: Bool) async {
        preferences.allowCellularModelDownloads = allowed
        await detailsProvider.setMobileDataAllowed(allowed)
    }

    /// - Parameter cancels: how often each download had been cancelled when this one was asked for.
    private func install(cancels: [ModelID: Int]) async {
        let ids = [dependency, model].compactMap(\.self)
        for id in ids { problems.errors[id] = nil }
        await detailsProvider.setMobileDataAllowed(preferences.allowCellularModelDownloads)
        for id in ids {
            let isLast = id == model
            var current = await setup.state(of: id)
            // Already on its way from its own page: wait for it, and go on only if it arrived.
            if !isLast, current.isBusy, !current.isUsable {
                for await next in await setup.stateStream(of: id) where !next.isBusy || next.isUsable {
                    current = next
                    break
                }
                guard current.isUsable else { return unwant() }
            }
            guard !isCancelled(since: cancels) else { return }
            if !isLast, current.isUsable { continue }
            do {
                try await setup.install(id)
            } catch {
                // Cancelling is no failure, and it may already have been followed by
                // a new start.
                if ModelSetupPresentation.problem(for: error) != nil {
                    problems.errors[model] = error
                    unwant()
                }
                report(error)
                return
            }
            current = await setup.state(of: id)
            if case .failed = current { unwant() }
            guard current.isUsable, !isCancelled(since: cancels) else { return }
        }
        await ModelChoices.adopt(preferences, models: setup)
    }

    /// Failures of a download are shown with the state. Only the rest is said here.
    private func report(_ error: ModelSetupError) {
        switch error {
        case .busy: notice = String(localized: "Model is busy. Try again shortly.")
        case .unknownModel: notice = String(localized: "This version of AvaNevis does not know this model.")
        case .notEnoughStorage, .verificationFailed, .downloadFailed, .cancelled: break
        }
    }

    static func isFindingSpeakers(services: AppServices) async -> Bool {
        await services.speakerService.jobStates().values.contains {
            switch $0 {
            case .preparing, .running: true
            default: false
            }
        }
    }

    static func isSummarising(services: AppServices) async -> Bool {
        await services.summaryService.jobStates().values.contains {
            switch $0 {
            case .preparing, .running, .saving: true
            default: false
            }
        }
    }

    /// Whether the queue is using `engine` right now.
    /// - Parameter model: for an engine with a model for each language, this one only.
    static func isTranscribing(_ engine: EngineID, model: ModelID? = nil, services: AppServices) async -> Bool {
        let working = await services.transcription.jobStates().filter {
            switch $0.value {
            case .preparing, .running: true
            default: false
            }
        }
        if working.isEmpty { return false }
        // A job runs and its engine cannot be told. Waiting costs less than removing
        // a model that is in use.
        guard let recordings = try? await services.library.recordings() else { return true }
        return recordings.contains {
            guard working[$0.id] != nil, $0.transcription == .pending, let request = $0.transcriptionRequest,
                  request.engine == engine else { return false }
            return model.map { request.asset == .tinyASR($0) } ?? true
        }
    }
}

extension ModelSetupState {
    /// Same case, whatever the progress.
    func isSameKind(as other: ModelSetupState) -> Bool {
        switch (self, other) {
        case (.downloading, .downloading), (.waiting, .waiting), (.failed, .failed): true
        default: self == other
        }
    }

    /// Whether a page that shows no bytes would draw both alike: the same words and number.
    /// The first measure differs from none, although both can read 0%.
    func looksLike(_ other: ModelSetupState) -> Bool {
        guard case .downloading(_, let total, let fraction) = self,
              case .downloading(_, let otherTotal, let otherFraction) = other else { return self == other }
        return total == otherTotal && (fraction > 0) == (otherFraction > 0)
            && QueueWording.percent(fraction) == QueueWording.percent(otherFraction)
    }

    /// Agreed to, and not here yet.
    var isArriving: Bool {
        switch self {
        case .waiting, .downloading, .verifying: true
        default: false
        }
    }

    var isBusy: Bool {
        switch self {
        case .waiting, .downloading, .verifying, .preparing, .removing: true
        case .notInstalled, .ready, .updateRequired, .failed: false
        }
    }
}
