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

    /// - Parameters:
    ///   - findsSpeakers: the model finds speakers and does not write words down.
    ///   - updateProblem: Why the last update failed. The state does not
    ///     say it: after a failed update it is `updateRequired` again.
    init(state: ModelSetupState, details: ModelProgressDetails?, deviceName: String, findsSpeakers: Bool = false, updateProblem: String? = nil) {
        let staged = details?.stagedBytes ?? 0
        let keptNote = String(localized: "Cancelling keeps downloaded files.")
        let openNote = String(localized: "Downloads only while AvaNevis is open. You can continue later.")
        switch state {
        case .notInstalled where staged > 0:
            title = String(localized: "Partly downloaded")
            notes = [
                Self.staged(details, deviceName: deviceName),
                String(localized: "Continues only when you tap Continue download."),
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
                    ? String(localized: "On mobile data, hotspot, or Low Data Mode.")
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
            notes = [String(localized: "Checking file sizes and fingerprints before use.")]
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
                findsSpeakers
                    ? String(localized: "The installed speaker models can no longer be used. Update to find speakers.")
                    : String(localized: "The installed files have a fault that can garble words and are no longer used. Update before transcribing."),
                String(localized: "Current files stay on this \(deviceName) until the update is verified."),
            ]
            if staged > 0, let details {
                notes += [
                    String(localized: "\(Self.bytes(staged)) of \(Self.bytes(details.totalBytes)) update already on this \(deviceName)."),
                    String(localized: "Continues only when you tap Continue download."),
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
            title = String(localized: "Setup did not finish")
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
}

/// Setup of the downloadable model. A download starts in `perform` and nowhere
/// else, so only from a tap.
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

    /// `nil` until the first answer.
    private(set) var state: ModelSetupState?
    private(set) var facts: ModelFacts?
    private(set) var details: ModelProgressDetails?
    private(set) var freeBytes: Int64?
    private(set) var hasLoaded = false
    /// An answer that is not a state of the model, for example "busy".
    private(set) var notice: String?
    @ObservationIgnored private var restarting = false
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
    }

    convenience init(
        model: ModelID = ModelCatalogue.parakeetV3, services: AppServices, dependencies: SettingsDependencies, preferences: AppPreferences
    ) {
        self.init(
            model: model, setup: services.models, details: dependencies.modelDetails, storage: dependencies.storage,
            preferences: preferences, deviceName: SettingsDependencies.deviceName,
            problems: dependencies.downloadProblems,
            isInUse: {
                model == Self.speakers ? await Self.isFindingSpeakers(services: services) : await Self.isTranscribing(.parakeetV3, services: services)
            }
        )
    }

    var findsSpeakers: Bool { model == Self.speakers }

    var gate: DownloadGate { DownloadGate(facts: facts, details: details, freeBytes: freeBytes) }

    var presentation: ModelSetupPresentation? {
        state.map {
            ModelSetupPresentation(
                state: $0, details: details, deviceName: deviceName, findsSpeakers: findsSpeakers,
                updateProblem: ModelSetupPresentation.problem(for: problems.errors[model])
            )
        }
    }

    /// What removing deletes. The size of an older set is not known here, so no
    /// size is claimed for it.
    var removalMessage: String {
        if findsSpeakers {
            let size = facts?.downloadBytes.map(ModelSetupPresentation.bytes) ?? ""
            return String(localized: "Deletes the speaker models (\(size)) from this \(deviceName). Existing speaker labels and names stay. Download them again to find speakers.")
        }
        if state == .updateRequired {
            return String(localized: "Deletes the installed model and partial update from this \(deviceName). Recordings and transcripts stay. To use it again, download it again.")
        }
        let size = facts?.downloadBytes.map(ModelSetupPresentation.bytes) ?? ""
        return String(localized: "Deletes the model (\(size)) from this \(deviceName). Recordings and transcripts stay. To use it again, download it again.")
    }

    /// Follows the model until the task is cancelled. Never starts anything.
    func observe() async {
        // The stream starts with the current state. Its first value reads the facts
        // again, also when the page is opened again.
        var isFirst = true
        for await next in await setup.stateStream(of: model) {
            // Read before the state is shown, so a kept part is known when
            // "not installed" appears.
            if isFirst || state?.isSameKind(as: next) != true { await refresh() }
            isFirst = false
            state = next
        }
    }

    /// Reads the facts again, for example after the user made room.
    func refresh() async {
        await reading.ask {
            (await detailsProvider.facts(for: model, deviceName: deviceName),
             await detailsProvider.progressDetails(of: model),
             await storage.freeBytes())
        } use: {
            (facts, details, freeBytes) = $0
            hasLoaded = true
        }
    }

    /// - Parameter willDownload: called when the checks have let a download through,
    ///   before it starts. Not called when nothing is downloaded.
    func perform(_ action: ModelSetupPresentation.Action, willDownload: () -> Void = {}) async {
        notice = nil
        switch action {
        case .download, .continueDownload, .tryAgain, .update:
            await refresh()
            guard gate == .allowed else { return }
            willDownload()
            await install()
        case .cancel:
            await setup.cancel(model)
        case .checkFiles:
            if await isInUse() {
                notice = findsSpeakers
                    ? String(localized: "Finding speakers now. Wait until it finishes to check the models.")
                    : String(localized: "Model is transcribing. Wait until it finishes to check it.")
                return
            }
            do {
                if try await detailsProvider.checkFiles(of: model) {
                    notice = String(localized: "All files verified.")
                }
            } catch { report(error) }
        case .remove, .deletePartial, .tryRemovingAgain:
            if action != .deletePartial, await isInUse() {
                notice = findsSpeakers
                    ? String(localized: "Finding speakers now. Wait until it finishes to remove the models.")
                    : String(localized: "Model is transcribing. Wait until it finishes to remove it.")
                return
            }
            do {
                try await setup.remove(model)
                // Setting them up again is a new start, with the switch on.
                if findsSpeakers, action != .deletePartial { preferences.findsSpeakersAutomatically = true }
            } catch { report(error) }
            await refresh()
        }
    }

    /// The store uses the setting from the next start, so a running or waiting
    /// download is stopped and started again. What has arrived is kept.
    func setMobileData(_ allowed: Bool) async {
        preferences.allowCellularModelDownloads = allowed
        await detailsProvider.setMobileDataAllowed(allowed)
        switch state {
        case .waiting, .downloading: break
        default: return
        }
        guard !restarting else { return }
        restarting = true
        await setup.cancel(model)
        let current = await setup.state(of: model)
        restarting = false
        // It may have finished, or failed, in the meantime.
        guard current == .notInstalled || current == .updateRequired else { return }
        await install()
    }

    private func install() async {
        await detailsProvider.setMobileDataAllowed(preferences.allowCellularModelDownloads)
        problems.errors[model] = nil
        do {
            try await setup.install(model)
        } catch {
            // Cancelling is no failure, and it may already have been followed by
            // a new start.
            if ModelSetupPresentation.problem(for: error) != nil { problems.errors[model] = error }
            report(error)
        }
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
        guard let recordings = try? await services.library.recordings() else { return false }
        for recording in recordings {
            switch await services.speakerService.jobState(for: recording.id) {
            case .preparing, .running: return true
            default: continue
            }
        }
        return false
    }

    /// Whether the queue is using `engine` right now.
    static func isTranscribing(_ engine: EngineID, services: AppServices) async -> Bool {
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
            working[$0.id] != nil && $0.transcription == .pending && $0.transcriptionRequest?.engine == engine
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

    var isBusy: Bool {
        switch self {
        case .waiting, .downloading, .verifying, .preparing, .removing: true
        case .notInstalled, .ready, .updateRequired, .failed: false
        }
    }
}
