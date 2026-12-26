import AVCore
import SwiftUI

/// The files that other apps shared and that wait in AvaNevis. One for the whole app, so that
/// every window shows the same.
///
/// A file leaves only when its recording is in the library or when the person removes it.
@MainActor
@Observable
final class WaitingFilesModel {
    /// The latest first. The file the import is busy with stays in it.
    private(set) var files: [SharedFile] = []
    /// The folder could not be read. `files` is what was known before.
    private(set) var isUnreadable = false
    /// Files whose copy is being removed. Their buttons are off.
    private(set) var removing: Set<ImportID> = []
    /// The title of a file that could not be removed, until it is dismissed.
    private(set) var notRemoved: String?

    @ObservationIgnored private let shelf: any SharedFileShelf

    init(shelf: any SharedFileShelf) { self.shelf = shelf }

    func load() async {
        do {
            files = try await shelf.files()
            isUnreadable = false
        } catch {
            isUnreadable = true
        }
    }

    /// Removes AvaNevis's copy. The screen asks first.
    func remove(_ id: ImportID) async {
        guard let file = files.first(where: { $0.id == id }), removing.insert(id).inserted else { return }
        defer { removing.remove(id) }
        notRemoved = nil
        do {
            try await shelf.remove(id)
        } catch {
            notRemoved = file.title
        }
        await load()
    }

    func dismissNotRemoved() { notRemoved = nil }
}
