import AVCore
@testable import AVModels
import Foundation
import Testing

@Suite(.timeLimit(.minutes(1))) struct TransferEdgeTests {
    private func delegate() -> SessionDelegate {
        SessionDelegate(policy: .production, allowsCellular: true, waitLimit: .seconds(10), onWaiting: { _ in })
    }

    private func temporaryFile() -> URL {
        scratchFolder.appendingPathComponent("AVModelsTests-\(UUID().uuidString)")
    }

    @Test func aRedirectAfterTheAttemptEndedChangesNothing() throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let url = try #require(URL(string: "https://huggingface.co/a"))
        // Never started, so nothing connects.
        let task = session.dataTask(with: url)
        let transfer = Transfer(partial: temporaryFile(), offset: 0, size: 1, onProgress: { _ in })
        let delegate = delegate()
        delegate.begin(transfer, taskIdentifier: task.taskIdentifier) { _ in }
        transfer.failure = .stillWaiting(networkIsUsable: true)
        let response = try #require(HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: nil))
        for target in ["https://example.com/a", "https://huggingface.co/b"] {
            let next = URLRequest(url: try #require(URL(string: target)))
            delegate.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: next) {
                #expect($0 == nil)
            }
            #expect(transfer.failure == .stillWaiting(networkIsUsable: true))
        }
    }

    @Test func aCancelBeforeAnybodyListensIsKeptForTheAttempt() throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let url = try #require(URL(string: "https://huggingface.co/a"))
        // Never started, so nothing connects.
        let (task, other) = (session.dataTask(with: url), session.dataTask(with: url))
        let transfer = Transfer(partial: temporaryFile(), offset: 0, size: 1, onProgress: { _ in })
        let delegate = delegate()
        delegate.cancel(task)
        #expect(task.state == .suspended, "Its end would be told to nobody.")
        #expect(!delegate.begin(transfer, taskIdentifier: other.taskIdentifier) { _ in })
        #expect(delegate.begin(transfer, taskIdentifier: task.taskIdentifier) { _ in })
        delegate.cancel(task)
        #expect(task.state != .suspended)
    }

    @Test func anAttemptThatIsCancelledBeforeItStartsEnds() async throws {
        let rig = try await Rig()
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file) }
        let downloader = FileDownloader(
            configuration: DownloadRules.configuration(allowsCellular: true),
            policy: DownloadPolicy(scheme: "http", hosts: ["127.0.0.1"], ports: [Int(rig.server.port)]),
            allowsCellular: true, waitLimit: .seconds(10), onWaiting: { _ in }
        )
        defer { downloader.shutDown() }
        let url = rig.server.origin.appendingPathComponent("a")
        for _ in 0..<50 {
            let attempt = Task {
                while !Task.isCancelled { await Task.yield() }
                try await downloader.fetch(url, into: file, size: 10) { _ in }
            }
            attempt.cancel()
            await #expect(throws: TransferFailure.cancelled) { try await attempt.value }
        }
    }

    @Test func aNewDownloadLeavesRoomForThoseUnderWay() {
        func rest(_ state: ModelSetupState?, copied: Bool = false) -> Int64 {
            PinnedModelStore.stillToCome(state, total: 100, staged: 40, isCopied: copied)
        }
        #expect(rest(.downloading(receivedBytes: 70, totalBytes: 100, fraction: 0.7)) == 30)
        #expect(rest(.downloading(receivedBytes: 70, totalBytes: 100, fraction: 0.7), copied: true) == 130)
        #expect(rest(.waiting(.waitingForWiFi)) == 60)
        #expect(rest(.verifying, copied: true) == 100)
        // Nobody agreed, or its room is taken already.
        #expect(rest(nil) == 0 && rest(.ready, copied: true) == 0 && rest(.failed(code: "x", message: "")) == 0)
    }

    /// Looking at what is staged reads the disk, and there are dozens of other models.
    @Test func theDiskIsLookedAtOnlyForADownloadThatWaits() {
        var looks = 0
        func staged() -> Int64 {
            looks += 1
            return 40
        }
        let states: [ModelSetupState?] = [
            nil, .ready, .verifying, .preparing, .failed(code: "x", message: ""),
            .downloading(receivedBytes: 70, totalBytes: 100, fraction: 0.7),
        ]
        for state in states { _ = PinnedModelStore.stillToCome(state, total: 100, staged: staged(), isCopied: true) }
        #expect(looks == 0)
        _ = PinnedModelStore.stillToCome(.waiting(.waitingForWiFi), total: 100, staged: staged(), isCopied: true)
        #expect(looks == 1)
    }

    @Test func sizesNearTheLimitDoNotOverflow() {
        let transfer = Transfer(partial: temporaryFile(), offset: 0, size: .max, onProgress: { _ in })
        transfer.position = .max - 1
        #expect(transfer.append(Data([1, 2])) == .wrongSize)
        #expect(PinnedModelStore.neededBytes(total: .max, staged: 0) == .max)
        #expect(PinnedModelStore.neededBytes(total: 100, staged: 40) == 160 + PinnedModelStore.storageMargin)
        #expect(PinnedModelStore.neededBytes(total: 100, staged: 40, isCopied: false) == 60 + PinnedModelStore.storageMargin)
    }

    @Test func filesWithTheSameContentsArriveSeparately() throws {
        let root = temporaryFile()
        defer { try? FileManager.default.removeItem(at: root) }
        let hash = String(repeating: "0", count: 64)
        let model = try PinnedModel(
            id: Rig.id, name: "n", purpose: "p", host: "huggingface.co", repository: "a/b", revision: Rig.revisionA,
            license: "l", attribution: "a", variant: "v",
            files: ["a/weight.bin", "b/weight.bin"].map { PinnedFile(path: $0, sizeBytes: 100, sha256: hash) }
        )
        let files = ModelFiles(directories: AppDirectories(root: root, exports: root))
        try files.prepareRoots()
        try files.createFolder(files.partialFolder(model))
        try Data(count: 40).write(to: files.partial(model.files[0], of: model))
        #expect(files.stagedBytes(model) == 40)
        files.pruneStaged(model)
        #expect(files.stagedBytes(model) == 40)
    }

    @Test func aFullDiskIsRecognisedHoweverItIsReported() {
        let full = POSIXError(.ENOSPC)
        let errors: [any Error] = [
            full,
            CocoaError(.fileWriteUnknown, userInfo: [NSUnderlyingErrorKey: full]),
            CocoaError(.fileWriteOutOfSpace),
            CocoaError(.fileWriteUnknown, userInfo: [
                NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EDQUOT)),
            ]),
            DurableFile.Failure.open(path: "x", errno: ENOSPC),
            DurableFile.Failure.sync(path: "x", errno: ENOSPC),
            DurableFile.Failure.makeDirectory(path: "x", errno: EDQUOT),
        ]
        for error in errors { #expect(SetupFailure(error).code == "MODEL_STORAGE_LOW", "\(error)") }
        let others: [any Error] = [
            POSIXError(.EIO), CocoaError(.fileWriteUnknown), DurableFile.Failure.sync(path: "x", errno: EIO),
            CocoaError(.fileWriteUnknown, userInfo: [NSUnderlyingErrorKey: POSIXError(.EACCES)]),
        ]
        for error in others { #expect(SetupFailure(error).code == "MODEL_FILE_ERROR", "\(error)") }
    }
}
