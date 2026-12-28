import AVCore
@testable import AVLibrary
import Foundation
import Testing

/// A failed write is named in plain words, not by a Swift type and a number.
@Suite struct FailureWordingTests {
    private final class FullDisk: @unchecked Sendable {
        private let lock = NSLock()
        private var refused: @Sendable (String) -> Bool = { _ in false }

        func refuse(_ match: @escaping @Sendable (String) -> Bool) { lock.withLock { refused = match } }

        var hooks: LibraryHooks {
            LibraryHooks(willWrite: { name in
                if self.lock.withLock({ self.refused })(name) { throw DurableFile.Failure.sync(path: name, errno: ENOSPC) }
            })
        }
    }

    private func open(_ files: TestLibrary, _ disk: FullDisk) -> FileRecordingLibrary {
        FileRecordingLibrary(directories: files.directories, hooks: disk.hooks, timeZone: { TestLibrary.zone }, now: { files.time.now })
    }

    private func reason(_ work: () async throws -> Void) async -> String? {
        do { try await work(); return nil } catch { return ErrorReason.text(error) }
    }

    @Test(arguments: [
        ("meetings.json", "The library could not be saved: There is not enough free storage."),
        ("meeting_20261225_153000.md", "The recording could not be saved: There is not enough free storage."),
    ])
    func aSaveThatTheDiskRefusesSaysWhy(file: String, sentence: String) async throws {
        let files = try TestLibrary(), disk = FullDisk()
        let library = open(files, disk)
        let capture = try files.capture()
        disk.refuse { $0 == file }
        #expect(await reason { _ = try await library.commit(capture) } == sentence)
    }

    /// `DurableFile` wraps the error of a write that had begun, with the name of its temporary file.
    @Test(arguments: [(POSIXErrorCode.ENOSPC, true), (.EIO, false)])
    func aDiskThatFillsUpDuringASaveIsNamedAndTheTemporaryFileIsNot(code: POSIXErrorCode, isFull: Bool) async throws {
        let files = try TestLibrary()
        let hooks = LibraryHooks(willWrite: { name in
            guard name == "meetings.json" else { return }
            throw CocoaError(.fileWriteUnknown, userInfo: [
                NSFilePathErrorKey: "/nowhere/.meetings.json.tmp-1", NSUnderlyingErrorKey: POSIXError(code),
            ])
        })
        let library = FileRecordingLibrary(directories: files.directories, hooks: hooks, timeZone: { TestLibrary.zone }, now: { files.time.now })
        let capture = try files.capture()
        let said = try #require(await reason { _ = try await library.commit(capture) })
        #expect((said == "The library could not be saved: There is not enough free storage.") == isFull)
        #expect(!said.contains("meetings.json"), "\(said)")
    }

    @Test func aRestoreThatTheDiskRefusesSaysWhy() async throws {
        let files = try TestLibrary(), disk = FullDisk()
        let library = open(files, disk)
        try await library.delete(library.commit(files.capture()))
        let deleted = try #require(await library.recentlyDeleted().first).id
        disk.refuse { _ in true }
        #expect(await reason { _ = try await library.restore(deleted) }
            == "The recording could not be restored: There is not enough free storage.")
    }
}
