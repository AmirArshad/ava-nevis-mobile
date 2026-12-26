import AVCore
import Foundation

/// Where a file came from, and what follows from it. The rest of the import does not ask.
enum ImportOrigin: Equatable, Sendable {
    /// A file of another app, from the system's file dialog. Its access is opened and closed,
    /// and the system may have to fetch it first.
    case files
    /// A copy Photos handed over, in a folder from `MediaImporter.makeInbox`. The folder is
    /// removed however the import ends.
    case photos(inbox: URL)
    /// A copy that waits in AvaNevis because another app shared it. It outlives the import
    /// unless that ends with a saved recording.
    case shared(ImportID)

    var opensAccess: Bool { self == .files }
    /// Only a file from another app's document picker may still need to be fetched to the device.
    var needsFetch: Bool { self == .files }

    var temporaryFolder: URL? {
        switch self {
        case .files, .shared: nil
        case .photos(let inbox): inbox
        }
    }

    /// Named when the file cannot be brought to the device and nothing more is known.
    var source: ImportState.Source {
        switch self {
        case .files, .shared: .elsewhere
        case .photos: .photos
        }
    }
}
