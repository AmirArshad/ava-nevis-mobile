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
        let new = try ShareModel.newFolder(in: root)
        await cleanUp.value
        #expect(names() == [new.lastPathComponent])
    }
}
