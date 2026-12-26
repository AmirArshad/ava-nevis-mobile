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
    /// Non-nil when an arrival wants one window to switch to the Import tab. Claimed once via
    /// `takeTabSwitch()`, so with two iPad windows only one switches.
    private(set) var tabSwitchToken: UUID?

    @ObservationIgnored private let shelf: any SharedFileShelf
    @ObservationIgnored private let isAlreadyImported: @Sendable (ImportID) async throws -> Bool
    @ObservationIgnored private let access: @MainActor () -> RecordingStartAccess
    @ObservationIgnored private let isBusy: @MainActor () -> Bool
    @ObservationIgnored private let openForConfirm: @MainActor (SharedFile) -> Void
    @ObservationIgnored private var watch: Task<Void, Never>?

    init(
        shelf: any SharedFileShelf,
        isAlreadyImported: @escaping @Sendable (ImportID) async throws -> Bool = { _ in false },
        access: @escaping @MainActor () -> RecordingStartAccess = { .open },
        isBusy: @escaping @MainActor () -> Bool = { false },
        openForConfirm: @escaping @MainActor (SharedFile) -> Void = { _ in }
    ) {
        self.shelf = shelf
        self.isAlreadyImported = isAlreadyImported
        self.access = access
        self.isBusy = isBusy
        self.openForConfirm = openForConfirm
    }

    isolated deinit {
        watch?.cancel()
    }

    /// Watches the shelf for changes from the Share Extension (iPad side by side) without polling.
    func follow() {
        guard watch == nil else { return }
        watch = Task { [weak self, shelf] in
            for await _ in await shelf.changes() {
                guard let self, !Task.isCancelled else { return }
                await self.refreshAndAct()
            }
        }
    }

    func removeUnfinished() async {
        await shelf.removeUnfinished()
    }

    func load() async {
        do {
            let raw = try await shelf.files()
            var kept: [SharedFile] = []
            kept.reserveCapacity(raw.count)
            for item in raw {
                do {
                    if try await isAlreadyImported(item.id) {
                        // Already saved in the library (e.g. crash between saving and removing).
                        // Remove its waiting copy and never list it.
                        try? await shelf.remove(item.id)
                        continue
                    }
                } catch {
                    // The library cannot answer now: keep the file.
                }
                kept.append(item)
            }
            files = kept
            isUnreadable = false
        } catch {
            isUnreadable = true
        }
    }

    /// Loads the latest waiting files and acts on any new arrivals if the app is unlocked and ready.
    func refreshAndAct() async {
        await load()
        await actOnArrivals()
    }

    /// Acts on newly arrived files at most once, and only when the app is unlocked, first launch
    /// is finished and the launch sequence is far enough.
    func actOnArrivals() async {
        guard access() == .open else { return }
        let newFiles = files.filter(\.isNew)
        guard !newFiles.isEmpty else { return }

        let ids = Set(newFiles.map(\.id))
        // Mark shown immediately in memory so a concurrent call cannot act twice.
        for index in files.indices where ids.contains(files[index].id) {
            files[index].isNew = false
        }
        await shelf.markShown(ids)

        guard !isBusy() else { return }
        tabSwitchToken = UUID()
        if newFiles.count == 1 {
            openForConfirm(newFiles[0])
        }
    }

    /// Claims a pending tab switch once. Returns `true` for the first window only.
    func takeTabSwitch() -> Bool {
        guard tabSwitchToken != nil else { return false }
        tabSwitchToken = nil
        return true
    }

    /// Removes AvaNevis's copy after its recording was saved to the library.
    func removeAfterSave(_ id: ImportID) async {
        try? await shelf.remove(id)
        await load()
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
