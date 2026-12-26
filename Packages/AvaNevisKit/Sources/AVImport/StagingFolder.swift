import AVCore
import Foundation

/// `AppDirectories.importStaging`. One folder for each import, named by its ID, with the note
/// `import.json` and the audio while it is written; and folders for copies that the system
/// hands over (`inbox-…`). Nothing here is needed after the process that made it.
struct StagingFolder: Sendable {
    /// Says which import a folder belonged to. It is removed first, so what is left of an
    /// import that has ended, well or not, is never reported as cut off.
    struct Note: Codable, Hashable {
        var id: ImportID
        var title: String
    }

    static let noteName = "import.json"
    private static let inboxPrefix = "inbox-"

    let url: URL

    func folder(_ id: ImportID) -> URL { url.appendingPathComponent(id.rawValue, isDirectory: true) }

    func make(_ note: Note) throws -> URL {
        let folder = try makeFolder(note.id.rawValue)
        let file = folder.appendingPathComponent(Self.noteName, isDirectory: false)
        try DurableFile.writeAtomically(JSONEncoder().encode(note), to: file)
        Self.protect(file)
        return folder
    }

    func makeInbox() throws -> URL { try makeFolder(Self.inboxPrefix + UUID().uuidString.lowercased()) }

    private func makeFolder(_ name: String) throws -> URL {
        // A link in its place would lead the import's files to another folder.
        if Self.type(of: url) == S_IFLNK { unlink(url.path) }
        let folder = url.appendingPathComponent(name, isDirectory: true)
        try DurableFile.createDirectory(folder)
        Self.protect(url)
        Self.protect(folder)
        return folder
    }

    func remove(_ id: ImportID) { remove(id.rawValue) }

    func remove(_ name: String) {
        // Without the slash that a folder's address ends with, a link is a link.
        let path = url.path + "/" + name
        if Self.type(of: URL(fileURLWithPath: path, isDirectory: false)) == S_IFDIR { unlink(path + "/" + Self.noteName) }
        // Removes links, never what they lead to.
        try? FileManager.default.removeItem(atPath: path)
    }

    /// Does nothing for a folder that `makeInbox` did not make.
    func removeInbox(_ folder: URL) {
        let name = folder.lastPathComponent
        guard name.hasPrefix(Self.inboxPrefix), folder.deletingLastPathComponent().standardizedFileURL.path == url.standardizedFileURL.path
        else { return }
        remove(name)
    }

    /// Everything that is there, with the notes. Leaves out a folder whose note cannot be read
    /// now, as before the first unlock: a later launch can still tell about it.
    func leftovers() -> [(name: String, note: Note?)] {
        guard Self.type(of: url) == S_IFDIR else { return [] }
        return ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted().compactMap { name in
            let file = url.appendingPathComponent(name, isDirectory: true).appendingPathComponent(Self.noteName, isDirectory: false)
            guard Self.type(of: url.appendingPathComponent(name, isDirectory: false)) == S_IFDIR, Self.type(of: file) == S_IFREG else { return (name, nil) }
            guard let data = try? Data(contentsOf: file) else { return nil }
            return (name, try? JSONDecoder().decode(Note.self, from: data))
        }
    }

    /// `nil` when there is nothing. Links are not followed.
    private static func type(of url: URL) -> mode_t? {
        var info = stat()
        return lstat(url.path, &info) == 0 ? info.st_mode & S_IFMT : nil
    }

    /// As the library's files: see `LibraryFolder.protect` in AVLibrary.
    static func protect(_ url: URL) {
        #if os(iOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path
        )
        #endif
    }
}
