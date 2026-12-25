import AVCore
import Foundation

/// Everything the user must be told before a model is downloaded. The setup
/// screen builds its download button from this value, so the button cannot
/// appear without the facts.
public struct ModelConsentFacts: Hashable, Sendable {
    public var modelName: String
    public var purpose: String
    public var downloadBytes: Int64
    /// The rounded size and the exact one: `483.1 MB (483,105,645 bytes)`.
    public var downloadSize: String
    public var sourceHost: String
    public var repository: String
    /// The first characters of the pinned revision.
    public var revision: String
    public var license: String
    public var attribution: String
    /// Where the model is kept and used.
    public var privacy: String
}

extension PinnedModel {
    /// Pure: the same model, device name and locale always give the same facts.
    /// - Parameter deviceName: `iPhone` or `iPad`.
    public func consentFacts(deviceName: String, locale: Locale = .current) -> ModelConsentFacts {
        let bytes = totalSizeBytes
        let rounded = bytes.formatted(.byteCount(style: .file).locale(locale))
        let exact = bytes.formatted(.number.locale(locale))
        return ModelConsentFacts(
            modelName: name,
            purpose: purpose,
            downloadBytes: bytes,
            downloadSize: "\(rounded) (\(exact) bytes)",
            sourceHost: host,
            repository: repository,
            revision: String(revision.prefix(7)),
            license: license,
            attribution: attribution,
            privacy: "Stays on this \(deviceName) and is used only on this device."
        )
    }
}
