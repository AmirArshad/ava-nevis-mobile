import SwiftUI

/// "Delete exported files": counts first, so that the question names what goes.
@MainActor
@Observable
final class ExportsModel {
    private let storage: any StorageReporting
    /// `nil` until counted.
    private(set) var files: ExportedFiles?
    private(set) var isDeleting = false
    private(set) var problem: String?
    /// The question is on screen.
    var isAsking = false

    init(storage: any StorageReporting) { self.storage = storage }

    var canDelete: Bool { !isDeleting && (files?.count ?? 0) > 0 }

    func load() async { files = await storage.exportedFiles() }

    /// Counts again: the Files app can have changed the folder meanwhile.
    func ask() async {
        problem = nil
        await load()
        isAsking = canDelete
    }

    /// The user has confirmed.
    func delete() async {
        guard !isDeleting else { return }
        isDeleting = true
        defer { isDeleting = false }
        do {
            try await storage.deleteExportedFiles()
        } catch {
            problem = String(localized: "Some exported files could not be deleted. Try again.")
        }
        await load()
    }

    var question: String {
        let files = files ?? ExportedFiles()
        let size = files.bytes.formatted(.byteCount(style: .file))
        return String(localized: "This deletes \(files.count) files (\(size)) in the Exports folder. Recordings and transcripts in AvaNevis stay.")
    }
}
