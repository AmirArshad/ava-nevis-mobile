import Foundation

// Model setup as the rest of the app sees it. AVModels implements
// `ModelSetupService` for catalogue models (Parakeet). Apple's speech language
// pack is a system asset with the same states but no size and no pin: iOS
// reports progress only and updates installed assets by itself.

public enum ModelKind: String, Codable, Sendable {
    /// Files the app downloads from a pinned source and verifies itself.
    case pinnedDownload
    /// An asset iOS downloads and keeps up to date after the app asks for it.
    case systemAsset
}

public struct ModelDescriptor: Hashable, Identifiable, Codable, Sendable {
    public var id: ModelID
    public var name: String
    /// What it is for, in one plain sentence. Shown before any download.
    public var purpose: String
    public var kind: ModelKind
    /// Bytes to download. `nil` for a system asset: the system exposes no size,
    /// and the app must say so and not invent one.
    public var downloadSize: Int64?
    /// Where the files come from, for the consent screen (`huggingface.co/...`).
    public var source: String?
    /// The pinned revision. `nil` for a system asset.
    public var revision: String?
    /// Which variant of the files is pinned, for example `int8-v2`. `nil` for a
    /// system asset. An engine loads only the variant it was built for.
    public var variant: String?
    public var license: String?
    /// The credit the licence asks for, shown in the notices screen.
    public var attribution: String?

    public init(
        id: ModelID,
        name: String,
        purpose: String,
        kind: ModelKind,
        downloadSize: Int64?,
        source: String?,
        revision: String?,
        variant: String? = nil,
        license: String?,
        attribution: String?
    ) {
        self.id = id
        self.name = name
        self.purpose = purpose
        self.kind = kind
        self.downloadSize = downloadSize
        self.source = source
        self.revision = revision
        self.variant = variant
        self.license = license
        self.attribution = attribution
    }
}

public enum ModelWaitReason: String, Codable, Sendable {
    /// No connection, or the system is holding the transfer for Wi-Fi.
    case waitingForConnection
    case waitingForWiFi
}

public enum ModelSetupState: Hashable, Sendable {
    case notInstalled
    /// The user agreed and the download has not been able to start or go on.
    case waiting(ModelWaitReason)
    /// `totalBytes` is `nil` for a system asset.
    case downloading(receivedBytes: Int64, totalBytes: Int64?, fraction: Double)
    /// Every file is being hashed against the pinned manifest.
    case verifying
    /// Installed and loading for the first time. Can take over a minute.
    case preparing
    case ready
    /// An older set of files is installed and the pinned set is not. The older
    /// set is never used: the model cannot run until the pinned set is installed.
    /// It stays on the device until the pinned set has been verified, so a failed
    /// or cancelled update loses nothing. `install` starts the update.
    case updateRequired
    case removing
    /// Nothing partial counts as installed. `code` is stable; `message` is for the user.
    case failed(code: String, message: String)
}

public enum ModelSetupError: Error, Hashable, Sendable {
    case unknownModel(ModelID)
    case notEnoughStorage(neededBytes: Int64, freeBytes: Int64)
    /// A file did not match its pinned size or hash: its SHA-256, or its git blob
    /// SHA-1 where the source publishes no SHA-256. Nothing was installed.
    case verificationFailed(file: String)
    case downloadFailed(String)
    case cancelled
    case busy
}

public protocol ModelSetupService: Sendable {
    func models() async -> [ModelDescriptor]
    func state(of model: ModelID) async -> ModelSetupState

    /// A new stream for each caller. It starts with the current state.
    func stateStream(of model: ModelID) async -> AsyncStream<ModelSetupState>

    /// Starts or resumes the download. Call only after the user has seen the
    /// size and agreed: this is the consent point, and the only place in the app
    /// that opens a network connection.
    func install(_ model: ModelID) async throws(ModelSetupError)

    /// Stops a download. What was there before stays as it was.
    func cancel(_ model: ModelID) async

    /// Deletes only app-managed files of this model.
    func remove(_ model: ModelID) async throws(ModelSetupError)

    /// The folder of an installed model that may be used: always the pinned set,
    /// never an older one (see `updateRequired`). `nil` while it is being
    /// checked or removed, and after a check or removal that failed. Reads no
    /// file contents: to load the model, ask `verifiedLocation`.
    func installedLocation(of model: ModelID) async -> URL?

    /// The folder to load the model from: `installedLocation`, once every file has
    /// been hashed in this run of the app. The first call can take seconds.
    /// `nil` if there is no such model or a file is not what was installed.
    func verifiedLocation(of model: ModelID) async -> URL?
}

extension ModelSetupService {
    /// For services that hold no files of their own, such as test doubles.
    public func verifiedLocation(of model: ModelID) async -> URL? { await installedLocation(of: model) }
}
