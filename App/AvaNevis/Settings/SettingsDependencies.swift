import AVCore
import AVLibrary
import AVModels
import AVSharedFiles
import AVTranscription
import AVWork
import os
import SwiftUI

// What the setup screens need beyond the interfaces in `AVCore`. Each protocol
// is as small as its screen, and the real services conform below.

/// Everything the user is told before a model is downloaded by the app.
struct ModelFacts: Hashable, Sendable {
    var name: String
    var purpose: String
    /// `nil` means the size is not known, and then nothing may be downloaded.
    var downloadBytes: Int64?
    /// Every place the files may come from, in words.
    var source: String
    var revision: String
    var license: String
    var attribution: String
}

struct ModelProgressDetails: Hashable, Sendable {
    /// Bytes of an unfinished download that are already on the device.
    var stagedBytes: Int64
    var totalBytes: Int64
    /// Free space the install asks for right now.
    var neededBytes: Int64
    /// The part of it that is kept for other downloads under way.
    var reservedBytes: Int64 = 0
    var installedRevision: String?
}

protocol ModelSetupDetailsProviding: Sendable {
    func facts(for model: ModelID, deviceName: String) async -> ModelFacts?
    func progressDetails(of model: ModelID) async -> ModelProgressDetails?
    /// `false` when nothing is installed.
    func checkFiles(of model: ModelID) async throws(ModelSetupError) -> Bool
    /// Also for the downloads that run or wait. Starts none.
    func setMobileDataAllowed(_ allowed: Bool) async
    /// Deletes what an unfinished download left, and nothing that is installed.
    func deletePartial(of model: ModelID) async throws(ModelSetupError)
}

/// Apple's speech language packs, which iOS downloads and manages.
protocol SpeechLanguageSetup: Sendable {
    var isDeviceSupported: Bool { get }
    /// `nil` when the system does not have the language.
    func descriptor(for language: String) async -> ModelDescriptor?
    func stateStream(for language: String) async -> AsyncStream<ModelSetupState>
    /// Call only after the user agreed.
    func install(language: String) async throws(ModelSetupError)
    func cancel(language: String) async
    func release(language: String) async
    /// The languages whose pack this app has claimed.
    func reservedLanguages() async -> [String]
}

extension SpeechLanguageSetup {
    func reservedLanguages() async -> [String] { [] }

    /// Two codes can mean the same pack, `de` and `de-DE`.
    func isSamePack(_ one: String, _ other: String) async -> Bool {
        if one == other { return true }
        guard let pack = await descriptor(for: one)?.id else { return false }
        return await descriptor(for: other)?.id == pack
    }
}

protocol BackupSettingApplying: Sendable {
    /// When it throws, the recordings are as they were, with one exception:
    /// `TemporaryFilesNotExcluded`. Then they follow the choice.
    func setIncludedInDeviceBackup(_ included: Bool) async throws
}

/// A folder with temporary copies of recordings could not be left out of backups. It
/// says nothing about the saved recordings.
struct TemporaryFilesNotExcluded: Error {}

struct StorageUsage: Hashable, Sendable {
    /// Saved and unfinished recordings, without what was deleted.
    var recordings: Int64
    /// What Recently Deleted still holds. `nil` when it could not be read.
    var recentlyDeleted: Int64?
    var models: Int64
    var exports: Int64
    /// `nil` when the system does not say.
    var free: Int64?
}

/// What lies in the Exports folder, whoever put it there.
struct ExportedFiles: Hashable, Sendable {
    var count = 0
    var bytes: Int64 = 0
}

protocol StorageReporting: Sendable {
    func usage() async -> StorageUsage
    func freeBytes() async -> Int64?
    /// Makes the Exports folder, so that the Files app shows it.
    func prepareExports() async throws
    func exportedFiles() async -> ExportedFiles
    /// Empties the Exports folder and touches nothing else. Goes on after a file
    /// that cannot be deleted, and then throws.
    func deleteExportedFiles() async throws
}

// MARK: - The real services

extension PinnedModelStore: ModelSetupDetailsProviding {
    func facts(for model: ModelID, deviceName: String) async -> ModelFacts? {
        guard let facts = consentFacts(for: model, deviceName: deviceName) else { return nil }
        return ModelFacts(
            name: facts.modelName, purpose: facts.purpose, downloadBytes: facts.downloadBytes,
            source: facts.source, revision: facts.revision,
            license: facts.license, attribution: facts.attribution
        )
    }

    func progressDetails(of model: ModelID) async -> ModelProgressDetails? {
        guard let details = await details(of: model) else { return nil }
        return ModelProgressDetails(
            stagedBytes: details.stagedBytes, totalBytes: details.totalBytes, neededBytes: details.neededBytes,
            reservedBytes: details.reservedBytes,
            installedRevision: details.installedRevision
        )
    }

    func checkFiles(of model: ModelID) async throws(ModelSetupError) -> Bool { try await verifyInstalled(model) }

    func setMobileDataAllowed(_ allowed: Bool) async { setAllowsCellular(allowed) }

    func deletePartial(of model: ModelID) async throws(ModelSetupError) { try await discardPartial(model) }
}

extension AppleSpeechAssets: SpeechLanguageSetup {}

extension FileRecordingLibrary: BackupSettingApplying {}

/// The backup choice on the real folders. The library covers the recordings.
/// Four more folders hold temporary copies of the user's words and are never backed up:
/// unfinished captures, the transcription jobs with their pieces of text, files that are
/// being imported, and waiting copies shared from other apps.
struct DeviceBackupSetting: BackupSettingApplying {
    let library: any BackupSettingApplying
    let directories: AppDirectories
    let sharedFiles: SharedFileFolder?
    private static let log = Logger(subsystem: "AvaNevis", category: "backup")

    init(library: any BackupSettingApplying, directories: AppDirectories, sharedFiles: SharedFileFolder? = nil) {
        self.library = library
        self.directories = directories
        self.sharedFiles = sharedFiles
    }

    /// A folder that fails does not keep the choice from the others or from the
    /// library. What fails is logged here. The library's error is the one that is
    /// thrown: only without it did the recordings take the choice.
    func setIncludedInDeviceBackup(_ included: Bool) async throws {
        let allExcluded = excludeWorkingFolders()
        do { try await library.setIncludedInDeviceBackup(included) } catch {
            Self.log.error("Backup choice not applied to the recordings: \(FailureCodes.text(error), privacy: .public)")
            throw error
        }
        if !allExcluded { throw TemporaryFilesNotExcluded() }
    }

    /// Call at every launch, as Apple advises. `nil`: not answered yet, and then
    /// only the working folders are left out. A failure is logged and stops nothing.
    func applyAtLaunch(_ choice: Bool?) async {
        if let choice { try? await setIncludedInDeviceBackup(choice) } else { _ = excludeWorkingFolders() }
    }

    /// Whether every folder is left out of backups now.
    private func excludeWorkingFolders() -> Bool {
        var allExcluded = true
        func attempt(_ name: String, _ work: () throws -> Void) {
            do { try work() } catch {
                allExcluded = false
                Self.log.error("Not left out of backups: \(name, privacy: .public), \(FailureCodes.text(error), privacy: .public)")
            }
        }
        for folder in [directories.captures, directories.transcriptionJobs, directories.workQueue, directories.importStaging] {
            attempt(folder.lastPathComponent) {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                var url = folder
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try url.setResourceValues(values)
            }
        }
        attempt("shared files") { try sharedFiles?.ensureProtectedAndExcluded() }
        return allExcluded
    }
}

/// Sizes of the app's own folders, read from disk when asked.
struct DeviceStorage: StorageReporting {
    let directories: AppDirectories
    let library: any RecordingLibrary
    let sharedFiles: SharedFileFolder?

    init(directories: AppDirectories, library: any RecordingLibrary, sharedFiles: SharedFileFolder? = nil) {
        self.directories = directories
        self.library = library
        self.sharedFiles = sharedFiles
    }

    @concurrent func usage() async -> StorageUsage {
        StorageUsage(
            recordings: Self.size(of: directories.recordings)
                + Self.size(of: directories.captures)
                + Self.size(of: directories.importStaging)
                + (sharedFiles?.byteCount() ?? 0),
            // It lies beside the recordings folder, so nothing is counted twice.
            recentlyDeleted: try? await library.recentlyDeletedByteCount(),
            models: Self.size(of: directories.models) + Self.size(of: directories.modelStaging),
            exports: Self.files(in: directories.exports).bytes,
            free: Self.free(at: directories)
        )
    }

    @concurrent func freeBytes() async -> Int64? { Self.free(at: directories) }

    @concurrent func prepareExports() async throws {
        try FileManager.default.createDirectory(at: directories.exports, withIntermediateDirectories: true)
    }

    @concurrent func exportedFiles() async -> ExportedFiles { Self.files(in: directories.exports) }

    @concurrent func deleteExportedFiles() async throws {
        let folder = directories.exports
        let values = try? URL(fileURLWithPath: folder.path).resourceValues(forKeys: [.isSymbolicLinkKey])
        // A link could lead into the library.
        guard values?.isSymbolicLink != true else { throw CocoaError(.fileWriteUnknown) }
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        var failure: (any Error)?
        for item in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            do {
                try FileManager.default.removeItem(at: item)
            } catch CocoaError.fileNoSuchFile {
                // Deleted in the Files app just now.
            } catch {
                failure = failure ?? error
            }
        }
        if let failure { throw failure }
    }

    private static func free(at directories: AppDirectories) -> Int64? {
        // Documents, because the private root may not have been made yet.
        let folder = directories.exports.deletingLastPathComponent()
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        // Zero is also what volumes without this figure report.
        return values?.volumeAvailableCapacityForImportantUsage.flatMap { $0 > 0 ? $0 : nil }
    }

    static func size(of folder: URL) -> Int64 { files(in: folder).bytes }

    private static func files(in folder: URL) -> ExportedFiles {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey]
        guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys)) else { return ExportedFiles() }
        var found = ExportedFiles()
        for case let file as URL in files {
            guard let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
            found.count += 1
            found.bytes += Int64(values.totalFileAllocatedSize ?? 0)
        }
        return found
    }
}

// MARK: - Environment

/// What the Settings, first-launch and app-lock screens use besides
/// `AppServices` and `AppPreferences`. Read with
/// `@Environment(SettingsDependencies.self)`; built once, where the live
/// services are built.
@MainActor
@Observable
final class SettingsDependencies {
    let modelDetails: any ModelSetupDetailsProviding
    let speech: any SpeechLanguageSetup
    let backup: any BackupSettingApplying
    let storage: any StorageReporting
    /// One for the whole app, shared by all its windows.
    let appLock: AppLockController
    let downloadProblems = ModelDownloadProblems()
    /// Whether any model may work after the app is left. Without it the switch would do nothing.
    let canWorkInBackground: Bool

    init(
        modelDetails: any ModelSetupDetailsProviding,
        speech: any SpeechLanguageSetup,
        backup: any BackupSettingApplying,
        storage: any StorageReporting,
        appLock: AppLockController,
        canWorkInBackground: Bool = OffScreenRules().allowsAny
    ) {
        self.modelDetails = modelDetails
        self.speech = speech
        self.backup = backup
        self.storage = storage
        self.appLock = appLock
        self.canWorkInBackground = canWorkInBackground
    }

    /// `iPhone` or `iPad`, for sentences that say where something happens.
    ///
    /// By the model, not the idiom: an app made for iPhone has the idiom of a phone on an iPad too.
    static var deviceName: String { UIDevice.current.model.hasPrefix("iPad") ? "iPad" : "iPhone" }
}
