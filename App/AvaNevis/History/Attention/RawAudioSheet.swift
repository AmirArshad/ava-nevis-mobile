import AVCore
import SwiftUI

/// Makes the copy of a capture's raw audio that is shared. It lives in a temporary
/// folder that is removed when sharing is over.
@MainActor
@Observable
final class RawAudioModel {
    enum Phase: Equatable {
        case preparing
        case ready(RawAudioExport)
        case failed(String)
    }

    private(set) var phase = Phase.preparing
    /// The system's share sheet is up.
    var isSharing = false
    @ObservationIgnored private let attention: NeedsAttentionModel
    @ObservationIgnored private let capture: KeptCapture
    @ObservationIgnored private let temporaryRoot: URL
    @ObservationIgnored private var folder: URL?
    @ObservationIgnored private var isClosed = false

    init(attention: NeedsAttentionModel, capture: KeptCapture, temporaryRoot: URL = ShareModel.defaultRoot) {
        self.attention = attention
        self.capture = capture
        self.temporaryRoot = temporaryRoot
    }

    func prepare() async {
        // Closed is for good: a "Try again" that starts after the sheet went away
        // must not write a copy that nobody removes.
        guard !isClosed else { return }
        phase = .preparing
        discard()
        let folder: URL
        do {
            folder = try ShareModel.newFolder(in: temporaryRoot)
        } catch {
            phase = .failed(AttentionWording.message(for: .failed(error.localizedDescription)))
            return
        }
        self.folder = folder
        do {
            let export = try await attention.exportRawAudio(of: capture.id, to: folder)
            // Closed while the file was being written. Closing has forgotten the
            // folder, and the export made it again.
            guard !isClosed else { return Self.remove(folder) }
            phase = .ready(export)
            // What is missing has to be read first; then the user opens it.
            isSharing = export.unreadablePieces == 0 && AttentionWording.shorter(export, than: capture) == nil
        } catch {
            Self.remove(folder)
            if self.folder == folder { self.folder = nil }
            phase = .failed(AttentionWording.message(for: error))
        }
    }

    private static func remove(_ folder: URL) { try? FileManager.default.removeItem(at: folder) }

    /// Sharing is over.
    func close() {
        isClosed = true
        isSharing = false
        discard()
    }

    private func discard() {
        if let folder { try? FileManager.default.removeItem(at: folder) }
        folder = nil
    }
}

/// Prepares the raw audio, says what it is, and opens the system's share sheet.
struct RawAudioSheet: View {
    let capture: KeptCapture
    @State private var model: RawAudioModel
    @Environment(\.dismiss) private var dismiss

    init(capture: KeptCapture, attention: NeedsAttentionModel) {
        self.capture = capture
        _model = State(initialValue: RawAudioModel(attention: attention, capture: capture))
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: AvaTheme.inset) {
                        Text(verbatim: AttentionWording.facts(of: capture)).foregroundStyle(AvaTheme.secondary)
                        content
                    }
                    .padding(.vertical, AvaTheme.gap)
                    .listRowBackground(AvaTheme.surface)
                } footer: {
                    Text("This is the raw audio as a WAV file. The capture stays here unchanged and still needs a decision.")
                }
            }
            .scrollContentBackground(.hidden)
            .background(AvaTheme.background)
            .navigationTitle("Raw audio")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
        .task { await model.prepare() }
        .sheet(isPresented: $model.isSharing) {
            if case .ready(let export) = model.phase {
                SystemShareSheet(url: export.file) { dismiss() }.presentationDetents([.medium, .large])
            }
        }
        .onDisappear { model.close() }
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .preparing:
            AttentionProgress(text: String(localized: "Preparing the audio"))
        case .ready(let export):
            StatusLine(text: AttentionWording.line([
                String(localized: "Ready"), RecordWording.length(export.duration), AttentionWording.size(export.byteCount),
            ]), tone: .success)
            if export.unreadablePieces > 0 {
                StatusLine(text: AttentionWording.unreadableParts(export.unreadablePieces), tone: .warning)
            }
            if let text = AttentionWording.shorter(export, than: capture) { StatusLine(text: text, tone: .warning) }
            Button { model.isSharing = true } label: {
                Label("Share the file", systemImage: "square.and.arrow.up").foregroundStyle(AvaTheme.background)
            }
            .buttonStyle(.borderedProminent)
            .tint(AvaTheme.accent)
            .controlSize(.large)
        case .failed(let message):
            StatusLine(text: message, tone: .error)
            Button("Try again") { Task { await model.prepare() } }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .foregroundStyle(AvaTheme.ink)
        }
    }
}
