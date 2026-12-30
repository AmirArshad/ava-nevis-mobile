import AVCore
import AVEncoding
import SwiftUI
import UIKit

/// A file format the recording can leave the app in.
enum ShareFormat: Hashable, Identifiable, Sendable {
    case transcript(TranscriptExportFormat)
    case originalAudio
    case convertedAudio(AudioExporter.Format)

    var id: Self { self }

    static let transcripts: [ShareFormat] = [.transcript(.markdown), .transcript(.plainText), .transcript(.srt), .transcript(.vtt)]
    static let audio: [ShareFormat] = [.convertedAudio(.m4a), .convertedAudio(.wav), .originalAudio]
}

/// Makes the copy that is shared.
///
/// Transcripts go to the Exports folder, which the Files app shows. Audio goes
/// to a temporary folder that is removed when sharing is over.
@MainActor
@Observable
final class ShareModel {
    enum Phase: Hashable {
        case choosing
        /// `fraction` is `nil` when the work is too short to measure.
        case preparing(ShareFormat, fraction: Double?)
        case ready(URL)
        case failed(String)
    }

    private(set) var phase = Phase.choosing
    /// An older transcript to share instead of the current one.
    @ObservationIgnored private let version: TranscriptVersionID?
    @ObservationIgnored private let library: any RecordingLibrary
    @ObservationIgnored private let decoder: any AudioFileDecoding
    @ObservationIgnored private let temporaryRoot: URL
    /// The folder of the copy that is being made or shared.
    @ObservationIgnored private var temporary: URL?
    /// Only the newest run may change `temporary` and `phase`. An older one can still
    /// be running, and removes only its own folder.
    @ObservationIgnored private var turn = 0
    @ObservationIgnored private var work: Task<Void, Never>?

    init(library: any RecordingLibrary, decoder: any AudioFileDecoding, version: TranscriptVersionID? = nil,
         temporaryRoot: URL = ShareModel.defaultRoot) {
        self.version = version
        self.library = library
        self.decoder = decoder
        self.temporaryRoot = temporaryRoot
    }

    nonisolated static var defaultRoot: URL { FileManager.default.temporaryDirectory.appending(path: "Sharing", directoryHint: .isDirectory) }

    func prepare(_ recording: Recording, as format: ShareFormat) {
        work?.cancel()
        work = Task { await make(recording, as: format) }
    }

    func make(_ recording: Recording, as format: ShareFormat) async {
        let turn = endTurn()
        phase = .preparing(format, fraction: nil)
        var folder: URL?
        do {
            let url = try await file(recording, format, turn: turn, folder: &folder)
            try Task.checkCancellation()
            guard turn == self.turn else { return remove(folder) }
            phase = .ready(url)
        } catch {
            remove(folder)
            guard turn == self.turn else { return }
            temporary = nil
            phase = error is CancellationError || Task.isCancelled ? .choosing : .failed(HistoryText.message(for: error))
        }
    }

    /// Stops a conversion and removes what it made.
    func cancel() {
        work?.cancel()
        _ = endTurn()
        phase = .choosing
    }

    /// Removes the copy of the run before, which from now on changes nothing here.
    private func endTurn() -> Int {
        remove(temporary)
        temporary = nil
        turn += 1
        return turn
    }

    private func file(_ recording: Recording, _ format: ShareFormat, turn: Int, folder: inout URL?) async throws -> URL {
        switch format {
        case .transcript(let format):
            if let version { return try await library.exportTranscript(recording.id, version: version, as: format) }
            return try await library.exportTranscript(recording.id, as: format)
        case .originalAudio:
            let source = try await library.audioURL(for: recording.id)
            let destination = try await temporaryFile(recording, fileExtension: source.pathExtension, turn: turn, folder: &folder)
            // A copy, so that nothing outside can hold the library's own file.
            try await Task.detached { try FileManager.default.copyItem(at: source, to: destination) }.value
            return destination
        case .convertedAudio(let audio):
            let source = try await library.audioURL(for: recording.id)
            let destination = try await temporaryFile(recording, fileExtension: audio.fileExtension, turn: turn, folder: &folder)
            phase = .preparing(format, fraction: 0)
            let (progress, continuation) = AsyncStream.makeStream(of: Double.self, bufferingPolicy: .bufferingNewest(1))
            let exporter = AudioExporter(decoder: decoder)
            async let export: Void = {
                defer { continuation.finish() }
                try await Self.convert(exporter, source, destination, audio) { continuation.yield($0) }
            }()
            for await fraction in progress where !Task.isCancelled && turn == self.turn { phase = .preparing(format, fraction: fraction) }
            try await export
            return destination
        }
    }

    @concurrent private nonisolated static func convert(
        _ exporter: AudioExporter, _ source: URL, _ destination: URL, _ format: AudioExporter.Format,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try await exporter.export(source, to: destination, as: format, progress: progress)
    }

    /// A file in a new folder of this run. A run that is over makes none.
    private func temporaryFile(_ recording: Recording, fileExtension: String, turn: Int, folder: inout URL?) async throws -> URL {
        try Task.checkCancellation()
        guard turn == self.turn else { throw CancellationError() }
        let made = try await Self.newFolder(in: temporaryRoot)
        // Whoever asked removes it, also when the run ended meanwhile.
        folder = made
        guard turn == self.turn else { throw CancellationError() }
        temporary = made
        return made.appending(path: Self.fileName(recording.title) + "." + fileExtension, directoryHint: .notDirectory)
    }

    /// An empty folder for one shared copy. Whoever asks for it removes it. Not on the main
    /// thread: large copies that were left behind can take a while to delete.
    @concurrent nonisolated static func newFolder(in root: URL) async throws -> URL {
        removeLeftovers(in: root)
        let folder = root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func remove(_ folder: URL?) {
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    /// Copies of an app that was killed while sharing. Another window's copy is younger.
    nonisolated static func removeLeftovers(in root: URL, olderThan age: TimeInterval = 86_400) {
        removeLeftovers(in: root, madeBefore: Date(timeIntervalSinceNow: -age))
    }

    /// Copies an earlier process was sharing, once at launch. It may come late: what this
    /// process makes is younger than its launch, whenever this runs.
    @discardableResult
    nonisolated static func removeLeftoversInBackground(in root: URL, launchedAt: Date) -> Task<Void, Never> {
        Task.detached(priority: .utility) { removeLeftovers(in: root, madeBefore: launchedAt) }
    }

    nonisolated static func removeLeftovers(in root: URL, madeBefore date: Date) {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey])) ?? []
        for folder in folders {
            let created = (try? folder.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
            if created < date { try? FileManager.default.removeItem(at: folder) }
        }
    }

    /// The title as a file name that every system takes.
    nonisolated static func fileName(_ title: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters).union(.newlines)
        let clean = title.components(separatedBy: bad).joined(separator: " ")
            .split(separator: " ").joined(separator: " ")
        // File systems count bytes: 255 with the extension.
        var name = ""
        for character in clean.drop(while: { $0 == "." }) {
            guard name.utf8.count + String(character).utf8.count <= 200 else { break }
            name.append(character)
        }
        name = name.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? String(localized: "Recording") : name
    }
}

/// Picks a format, makes the copy and opens the system share sheet.
struct ShareRecordingSheet: View {
    let recording: Recording
    let audioOnly: Bool
    /// Shares only this older transcript.
    var version: TranscriptVersionID? = nil
    @Environment(AppServices.self) private var services

    var body: some View {
        ShareRecordingContent(recording: recording, audioOnly: audioOnly, isOlder: version != nil,
                              model: ShareModel(library: services.library, decoder: services.audioDecoder, version: version))
    }
}

private struct ShareRecordingContent: View {
    let recording: Recording
    let audioOnly: Bool
    let isOlder: Bool
    @State private var model: ShareModel
    @Environment(\.dismiss) private var dismiss

    init(recording: Recording, audioOnly: Bool, isOlder: Bool, model: ShareModel) {
        self.recording = recording
        self.isOlder = isOlder
        self.audioOnly = audioOnly
        _model = State(initialValue: model)
    }

    private struct SharedFile: Identifiable {
        let url: URL
        var id: URL { url }
    }

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    if case .failed(let message) = model.phase {
                        Section { StatusLine(text: message, tone: .error) }
                    }
                    if !audioOnly, isOlder || recording.engineRun != nil {
                        Section {
                            ForEach(ShareFormat.transcripts) { row($0) }
                        } header: { Text(isOlder ? "Older transcript" : "Transcript") } footer: { Text("Also saved to Exports in Files. Not covered by app lock, and follows this \(HistoryText.device)’s backup.") }
                    }
                    if !isOlder {
                        Section {
                            ForEach(ShareFormat.audio) { row($0) }
                        } header: { Text("Audio") } footer: {
                            Text("Copies leave AvaNevis only when you share them.")
                        }
                    }
                }
                .listRowBackground(AvaTheme.surface)
            }
            .scrollContentBackground(.hidden)
            .background(AvaTheme.background)
            .navigationTitle(audioOnly ? "Share audio" : "Share")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
        .sheet(item: shared) { file in
            SystemShareSheet(url: file.url) { model.cancel() }.presentationDetents([.medium, .large])
        }
        .onDisappear { model.cancel() }
    }

    private var shared: Binding<SharedFile?> {
        Binding {
            if case .ready(let url) = model.phase { SharedFile(url: url) } else { nil }
        } set: { if $0 == nil { model.cancel() } }
    }

    @ViewBuilder private func row(_ format: ShareFormat) -> some View {
        if case .preparing(format, let fraction) = model.phase {
            HStack {
                if let fraction {
                    FractionProgress(title: String(localized: "Making a copy"), fraction: fraction)
                } else {
                    ProgressView()
                    Text("Making a copy").foregroundStyle(AvaTheme.secondary)
                    Spacer()
                }
                Button("Cancel") { model.cancel() }.contentButton(.secondary).fixedSize()
            }
        } else {
            Button { model.prepare(recording, as: format) } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(format.name(isImported: recording.importedFrom != nil)).foregroundStyle(AvaTheme.ink)
                        Text(format.explanation).font(.subheadline)
                    }
                    Spacer()
                    Text(verbatim: format.fileExtension).fixedSize()
                }
                .foregroundStyle(AvaTheme.secondary)
                .accessibilityElement(children: .combine)
            }
            .disabled(isPreparing)
        }
    }

    private var isPreparing: Bool {
        if case .preparing = model.phase { true } else { false }
    }
}

extension ShareFormat {
    /// The file an import came from is not kept, so nothing is called the original there.
    func name(isImported: Bool) -> LocalizedStringKey {
        switch self {
        case .transcript(.markdown): "Markdown"
        case .transcript(.plainText): "Plain text"
        case .transcript(.srt): "Subtitles, SRT"
        case .transcript(.vtt): "Subtitles, WebVTT"
        case .convertedAudio(.m4a): "M4A"
        case .convertedAudio(.wav): "WAV"
        case .originalAudio: isImported ? "As saved" : "Original"
        }
    }

    fileprivate var explanation: LocalizedStringKey {
        switch self {
        case .transcript(.markdown): "With title and timestamps"
        case .transcript(.plainText): "Opens in any app"
        case .transcript(.srt), .transcript(.vtt): "Needs exact line timings"
        case .convertedAudio(.m4a): "Small, plays everywhere"
        case .convertedAudio(.wav): "Large, not compressed"
        case .originalAudio: "The saved file, not converted"
        }
    }

    fileprivate var fileExtension: String {
        switch self {
        case .transcript(let format): "." + format.fileExtension
        case .convertedAudio(let format): "." + format.fileExtension
        case .originalAudio: ".opus"
        }
    }
}

struct SystemShareSheet: UIViewControllerRepresentable {
    let url: URL
    let finished: () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        // Only now may the copy be removed: an app may still be reading it before.
        sheet.completionWithItemsHandler = { activity, completed, _, _ in
            // Closing one activity returns to the sheet; the sheet itself stays open.
            if completed || activity == nil { finished() }
        }
        return sheet
    }

    func updateUIViewController(_ sheet: UIActivityViewController, context: Context) {}
}
