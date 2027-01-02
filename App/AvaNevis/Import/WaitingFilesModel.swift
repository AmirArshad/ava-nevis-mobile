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
    /// The title of a file that could not be removed, until it is dismissed or gone.
    var notRemoved: String? { failedRemoval?.title }
    /// Their recordings are in the library, but the copies could not be removed. Never
    /// imported again.
    private(set) var alreadySaved: Set<ImportID> = []
    /// The library could not say whether these were imported already. They wait until it can.
    private(set) var unchecked: Set<ImportID> = []
    /// Non-nil when an arrival wants one window to switch to the Import tab. Claimed once via
    /// `takeTabSwitch()`, so with two iPad windows only one switches.
    private(set) var tabSwitchToken: UUID?

    @ObservationIgnored private let shelf: any SharedFileShelf
    @ObservationIgnored private let isAlreadyImported: @Sendable (ImportID) async throws -> Bool
    @ObservationIgnored private let access: @MainActor () -> RecordingStartAccess
    @ObservationIgnored private let isBusy: @MainActor () -> Bool
    @ObservationIgnored private let hasUnreadNotice: @MainActor () -> Bool
    @ObservationIgnored private let openForConfirm: @MainActor (SharedFile) -> Void
    @ObservationIgnored private let openStraight: @MainActor (SharedFile) -> Void
    /// The file whose notification was tapped, until it can be opened.
    @ObservationIgnored private(set) var tapped: ImportID?
    @ObservationIgnored private var watch: Task<Void, Never>?
    /// The latest reading of the folder. Each waits for the one before it, so that an older
    /// list never replaces a newer one.
    @ObservationIgnored private var reading: Task<Void, Never>?
    private var failedRemoval: SharedFile?
    /// Acted on by this run of the app. A reading can be older than the note in the folder.
    @ObservationIgnored private var actedOn: Set<ImportID> = []

    init(
        shelf: any SharedFileShelf,
        isAlreadyImported: @escaping @Sendable (ImportID) async throws -> Bool = { _ in false },
        access: @escaping @MainActor () -> RecordingStartAccess = { .open },
        isBusy: @escaping @MainActor () -> Bool = { false },
        hasUnreadNotice: @escaping @MainActor () -> Bool = { false },
        openForConfirm: @escaping @MainActor (SharedFile) -> Void = { _ in },
        openStraight: @escaping @MainActor (SharedFile) -> Void = { _ in }
    ) {
        self.shelf = shelf
        self.isAlreadyImported = isAlreadyImported
        self.access = access
        self.isBusy = isBusy
        self.hasUnreadNotice = hasUnreadNotice
        self.openForConfirm = openForConfirm
        self.openStraight = openStraight
    }

    isolated deinit {
        watch?.cancel()
    }

    /// Watches the shelf for changes from the Share Extension (iPad side by side) without polling.
    func follow() {
        guard watch == nil else { return }
        watch = Task { [weak self, shelf] in
            let changes = await shelf.changes()
            // What arrived before the subscription.
            await self?.refreshAndAct()
            for await _ in changes {
                guard let self, !Task.isCancelled else { return }
                await self.refreshAndAct()
            }
        }
    }

    func removeUnfinished() async {
        await shelf.removeUnfinished()
    }

    /// Shows what is in the folder from now on, or later.
    func load() async {
        let earlier = reading
        let mine = Task {
            await earlier?.value
            await read()
        }
        reading = mine
        await mine.value
    }

    private func read() async {
        let found: [SharedFile]
        do { found = try await shelf.files() } catch {
            isUnreadable = true
            return
        }
        var kept: [SharedFile] = [], saved: Set<ImportID> = [], unknown: Set<ImportID> = []
        for var file in found {
            if actedOn.contains(file.id) { file.isNew = false }
            do {
                if try await isAlreadyImported(file.id) {
                    // The app stopped between saving and removing, or the removal failed.
                    do {
                        try await shelf.remove(file.id)
                        continue
                    } catch {
                        saved.insert(file.id)
                        // Said once. The row goes on saying it.
                        if !alreadySaved.contains(file.id) { failedRemoval = file }
                    }
                }
            } catch {
                unknown.insert(file.id)
            }
            kept.append(file)
        }
        files = kept
        alreadySaved = saved
        unchecked = unknown
        isUnreadable = false
        if let failed = failedRemoval, !kept.contains(where: { $0.id == failed.id }) { failedRemoval = nil }
    }

    /// Whether the file may go into the import now.
    func canImport(_ id: ImportID) -> Bool {
        !alreadySaved.contains(id) && !unchecked.contains(id) && !removing.contains(id)
    }

    /// Loads the latest waiting files and acts on any new arrivals if the app is unlocked and ready.
    func refreshAndAct() async {
        await load()
        await actOnArrivals()
    }

    /// The notification for this file was tapped. The tap is kept before this returns; reading
    /// the folder can take longer than the system waits for an answer. While the app is
    /// starting or locked the tap waits.
    /// - Returns: The work that opens the file, when it can begin now.
    @discardableResult
    func openTapped(_ id: ImportID) -> Task<Void, Never>? {
        tapped = id
        guard access() == .open else { return nil }
        return Task {
            await refreshAndAct()
            // Imported or removed already, or it would open much later.
            if access() == .open, tapped == id { tapped = nil }
        }
    }

    /// Acts on newly arrived files at most once, and only when the app is unlocked, first launch
    /// is finished and the launch sequence is far enough.
    func actOnArrivals() async {
        guard access() == .open else { return }
        // A window could not take it before the app was locked.
        if tabSwitchToken != nil { tabSwitchToken = UUID() }
        let newFiles = files.filter { $0.isNew && canImport($0.id) }
        let asked = files.first { $0.id == tapped && canImport($0.id) }
        if let asked {
            tapped = nil
            tabSwitchToken = UUID()
            // An import would take away a notice that is told only once. The file stays in the list.
            if !hasUnreadNotice() { openStraight(asked) }
        }
        guard !newFiles.isEmpty else { return }

        let ids = Set(newFiles.map(\.id))
        // Mark shown immediately in memory so a concurrent call cannot act twice.
        actedOn.formUnion(ids)
        for index in files.indices where ids.contains(files[index].id) {
            files[index].isNew = false
        }
        await shelf.markShown(ids)

        guard asked == nil else { return }
        // The app may have been locked meanwhile, or a recording begun. The list has them.
        guard access() == .open, !isBusy() else { return }
        tabSwitchToken = UUID()
        if newFiles.count == 1, !hasUnreadNotice(), files.contains(where: { $0.id == newFiles[0].id }) {
            openForConfirm(newFiles[0])
        }
    }

    /// Claims a pending tab switch once. Returns `true` for the first window only.
    func takeTabSwitch() -> Bool {
        guard tabSwitchToken != nil, access() == .open else { return false }
        tabSwitchToken = nil
        return true
    }

    /// Marks deferred arrivals as seen and clears any queued tab switch without switching away
    /// from an explicit destination (such as opening Library or Import from onboarding). The
    /// shared files remain safely listed and badged in Import.
    func acknowledgeArrivalsWithoutSwitching() async {
        tabSwitchToken = nil
        let ids = Set(files.filter(\.isNew).map(\.id))
        guard !ids.isEmpty else { return }
        actedOn.formUnion(ids)
        for index in files.indices where ids.contains(files[index].id) {
            files[index].isNew = false
        }
        await shelf.markShown(ids)
    }

    /// The recording of this file is in the library. Reading the folder removes the copy, and
    /// keeps it in sight when that fails.
    func tidyAfterSave() async { await load() }

    /// Removes AvaNevis's copy. The screen asks first.
    func remove(_ id: ImportID) async {
        guard let file = files.first(where: { $0.id == id }), removing.insert(id).inserted else { return }
        defer { removing.remove(id) }
        failedRemoval = nil
        do {
            try await shelf.remove(id)
        } catch {
            failedRemoval = file
        }
        await load()
    }

    func dismissNotRemoved() { failedRemoval = nil }
}
