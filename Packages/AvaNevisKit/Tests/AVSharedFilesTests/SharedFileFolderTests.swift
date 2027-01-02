import AVCore
import Foundation
import Testing
@testable import AVSharedFiles

private struct FixedFreeStorage: FreeStorageProvider {
    let bytes: Int64?
    func freeBytes(at url: URL) -> Int64? { bytes }
}

private final class TempBox {
    let root: URL
    let sources: URL
    let shelfRoot: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("AVSharedFilesTests-\(UUID().uuidString)", isDirectory: true)
        sources = root.appendingPathComponent("sources", isDirectory: true)
        shelfRoot = root.appendingPathComponent("SharedFiles", isDirectory: true)
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
    }

    deinit {
        // Restore permissions if a test locked a folder.
        chmod(shelfRoot.path, 0o755)
        chmod(shelfRoot.appendingPathComponent("waiting").path, 0o755)
        try? FileManager.default.removeItem(at: root)
    }

    func makeSource(name: String = "Meeting.m4a", bytes: Data = Data("fake audio bytes".utf8)) throws -> URL {
        let url = sources.appendingPathComponent(name)
        try bytes.write(to: url)
        return url
    }
}

/// Waits for the mark. macOS 27 answers before it has finished: when a mark is taken away and set
/// again at once, it can be gone for a moment and come back by itself.
private func isLeftOutOfBackups(_ folder: URL) async throws -> Bool {
    let end = ContinuousClock.now + .seconds(10)
    while true {
        let values = try URL(fileURLWithPath: folder.path).resourceValues(forKeys: [.isExcludedFromBackupKey])
        if values.isExcludedFromBackup == true { return true }
        if ContinuousClock.now > end { return false }
        try await Task.sleep(for: .milliseconds(20))
    }
}

@Suite(.timeLimit(.minutes(1)))
struct SharedFileFolderTests {

    @Test func missingFolderIsEmptyListButUnreadableFolderThrows() async throws {
        let box = try TempBox()
        let shelf = SharedFileFolder(root: box.shelfRoot)

        // Never created yet -> empty list.
        #expect(try await shelf.files().isEmpty)

        // Create and make unreadable -> must throw, never empty list.
        let src = try box.makeSource()
        _ = try await shelf.receive(from: src)
        let waiting = box.shelfRoot.appendingPathComponent("waiting")
        chmod(waiting.path, 0o000)
        defer { chmod(waiting.path, 0o755) }

        await #expect(throws: SharedFileShelfError.notReadable) {
            _ = try await shelf.files()
        }
    }

    @Test func unavailableShelfThrowsOnFilesAndRemove() async throws {
        let shelf = UnavailableSharedFileShelf()
        await #expect(throws: SharedFileShelfError.unavailable) {
            _ = try await shelf.files()
        }
        await #expect(throws: SharedFileShelfError.unavailable) {
            try await shelf.remove(ImportID())
        }
    }

    @Test func sourceIsUnchangedAndNeverHardLinked() async throws {
        let box = try TempBox()
        let payload = Data(repeating: 0xAB, count: 64 * 1024)
        let src = try box.makeSource(name: "Interview.m4a", bytes: payload)

        // Set explicit mtime so we can check dates are untouched.
        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: fixedDate], ofItemAtPath: src.path)
        var beforeStat = stat()
        #expect(lstat(src.path, &beforeStat) == 0)

        let shelf = SharedFileFolder(root: box.shelfRoot)
        let received = try await shelf.receive(from: src)

        // Check source bytes, name, inode, link count, and mtime are unchanged.
        #expect(FileManager.default.fileExists(atPath: src.path))
        #expect(try Data(contentsOf: src) == payload)
        var afterStat = stat()
        #expect(lstat(src.path, &afterStat) == 0)
        #expect(afterStat.st_ino == beforeStat.st_ino)
        #expect(afterStat.st_nlink == 1)
        #expect(afterStat.st_mtimespec.tv_sec == beforeStat.st_mtimespec.tv_sec)

        // Copy has same bytes, distinct inode, link count 1 (not a hard link).
        #expect(try Data(contentsOf: received.file) == payload)
        var copyStat = stat()
        #expect(lstat(received.file.path, &copyStat) == 0)
        #expect(copyStat.st_ino != beforeStat.st_ino)
        #expect(copyStat.st_nlink == 1)

        // Removing the waiting file leaves source untouched.
        try await shelf.remove(received.id)
        #expect(try Data(contentsOf: src) == payload)
        #expect(try await shelf.files().isEmpty)
    }

    @Test func chunkedCopyReportsProgressAndRespects200MBReserve() async throws {
        let box = try TempBox()
        let payload = Data(repeating: 0x55, count: 100_000)
        let src = try box.makeSource(name: "Long.wav", bytes: payload)

        // Insufficient space (below size + 200 MB) -> refused on chunked copy.
        let tightShelf = SharedFileFolder(
            root: box.shelfRoot,
            storage: FixedFreeStorage(bytes: SharedFileFolder.storageReserve + 50_000),
            allowClone: false,
            chunkSize: 4096
        )
        await #expect(throws: SharedFileReceiveError.notEnoughSpace(needed: Int64(payload.count) + SharedFileFolder.storageReserve)) {
            _ = try await tightShelf.receive(from: src)
        }
        #expect(try await tightShelf.files().isEmpty)

        // Unknown free space never refuses.
        final class ProgressBox: @unchecked Sendable {
            let lock = NSLock()
            var values: [Double] = []
            func append(_ v: Double) { lock.withLock { values.append(v) } }
        }
        let progressBox = ProgressBox()
        let unknownSpaceShelf = SharedFileFolder(
            root: box.shelfRoot,
            storage: FixedFreeStorage(bytes: nil),
            allowClone: false,
            chunkSize: 4096
        )
        let received = try await unknownSpaceShelf.receive(from: src) { progressBox.append($0) }
        #expect(try Data(contentsOf: received.file) == payload)
        #expect(!progressBox.values.isEmpty)
        #expect(progressBox.values.last == 1.0)
    }

    @Test func cloneSucceedsEvenWhenFreeSpaceBelowReserve() async throws {
        let box = try TempBox()
        let payload = Data(repeating: 0x33, count: 32_768)
        let src = try box.makeSource(name: "Cloneable.m4a", bytes: payload)

        // On APFS (same volume), clone needs no extra space so tight free space still succeeds.
        let shelf = SharedFileFolder(
            root: box.shelfRoot,
            storage: FixedFreeStorage(bytes: 1_000),
            allowClone: true
        )
        let received = try await shelf.receive(from: src)
        #expect(try Data(contentsOf: received.file) == payload)
    }

    @Test func backupExclusionIsSetWhenCreatedAndAtLaunch() async throws {
        let box = try TempBox()
        let src = try box.makeSource()
        let shelf = SharedFileFolder(root: box.shelfRoot)
        _ = try await shelf.receive(from: src)

        #expect(try await isLeftOutOfBackups(box.shelfRoot))

        // Reset and verify ensureProtectedAndExcluded restores it.
        var mutable = box.shelfRoot
        var reset = URLResourceValues()
        reset.isExcludedFromBackup = false
        try mutable.setResourceValues(reset)

        try shelf.ensureProtectedAndExcluded()
        #expect(try await isLeftOutOfBackups(box.shelfRoot))
    }

    @Test func aFolderThatCannotBeLeftOutOfBackupsIsReportedAfterTheOthers() async throws {
        let box = try TempBox()
        let shelf = SharedFileFolder(root: box.shelfRoot)
        _ = try await shelf.receive(from: try box.makeSource())
        let folders = [box.shelfRoot] + ["incoming", "waiting", "removing"].map { box.shelfRoot.appendingPathComponent($0) }
        for folder in folders {
            var url = URL(fileURLWithPath: folder.path)
            var values = URLResourceValues()
            values.isExcludedFromBackup = false
            try url.setResourceValues(values)
        }
        let locked = folders[1]
        #expect(chflags(locked.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { chflags(locked.path, 0) }

        #expect(throws: (any Error).self) { try shelf.ensureProtectedAndExcluded() }
        for folder in folders where folder != locked {
            #expect(try await isLeftOutOfBackups(folder), "\(folder.lastPathComponent)")
        }
    }

    @Test func aSharedFolderThatIsGoneIsNoFailure() async throws {
        let box = try TempBox()
        let shelf = SharedFileFolder(root: box.shelfRoot)
        try shelf.ensureProtectedAndExcluded()
        _ = try await shelf.receive(from: try box.makeSource())
        try FileManager.default.removeItem(at: box.shelfRoot.appendingPathComponent("incoming"))
        try shelf.ensureProtectedAndExcluded()
    }

    /// Without the right to search a folder, nothing can be said about what is in it.
    @Test(arguments: [true, false])
    func aSharedFolderThatCannotBeLookedAtIsAFailure(isTheRootItself: Bool) async throws {
        let box = try TempBox()
        let shelf = SharedFileFolder(root: box.shelfRoot)
        _ = try await shelf.receive(from: try box.makeSource())
        let closed = isTheRootItself ? box.shelfRoot.deletingLastPathComponent() : box.shelfRoot
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: closed.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: closed.path) }
        #expect(throws: SharedFileShelfError.notReadable) { try shelf.ensureProtectedAndExcluded() }
    }

    @Test func stopAtEveryStepOfTakingAndRemoving() async throws {
        // Every pre-commit step leaves nothing listed and cleans up on error.
        let preCommitSteps: [SharedFileFolder.Step] = [.incomingFolderCreated, .fileCopied, .fileSynced, .noteWritten]
        for step in preCommitSteps {
            let box = try TempBox()
            let src = try box.makeSource(name: "StepTest.m4a")
            struct SimulatedCrash: Error {}
            let shelf = SharedFileFolder(root: box.shelfRoot, allowClone: false, onStep: { reached in
                if reached == step { throw SimulatedCrash() }
            })
            await #expect(throws: SharedFileReceiveError.notCopied) {
                _ = try await shelf.receive(from: src)
            }
            #expect(try await shelf.files().isEmpty, "Step \(step) must not produce a waiting file")
            let incoming = box.shelfRoot.appendingPathComponent("incoming")
            let remaining = (try? FileManager.default.contentsOfDirectory(atPath: incoming.path)) ?? []
            #expect(remaining.isEmpty, "Step \(step) must clean up its incoming folder")
        }

        // Crash right after moving to removing/: never listed again, and removeUnfinished finishes deletion.
        let box = try TempBox()
        let src = try box.makeSource(name: "RemoveStep.m4a")
        struct SimulatedCrash: Error {}
        let shelf = SharedFileFolder(root: box.shelfRoot, onStep: { reached in
            if reached == .movedToRemoving { throw SimulatedCrash() }
        })
        let received = try await shelf.receive(from: src)
        do {
            try await shelf.remove(received.id)
            Issue.record("Expected SimulatedCrash")
        } catch is SimulatedCrash {}

        // Never shows again!
        #expect(try await shelf.files().isEmpty)
        let removing = box.shelfRoot.appendingPathComponent("removing")
        #expect(!((try? FileManager.default.contentsOfDirectory(atPath: removing.path)) ?? []).isEmpty)

        // Next clean-up finishes deleting it.
        let nextLaunch = SharedFileFolder(root: box.shelfRoot)
        await nextLaunch.removeUnfinished()
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: removing.path)) ?? []).isEmpty)
    }

    @Test func cancelDuringChunkedCopyLeavesNothing() async throws {
        let box = try TempBox()
        let payload = Data(repeating: 0x42, count: 2 * 1024 * 1024)
        let src = try box.makeSource(name: "Big.mov", bytes: payload)
        let shelf = SharedFileFolder(root: box.shelfRoot, allowClone: false, chunkSize: 1024)

        let task = Task {
            try await shelf.receive(from: src)
        }
        task.cancel()
        do {
            _ = try await task.value
            // If it somehow finished before cancel took effect, that's only possible on tiny files;
            // either way incoming must be empty.
        } catch let err as SharedFileReceiveError {
            #expect(err == .cancelled)
            #expect(try await shelf.files().isEmpty)
        }
        let incoming = box.shelfRoot.appendingPathComponent("incoming")
        let remaining = (try? FileManager.default.contentsOfDirectory(atPath: incoming.path)) ?? []
        #expect(remaining.isEmpty)
    }

    @Test func hostileNamesAndTwoFilesWithSameName() async throws {
        let box = try TempBox()
        let shelf = SharedFileFolder(root: box.shelfRoot)
        let src = try box.makeSource(name: "valid.m4a")

        let hostileNames = [
            "../../etc/passwd.m4a",
            "a/b/c.mp4",
            "bad\u{0000}name\n\r\t\u{007F}.wav",
            ".hidden.m4a",
            "..",
            String(repeating: "a", count: 300) + ".m4a",
            "گزارش جلسه.m4a", // Normal Persian RTL preserved
            "invoice\u{202E}gpj.mp4", // BiDi override stripped
        ]

        for name in hostileNames {
            let file = try await shelf.receive(from: src, suggestedName: name)
            let actualName = file.file.lastPathComponent
            #expect(!actualName.contains("/"))
            #expect(!actualName.hasPrefix("."))
            #expect(actualName != "." && actualName != "..")
            #expect(actualName.utf8.count <= 255)
            #expect(!actualName.unicodeScalars.contains { $0.value <= 0x1F || $0.value == 0x7F || $0.value == 0x202E })
            if name == "گزارش جلسه.m4a" {
                #expect(actualName == "گزارش جلسه.m4a")
            }
            if name.hasSuffix(".m4a") && name.count > 255 {
                #expect(actualName.hasSuffix(".m4a"))
            }
        }

        // Two files with the exact same name both wait independently.
        let first = try await shelf.receive(from: src, suggestedName: "Duplicate.m4a")
        let second = try await shelf.receive(from: src, suggestedName: "Duplicate.m4a")
        #expect(first.id != second.id)
        #expect(first.file != second.file)
        #expect(first.title == "Duplicate")
        #expect(second.title == "Duplicate")
        let listed = try await shelf.files()
        #expect(listed.contains { $0.id == first.id })
        #expect(listed.contains { $0.id == second.id })
    }

    @Test func hostileSourcesAreRefused() async throws {
        let box = try TempBox()
        let shelf = SharedFileFolder(root: box.shelfRoot)

        // 1. Folder / package
        let pkg = box.sources.appendingPathComponent("Recording.band", isDirectory: true)
        try FileManager.default.createDirectory(at: pkg, withIntermediateDirectories: true)
        await #expect(throws: SharedFileReceiveError.unsupported) {
            _ = try await shelf.receive(from: pkg)
        }

        // 2. Symbolic link as source
        let real = try box.makeSource(name: "Real.m4a")
        let link = box.sources.appendingPathComponent("Link.m4a")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        await #expect(throws: SharedFileReceiveError.unsupported) {
            _ = try await shelf.receive(from: link)
        }

        // 3. Empty file
        let empty = try box.makeSource(name: "Empty.m4a", bytes: Data())
        await #expect(throws: SharedFileReceiveError.unsupported) {
            _ = try await shelf.receive(from: empty)
        }

        // 4. FIFO (named pipe) — must not hang and must be refused
        let fifo = box.sources.appendingPathComponent("Pipe.m4a")
        #expect(mkfifo(fifo.path, 0o644) == 0)
        await #expect(throws: SharedFileReceiveError.unsupported) {
            _ = try await shelf.receive(from: fifo)
        }

        #expect(try await shelf.files().isEmpty)
    }

    @Test func symlinkInPlaceOfOurFoldersIsRefusedAndNeverFollowed() async throws {
        let box = try TempBox()
        let victim = box.root.appendingPathComponent("victim", isDirectory: true)
        try FileManager.default.createDirectory(at: victim, withIntermediateDirectories: true)
        let victimFile = victim.appendingPathComponent("keep.txt")
        try Data("precious".utf8).write(to: victimFile)

        // Symlink in place of root
        try FileManager.default.createSymbolicLink(at: box.shelfRoot, withDestinationURL: victim)
        let shelf = SharedFileFolder(root: box.shelfRoot)
        let src = try box.makeSource()

        await #expect(throws: SharedFileShelfError.unsafePath) {
            _ = try await shelf.files()
        }
        await #expect(throws: SharedFileReceiveError.notCopied) {
            _ = try await shelf.receive(from: src)
        }
        await shelf.removeUnfinished()
        // Victim untouched!
        #expect(FileManager.default.fileExists(atPath: victimFile.path))

        // Symlink in place of waiting/
        try FileManager.default.removeItem(at: box.shelfRoot)
        try FileManager.default.createDirectory(at: box.shelfRoot, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: box.shelfRoot.appendingPathComponent("waiting"),
            withDestinationURL: victim
        )
        await #expect(throws: SharedFileShelfError.unsafePath) {
            _ = try await shelf.files()
        }
        await #expect(throws: SharedFileReceiveError.notCopied) {
            _ = try await shelf.receive(from: src)
        }
        #expect(FileManager.default.fileExists(atPath: victimFile.path))
    }

    @Test func fileThatGrowsWhileCopiedIsRefusedAndCleanedUp() async throws {
        let box = try TempBox()
        let src = try box.makeSource(name: "Growing.m4a", bytes: Data(repeating: 1, count: 8192))

        let shelf = SharedFileFolder(root: box.shelfRoot, allowClone: false, chunkSize: 1024, onStep: { step in
            if step == .incomingFolderCreated {
                // Append more bytes to source right before chunked copy begins (after fstat).
                let handle = try FileHandle(forWritingTo: src)
                try handle.seekToEnd()
                try handle.write(contentsOf: Data(repeating: 2, count: 4096))
                try handle.close()
            }
        })

        await #expect(throws: SharedFileReceiveError.changed) {
            _ = try await shelf.receive(from: src)
        }
        #expect(try await shelf.files().isEmpty)
        let incoming = box.shelfRoot.appendingPathComponent("incoming")
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: incoming.path)) ?? []).isEmpty)
    }

    @Test func twoReceiversAtOnceBothSucceed() async throws {
        let box = try TempBox()
        let src1 = try box.makeSource(name: "First.m4a", bytes: Data(repeating: 0x11, count: 65_536))
        let src2 = try box.makeSource(name: "Second.m4a", bytes: Data(repeating: 0x22, count: 65_536))
        let shelf = SharedFileFolder(root: box.shelfRoot, allowClone: false, chunkSize: 4096)

        async let r1 = shelf.receive(from: src1)
        async let r2 = shelf.receive(from: src2)
        let (f1, f2) = try await (r1, r2)

        #expect(f1.id != f2.id)
        let all = try await shelf.files()
        #expect(all.count == 2)
        #expect(try Data(contentsOf: f1.file) == Data(repeating: 0x11, count: 65_536))
        #expect(try Data(contentsOf: f2.file) == Data(repeating: 0x22, count: 65_536))
    }

    @Test func cleanUpBesideRunningCopyLeavesFreshAndRemovesStaleInEitherDirection() async throws {
        let box = try TempBox()
        let baseTime = Date(timeIntervalSince1970: 1_800_000_000)

        // Create incoming folders manually to simulate: fresh (10 min old), old (2 hours old), future (2 hours ahead).
        let incoming = box.shelfRoot.appendingPathComponent("incoming", isDirectory: true)
        try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)

        func makeIncoming(_ name: String, mtime: Date) throws -> URL {
            let dir = incoming.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent("partial")
            try Data([1, 2, 3]).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: file.path)
            try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: dir.path)
            return dir
        }

        let fresh = try makeIncoming("fresh", mtime: baseTime.addingTimeInterval(-600))
        let old = try makeIncoming("old", mtime: baseTime.addingTimeInterval(-7200))
        let future = try makeIncoming("future", mtime: baseTime.addingTimeInterval(7200))

        let shelf = SharedFileFolder(root: box.shelfRoot, now: { baseTime })
        await shelf.removeUnfinished()

        #expect(FileManager.default.fileExists(atPath: fresh.path))
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(!FileManager.default.fileExists(atPath: future.path))

        // If an incoming folder IS cleared while a writer is running, the writer's commit fails and reports failure.
        let src = try box.makeSource(name: "Cleared.m4a")
        let id = ImportID()
        let racingShelf = SharedFileFolder(root: box.shelfRoot, allowClone: false, onStep: { step in
            if step == .noteWritten {
                // Simulate clean-up removing incoming/<id> right before rename.
                try? FileManager.default.removeItem(at: incoming.appendingPathComponent(id.rawValue))
            }
        })
        await #expect(throws: SharedFileReceiveError.notCopied) {
            _ = try await racingShelf.receive(from: src, id: id)
        }
        #expect(try await racingShelf.files().isEmpty)
    }

    @Test func isNewAndMarkShownSurviveRelaunch() async throws {
        let box = try TempBox()
        let src = try box.makeSource(name: "Note.m4a")

        let firstLaunch = SharedFileFolder(root: box.shelfRoot)
        let received = try await firstLaunch.receive(from: src)
        #expect(received.isNew == true)
        #expect(try await firstLaunch.files().first?.isNew == true)

        await firstLaunch.markShown([received.id])

        // New instance simulates relaunch.
        let secondLaunch = SharedFileFolder(root: box.shelfRoot)
        let listed = try await secondLaunch.files()
        #expect(listed.count == 1)
        #expect(listed[0].isNew == false)
    }

    @Test func changesFiresAcrossSeparateInstancesWithoutPolling() async throws {
        let box = try TempBox()
        let src = try box.makeSource(name: "SideBySide.m4a")
        let noteName = "com.avanevis.test.\(UUID().uuidString)"

        // Two distinct instances (simulating app and extension) sharing the same folder & notification name.
        let appShelf = SharedFileFolder(root: box.shelfRoot, notificationName: noteName)
        let extShelf = SharedFileFolder(root: box.shelfRoot, notificationName: noteName)

        let stream = await appShelf.changes()
        let waiter = Task<Bool, Never> {
            var iter = stream.makeAsyncIterator()
            return await iter.next() != nil
        }

        // Small yield so subscription is active.
        try await Task.sleep(for: .milliseconds(50))
        _ = try await extShelf.receive(from: src)

        let notified = await waiter.value
        #expect(notified == true)
    }

    @Test func byteCountReflectsWaitingFiles() async throws {
        let box = try TempBox()
        let shelf = SharedFileFolder(root: box.shelfRoot)
        #expect(shelf.byteCount() == 0)

        let src = try box.makeSource(name: "Sized.m4a", bytes: Data(repeating: 7, count: 65_536))
        let received = try await shelf.receive(from: src)
        #expect(shelf.byteCount() >= 65_536)

        try await shelf.remove(received.id)
        #expect(shelf.byteCount() == 0)
    }

    @Test func removeThrowsWhenFileCannotBeRemovedAndIsStillThere() async throws {
        let box = try TempBox()
        let src = try box.makeSource(name: "Locked.m4a")
        let shelf = SharedFileFolder(root: box.shelfRoot)
        let received = try await shelf.receive(from: src)

        let waiting = box.shelfRoot.appendingPathComponent("waiting")
        chmod(waiting.path, 0o555)
        defer { chmod(waiting.path, 0o755) }

        await #expect(throws: SharedFileShelfError.notRemoved) {
            try await shelf.remove(received.id)
        }
        chmod(waiting.path, 0o755)
        #expect(try await shelf.files().count == 1)
    }

    @Test func killedProcessLeavingCompleteIncomingNeverShowsInFiles() async throws {
        let box = try TempBox()
        let src = try box.makeSource(name: "AlmostDone.m4a")
        let shelf = SharedFileFolder(root: box.shelfRoot)
        // Receive one file to establish layout, then move it back to incoming/ to simulate a
        // SIGKILL right before the commit rename (where defer never ran).
        let received = try await shelf.receive(from: src)
        let waitingItem = box.shelfRoot.appendingPathComponent("waiting").appendingPathComponent(received.id.rawValue)
        let incomingItem = box.shelfRoot.appendingPathComponent("incoming").appendingPathComponent(received.id.rawValue)
        try FileManager.default.moveItem(at: waitingItem, to: incomingItem)

        #expect(try await shelf.files().isEmpty)

        // Two hours later, clean-up removes it.
        let laterShelf = SharedFileFolder(root: box.shelfRoot, now: { Date().addingTimeInterval(7200) })
        await laterShelf.removeUnfinished()
        #expect(!FileManager.default.fileExists(atPath: incomingItem.path))
    }

    @Test(arguments: ["missing", "broken", "wrongName"])
    func copyWithDamagedNoteIsStillShownAndCanBeRemoved(_ damage: String) async throws {
        let box = try TempBox()
        let shelf = SharedFileFolder(root: box.shelfRoot)
        let received = try await shelf.receive(from: box.makeSource(name: "Interview.m4a"))
        let item = box.shelfRoot.appendingPathComponent("waiting").appendingPathComponent(received.id.rawValue)
        let note = item.appendingPathComponent("note.json")
        switch damage {
        case "missing": try FileManager.default.removeItem(at: note)
        case "broken": try Data("{".utf8).write(to: note)
        default: try Data(#"{"id":"other","fileName":"x","byteCount":1,"receivedAt":0}"#.utf8).write(to: note)
        }
        let listed = try #require(try await shelf.files().first)
        #expect(listed.id == received.id)
        #expect(listed.file.lastPathComponent == "Interview.m4a")
        #expect(listed.byteCount == received.byteCount)
        try await shelf.remove(received.id)
        #expect(try await shelf.files().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: item.path))
    }

    @Test func noteThatCannotBeReadNowHidesNothing() async throws {
        let box = try TempBox()
        let shelf = SharedFileFolder(root: box.shelfRoot)
        let received = try await shelf.receive(from: box.makeSource())
        let note = box.shelfRoot.appendingPathComponent("waiting/\(received.id.rawValue)/note.json")
        chmod(note.path, 0)
        defer { chmod(note.path, 0o644) }
        // The other files can still be reached, and so can this one.
        #expect(try await shelf.files().map(\.file) == [received.file])
    }

    @Test func copyThatCannotBeDeletedStaysInTheList() async throws {
        let box = try TempBox()
        let shelf = SharedFileFolder(root: box.shelfRoot)
        let received = try await shelf.receive(from: box.makeSource(name: "Held.m4a"))
        let folder = received.file.deletingLastPathComponent()
        // The folder can still be renamed as a whole, but the file in it cannot be unlinked.
        chmod(folder.path, 0o555)
        await #expect(throws: SharedFileShelfError.notRemoved) { try await shelf.remove(received.id) }
        let listed = try await shelf.files()
        #expect(listed.map(\.file) == [received.file])
        for file in listed { chmod(file.file.deletingLastPathComponent().path, 0o755) }
        try await shelf.remove(received.id)
        #expect(try await shelf.files().isEmpty)
    }

    @Test(arguments: [true, false])
    func copyOfALockedReadOnlyOriginalCanBeRemoved(_ allowClone: Bool) async throws {
        let box = try TempBox()
        let source = try box.makeSource(name: "Locked original.m4a")
        chmod(source.path, 0o444)
        chflags(source.path, UInt32(UF_IMMUTABLE))
        defer { chflags(source.path, 0) }
        let shelf = SharedFileFolder(root: box.shelfRoot, allowClone: allowClone)
        let received = try await shelf.receive(from: source)
        try await shelf.remove(received.id)
        #expect(!FileManager.default.fileExists(atPath: received.file.path))
        var info = stat()
        #expect(lstat(source.path, &info) == 0)
        #expect(info.st_flags & UInt32(UF_IMMUTABLE) != 0)
        #expect(info.st_mode & 0o777 == 0o444)
    }

    @Test(arguments: [
        ("Call 12.06", "/x/IMG_1.m4a", nil, "Call 12.06.m4a"),
        ("Call.m4a", "/x/IMG_1.M4A", nil, "Call.m4a"),
        ("Call", "/x/IMG_1.mov", nil, "Call.mov"),
        ("Call", "/x/temporary", "m4a", "Call.m4a"),
        ("Call 12.06", "/x/temporary", "m4a", "Call 12.06.m4a"),
        ("", "/x/Voice.m4a", nil, "Voice.m4a"),
        (nil, "/x/Voice.m4a", "mov", "Voice.m4a"),
        ("Call.mkv", "/x/temporary", nil, "Call.mkv"),
    ] as [(String?, String, String?, String)])
    func nameKeepsTheEndingThatSaysWhatTheFileIs(_ suggested: String?, _ path: String, _ usual: String?, _ expected: String) {
        #expect(SafeFileName.name(suggested: suggested, source: URL(filePath: path), usualEnding: usual) == expected)
    }

    /// Whoever reads the folder again after a change would try once more, and so for ever.
    @Test func removalThatFailsIsNoChange() async throws {
        let box = try TempBox()
        // Under another name: the arrival is announced through the system too, which can take a
        // while, and must not be taken for a change by the removal.
        let sender = SharedFileFolder(root: box.shelfRoot, notificationName: "com.avanevis.tests.\(UUID().uuidString)")
        let received = try await sender.receive(from: box.makeSource())
        let shelf = SharedFileFolder(root: box.shelfRoot)
        let changes = await shelf.changes()
        let folder = received.file.deletingLastPathComponent()
        chmod(folder.path, 0o555)
        await #expect(throws: SharedFileShelfError.notRemoved) { try await shelf.remove(received.id) }
        chmod(folder.path, 0o755)
        let heard = Task {
            for await _ in changes { return true }
            return false
        }
        try await Task.sleep(for: .milliseconds(300))
        heard.cancel()
        #expect(await heard.value == false)
    }

    @Test func cancelRightAfterTheCopyIsInPlaceKeepsNothing() async throws {
        let box = try TempBox()
        let (reached, atStep) = AsyncStream.makeStream(of: Void.self)
        let shelf = SharedFileFolder(root: box.shelfRoot, onStep: { step in
            guard step == .committed else { return }
            atStep.yield()
            // Until the cancel is there.
            try? await Task.sleep(for: .seconds(20))
        })
        let source = try box.makeSource()
        let copy = Task { try await shelf.receive(from: source) }
        for await _ in reached { break }
        copy.cancel()
        await #expect(throws: SharedFileReceiveError.cancelled) { _ = try await copy.value }
        #expect(try await shelf.files().isEmpty)
    }

    /// A clone has the dates of its original. A recorder with a wrong clock made this one
    /// tomorrow, and the clean-up must not take it for something old while it is being copied.
    @Test func cleanUpLeavesTheCopyOfAFileFromTomorrow() async throws {
        let box = try TempBox()
        let src = try box.makeSource()
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(86_400)], ofItemAtPath: src.path)
        let app = SharedFileFolder(root: box.shelfRoot)
        let share = SharedFileFolder(root: box.shelfRoot, onStep: { step in
            if step == .fileSynced { await app.removeUnfinished() }
        })
        let received = try await share.receive(from: src)
        #expect(try await app.files().map(\.id) == [received.id])
    }

    #if os(macOS)
    /// The file system can keep a file compressed and marks it with a flag. A clone that loses
    /// the flag is empty.
    @Test func aFileTheSystemKeepsCompressedArrivesWhole() async throws {
        let box = try TempBox()
        let plain = try box.makeSource()
        let bytes = Data(repeating: 7, count: 3_000_000)
        try bytes.write(to: plain)
        let packed = plain.deletingLastPathComponent().appendingPathComponent("packed.m4a")
        let ditto = try Process.run(URL(filePath: "/usr/bin/ditto"), arguments: ["--hfsCompression", plain.path, packed.path])
        ditto.waitUntilExit()
        var info = stat()
        try #require(stat(packed.path, &info) == 0)
        // Not every disk does it: a Mac of GitHub leaves the file as it is, and then there is nothing to test.
        if info.st_flags & UInt32(UF_COMPRESSED) == 0 { try Test.cancel("this disk keeps no file compressed") }
        let received = try await SharedFileFolder(root: box.shelfRoot).receive(from: packed)
        #expect(try Data(contentsOf: received.file) == bytes)
    }
    #endif

    /// With an accent after it, a slash is another character and still a slash to the system.
    @Test(arguments: ["Call/\u{301} me.m4a", "a\\\u{308}b.m4a", "12:\u{20DD}30.m4a"])
    func aSeparatorWithAnAccentIsReplaced(_ name: String) async throws {
        let clean = SafeFileName.sanitize(name)
        #expect(clean.unicodeScalars.allSatisfy { !"/\\:".unicodeScalars.contains($0) })
        let box = try TempBox()
        let shelf = SharedFileFolder(root: box.shelfRoot)
        let received = try await shelf.receive(from: box.makeSource(), suggestedName: name)
        #expect(try await shelf.files().map(\.file.lastPathComponent) == [received.file.lastPathComponent])
    }

    /// The extension can end in the middle of taking a copy back. It is out of the list by then.
    @Test func aCopyThatIsTakenBackLeavesTheListInOneStep() async throws {
        let box = try TempBox()
        let src = try box.makeSource()
        let (root, id) = (box.shelfRoot, ImportID())
        let item = root.appendingPathComponent("waiting/\(id.rawValue)")
        let share = SharedFileFolder(root: root, onStep: { step in
            guard step == .committed else { return }
            // The file cannot be removed: as far as a killed extension would come.
            chmod(item.appendingPathComponent("file").path, 0o555)
            withUnsafeCurrentTask { $0?.cancel() }
        })
        let work = Task { try await share.receive(from: src, id: id) }
        _ = await work.result
        #expect(!FileManager.default.fileExists(atPath: item.path))
        for name in try FileManager.default.subpathsOfDirectory(atPath: root.path) where name.hasSuffix("/file") {
            chmod(root.appendingPathComponent(name).path, 0o755)
        }
        await share.removeUnfinished()
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("removing").path).isEmpty)
    }

    /// The share extension lets go of the folder on a background thread while the system
    /// still delivers its own notification on the main one.
    @Test func lettingGoWhileANotificationArrivesIsSafe() async throws {
        let count = 3_000
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<count {
                group.addTask { DarwinNotifier(name: "avanevis.test.\(index % 4)") { _ = [UInt8](repeating: 1, count: 64) }.post() }
            }
        }
        try await Task.sleep(for: .milliseconds(100))
    }

    @Test func abandonedCopyIsNotMovedIntoALinkInPlaceOfRemoving() async throws {
        let box = try TempBox()
        let victim = box.root.appendingPathComponent("victim", isDirectory: true)
        try FileManager.default.createDirectory(at: victim, withIntermediateDirectories: true)
        let item = box.shelfRoot.appendingPathComponent("incoming/cut-off")
        try FileManager.default.createDirectory(at: item, withIntermediateDirectories: true)
        try Data([1]).write(to: item.appendingPathComponent("Call.m4a"))
        try FileManager.default.createSymbolicLink(
            at: box.shelfRoot.appendingPathComponent("removing"), withDestinationURL: victim
        )

        await SharedFileFolder(root: box.shelfRoot, now: { Date().addingTimeInterval(7200) }).removeUnfinished()
        #expect(FileManager.default.fileExists(atPath: item.appendingPathComponent("Call.m4a").path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: victim.path).isEmpty)
    }

    @Test func remainsOfALockedOriginalAreCleared() async throws {
        let box = try TempBox()
        let shelf = SharedFileFolder(root: box.shelfRoot)
        _ = try await shelf.receive(from: box.makeSource())
        // The extension stopped between the clone and clearing its flags.
        let item = box.shelfRoot.appendingPathComponent("incoming/cut-off")
        try FileManager.default.createDirectory(at: item, withIntermediateDirectories: true)
        let file = item.appendingPathComponent("Locked.m4a")
        try Data([1]).write(to: file)
        chflags(file.path, UInt32(UF_IMMUTABLE))
        await SharedFileFolder(root: box.shelfRoot, now: { Date().addingTimeInterval(7200) }).removeUnfinished()
        #expect(!FileManager.default.fileExists(atPath: item.path))
        chflags(file.path, 0)
    }

    /// An extension that was suspended for long could otherwise wake up in the middle of the
    /// clean-up and put what is left of its copy into the list.
    @Test func abandonedCopyIsTakenAwayInOneStepBeforeItIsDeleted() async throws {
        let box = try TempBox()
        let received = try await SharedFileFolder(root: box.shelfRoot).receive(from: box.makeSource())
        let waiting = box.shelfRoot.appendingPathComponent("waiting/\(received.id.rawValue)")
        let incoming = box.shelfRoot.appendingPathComponent("incoming/\(received.id.rawValue)")
        try FileManager.default.moveItem(at: waiting, to: incoming)
        // Stops the deletion half way.
        chmod(incoming.appendingPathComponent("file").path, 0o555)
        let later = SharedFileFolder(root: box.shelfRoot, now: { Date().addingTimeInterval(7200) })
        await later.removeUnfinished()
        #expect(rename(incoming.path, waiting.path) != 0, "the extension must find nothing to put in place")
        #expect(try await later.files().isEmpty)
        let removing = box.shelfRoot.appendingPathComponent("removing")
        for name in try FileManager.default.contentsOfDirectory(atPath: removing.path) {
            chmod(removing.appendingPathComponent("\(name)/file").path, 0o755)
        }
        await later.removeUnfinished()
        #expect(try FileManager.default.contentsOfDirectory(atPath: removing.path).isEmpty)
    }
}
