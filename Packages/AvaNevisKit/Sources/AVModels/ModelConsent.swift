import AVCore
import Foundation

/// Everything the user must be told before a model is downloaded. The setup
/// screen builds its download button from this value, so the button cannot
/// appear without the facts.
public struct ModelConsentFacts: Hashable, Sendable {
    public var modelName: String
    public var purpose: String
    public var downloadBytes: Int64
    /// The rounded size and the exact one: `632.2 MB (632,169,729 bytes)`.
    public var downloadSize: String
    /// Every place the files may come from, in words.
    public var source: String
    /// The first characters of the original's pinned revision.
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
            source: sourceDescription,
            revision: String(revision.prefix(7)),
            license: license,
            attribution: attribution,
            privacy: "Stays on this \(deviceName) and is used only here."
        )
    }
}
