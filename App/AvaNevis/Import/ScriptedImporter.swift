#if DEBUG
import AVCore
import Foundation

/// An importer that does what the script says and remembers what it was asked. For the debug
/// host and the tests. It reads and writes no file, apart from the folders of `makeInbox`.
actor ScriptedImporter: MediaImporter {
    /// Stands where the real importer will be built. It finds nothing and imports nothing.
    static let notBuiltYet: ScriptedImporter = ScriptedImporter(
        .success(sample()), result: .failure(.saveFailed(reason: "This build has no import engine yet."))
    )

    private var candidate: Result<ImportCandidate, ImportError>
    private var steps: [ImportProgress]
    private var result: Result<ImportedRecording, ImportError>
    private var leftovers: [String]
    private var inboxError: ImportError?
    /// `inspect` or `run` waits for `release()` or for a cancel, after what it had to report.
    private var holdsInspect: Bool
    private var holdsRun: Bool
    private var held: AsyncStream<Void>.Continuation?

    private(set) var inspected: [URL] = []
    private(set) var runs: [RecordingOptions] = []
    private(set) var inboxes: [URL] = []
    private(set) var removedInboxes: [URL] = []
    private var progress: (@Sendable (ImportProgress) -> Void)?

    init(
        _ candidate: Result<ImportCandidate, ImportError>, steps: [ImportProgress] = [],
        result: Result<ImportedRecording, ImportError> = .success(sampleRecording),
        leftovers: [String] = [], inboxError: ImportError? = nil, holdsInspect: Bool = false, holdsRun: Bool = false
    ) {
        self.candidate = candidate
        self.steps = steps
        self.result = result
        self.leftovers = leftovers
        self.inboxError = inboxError
        self.holdsInspect = holdsInspect
        self.holdsRun = holdsRun
    }

    static let sampleRecording = ImportedRecording(recordingID: RecordingID("20261226_120000"), title: "Planning call", duration: 3_125)

    static func sample(
        title: String = "Planning call", kind: ImportSourceKind = .video, duration: TimeInterval? = 3_125, tracks: Int = 1,
        needed: Int64? = 26_400_000, free: Int64? = 48_000_000_000
    ) -> ImportCandidate {
        ImportCandidate(
            file: URL(filePath: "/dev/null"), kind: kind, title: title, duration: duration, audioTrackCount: tracks,
            neededBytes: needed, freeBytes: free, identity: .init(byteCount: 0, modified: .distantPast)
        )
    }

    func answer(inspect candidate: Result<ImportCandidate, ImportError>) { self.candidate = candidate }
    /// The import that is held says how it is going.
    func report(_ step: ImportProgress) {
        steps.append(step)
        progress?(step)
    }
    func release() {
        held?.finish()
        held = nil
    }
    var isHolding: Bool { held != nil }

    func removeLeftovers() -> [String] { leftovers }

    func inspect(_ file: URL) async throws(ImportError) -> ImportCandidate {
        inspected.append(file)
        if holdsInspect { await hold() }
        if Task.isCancelled { throw .cancelled }
        return try candidate.get()
    }

    func run(
        _ candidate: ImportCandidate, options: RecordingOptions, progress: @escaping @Sendable (ImportProgress) -> Void
    ) async throws(ImportError) -> ImportedRecording {
        runs.append(options)
        for step in steps { progress(step) }
        self.progress = progress
        if holdsRun { await hold() }
        self.progress = nil
        // As the real one: once it saves, it finishes.
        if Task.isCancelled, steps.last != .saving { throw .cancelled }
        return try result.get()
    }

    /// Ends with `release()` or a cancel, except while saving.
    private func hold() async {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self)
        held = continuation
        for await _ in stream {}
        held = nil
    }

    func makeInbox() async throws(ImportError) -> URL {
        if let inboxError { throw inboxError }
        let folder = FileManager.default.temporaryDirectory.appending(path: "ImportInbox-\(UUID().uuidString)", directoryHint: .isDirectory)
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) } catch { throw .notReadable }
        inboxes.append(folder)
        return folder
    }

    func removeInbox(_ folder: URL) {
        guard inboxes.contains(folder) else { return }
        removedInboxes.append(folder)
        try? FileManager.default.removeItem(at: folder)
    }
}
#endif
