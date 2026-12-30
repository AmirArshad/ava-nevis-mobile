import AVCore
import Foundation
import Testing
@testable import AvaNevis

@MainActor
@Suite struct ShareCleanUpTests {
    private let files = FileManager.default
    private let root = FileManager.default.temporaryDirectory.appending(path: "ShareTests-\(UUID().uuidString)", directoryHint: .isDirectory)

    private func folder(_ name: String, made date: Date) throws {
        let folder = root.appending(path: name, directoryHint: .isDirectory)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: folder.appending(path: "Talk.wav"))
        try files.setAttributes([.creationDate: date], ofItemAtPath: folder.path)
    }

    private func names() -> [String] { ((try? files.contentsOfDirectory(atPath: root.path)) ?? []).sorted() }

    /// However late the clean-up gets to run.
    @Test func whatWasMadeAfterLaunchIsNeverALeftover() throws {
        defer { try? files.removeItem(at: root) }
        let launch = Date(timeIntervalSinceNow: -600)
        try folder("days-before", made: launch.addingTimeInterval(-200_000))
        try folder("just-before", made: launch.addingTimeInterval(-1))
        try folder("at-launch", made: launch)
        try folder("just-after", made: launch.addingTimeInterval(1))
        ShareModel.removeLeftovers(in: root, madeBefore: launch)
        #expect(names() == ["at-launch", "just-after"])
    }

    @Test func atLaunchItLeavesANewShareAlone() async throws {
        defer { try? files.removeItem(at: root) }
        let launch = Date()
        for index in 0..<20 { try folder("old-\(index)", made: launch.addingTimeInterval(-60)) }
        let cleanUp = ShareModel.removeLeftoversInBackground(in: root, launchedAt: launch)
        // The user shares at once.
        let new = try await ShareModel.newFolder(in: root)
        await cleanUp.value
        #expect(names() == [new.lastPathComponent])
    }

    private func sharing(_ decoder: GatedDecoder) async -> ShareModel {
        let library = LibraryDouble()
        await library.set(audio: URL(filePath: "/talk.opus"))
        return ShareModel(library: library, decoder: decoder, temporaryRoot: root)
    }

    @Test(.timeLimit(.minutes(1))) func aCancelledExportThatEndsLateLeavesTheNextOneAlone() async throws {
        defer { try? files.removeItem(at: root) }
        let decoder = GatedDecoder()
        var readers = decoder.readers.makeAsyncIterator()
        let model = await sharing(decoder)
        let first = Task { await model.make(sample("a"), as: .convertedAudio(.m4a)) }
        let firstReader = try #require(await readers.next())
        // Cancel, and another format at once.
        first.cancel()
        model.cancel()
        let second = Task { await model.make(sample("a"), as: .convertedAudio(.wav)) }
        let secondReader = try #require(await readers.next())
        let folders = names()
        #expect(folders.count == 1)

        firstReader.signal()
        await first.value
        #expect(names() == folders)
        guard case .preparing(.convertedAudio(.wav), _) = model.phase else { Issue.record("\(model.phase)"); secondReader.signal(); return }

        secondReader.signal()
        await second.value
        guard case .ready(let url) = model.phase else { Issue.record("\(model.phase)"); return }
        #expect(files.fileExists(atPath: url.path))
        // What closing the share sheet does.
        model.cancel()
        #expect(names().isEmpty)
    }

    /// Whenever the cancel comes, also while the folder is being made.
    @Test func aCancelledExportLeavesNoFolder() async {
        defer { try? files.removeItem(at: root) }
        let library = LibraryDouble()
        await library.set(audio: URL(filePath: "/talk.opus"))
        for turns in 0..<40 {
            let model = ShareModel(library: library, decoder: CountingDecoder(frameCount: 100), temporaryRoot: root)
            let export = Task { await model.make(sample("a"), as: .convertedAudio(.wav)) }
            for _ in 0..<turns { await Task.yield() }
            export.cancel()
            model.cancel()
            await export.value
            model.cancel()
            #expect(names().isEmpty)
        }
    }

    /// Without any task being cancelled.
    @Test(.timeLimit(.minutes(1))) func aNewExportTakesOverFromTheOneThatStillRuns() async throws {
        defer { try? files.removeItem(at: root) }
        let decoder = GatedDecoder()
        var readers = decoder.readers.makeAsyncIterator()
        let model = await sharing(decoder)
        let first = Task { await model.make(sample("a"), as: .convertedAudio(.m4a)) }
        let firstReader = try #require(await readers.next())
        let second = Task { await model.make(sample("a"), as: .convertedAudio(.wav)) }
        let secondReader = try #require(await readers.next())

        secondReader.signal()
        await second.value
        guard case .ready(let url) = model.phase else { Issue.record("\(model.phase)"); firstReader.signal(); return }
        firstReader.signal()
        await first.value
        #expect(model.phase == .ready(url))
        #expect(files.fileExists(atPath: url.path))
        #expect(names().count == 1)
    }
}

/// Audio that is not read before the test lets it: each reader that is opened
/// arrives in `readers`, and its first read waits for the signal.
private struct GatedDecoder: AudioFileDecoding {
    let readers: AsyncStream<DispatchSemaphore>
    private let opened: AsyncStream<DispatchSemaphore>.Continuation

    init() { (readers, opened) = AsyncStream.makeStream(of: DispatchSemaphore.self) }

    func openReader(for url: URL) -> any AudioFileReader {
        let gate = DispatchSemaphore(value: 0)
        opened.yield(gate)
        return Reader(gate)
    }

    private final class Reader: AudioFileReader {
        let format = PCMFormat(sampleRate: 48_000, channels: 1)
        let frameCount: Int64 = 4_800
        private let gate: DispatchSemaphore
        private var isDone = false

        init(_ gate: DispatchSemaphore) { self.gate = gate }

        func seek(toFrame frame: Int64) {}
        func read(maxFrames: Int) -> [Int16] {
            if isDone { return [] }
            gate.wait()
            isDone = true
            return Array(repeating: 0, count: Int(frameCount))
        }
        func close() {}
    }
}
