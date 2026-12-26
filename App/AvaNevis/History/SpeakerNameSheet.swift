import AVCore
import SwiftUI

/// One speaker: hear a short piece, and type who it is.
struct SpeakerNameSheet: View {
    let model: RecordingSpeakersModel
    let naming: RecordingSpeakersModel.Naming
    let player: PlayerModel
    @State private var draft: String
    @State private var problem: String?
    @State private var isSaving = false
    @FocusState private var isEditing: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize

    init(model: RecordingSpeakersModel, naming: RecordingSpeakersModel.Naming, player: PlayerModel) {
        self.model = model
        self.naming = naming
        self.player = player
        _draft = State(initialValue: naming.speaker.name ?? "")
    }

    private var label: String { naming.speaker.label }
    private var name: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// Counted as the desktop counts, which cuts what is longer.
    private var isTooLong: Bool { name.unicodeScalars.count > RecordingSpeaker.longestName }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: AvaTheme.section) {
                    if let sample = naming.speaker.sample { listen(sample) }
                    VStack(alignment: .leading, spacing: AvaTheme.gap) {
                        Text("Name").font(AvaTheme.metadata).foregroundStyle(AvaTheme.secondary).accessibilityHidden(true)
                        field
                        if isTooLong {
                            StatusLine(text: String(localized: "Use \(RecordingSpeaker.longestName) characters or fewer."), tone: .warning)
                                .font(AvaTheme.metadata)
                        } else {
                            Text("Leave blank to use \(label).").font(AvaTheme.metadata).foregroundStyle(AvaTheme.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if let problem {
                        StatusLine(text: String(localized: "Couldn’t save the name.") + " " + problem, tone: .error)
                    }
                }
                .frame(maxWidth: AvaTheme.columnWidth, alignment: .leading)
                .padding(AvaTheme.inset)
                .frame(maxWidth: .infinity)
            }
            .background(AvaTheme.background)
            .navigationTitle(label)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }.disabled(isTooLong || isSaving)
                }
            }
        }
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium, .large])
        .interactiveDismissDisabled(name != naming.speaker.name ?? "")
        // At the largest sizes the keyboard would cover the way to listen.
        .onAppear { if !typeSize.isAccessibilitySize { isEditing = true } }
        .onDisappear { player.endExcerpt() }
    }

    private var field: some View {
        TextField("Name", text: $draft, prompt: Text(verbatim: label), axis: .vertical)
            .font(AvaTheme.recordingName(draft))
            .foregroundStyle(AvaTheme.ink)
            .writingDirection(strategy: .contentBased)
            .textInputAutocapitalization(.words)
            .autocorrectionDisabled()
            .submitLabel(.done)
            .focused($isEditing)
            .padding(AvaTheme.groupGap)
            .frame(minHeight: AvaTheme.target)
            .background(AvaTheme.surface, in: .rect(cornerRadius: AvaTheme.contentRadius))
            // Return saves; a name has one line, however it wraps.
            .onChange(of: draft) {
                guard draft.contains(where: \.isNewline) else { return }
                draft = draft.split(whereSeparator: \.isNewline).joined(separator: " ")
                isEditing = false
                if !isTooLong { save() }
            }
    }

    private func listen(_ sample: ClosedRange<TimeInterval>) -> some View {
        VStack(alignment: .leading, spacing: AvaTheme.gap) {
            Button {
                if player.isPlayingExcerpt { player.endExcerpt() } else { player.playExcerpt(sample) }
            } label: {
                Label(player.isPlayingExcerpt ? "Stop" : "Listen", systemImage: player.isPlayingExcerpt ? "stop.fill" : "play.fill")
            }
            .contentButton(.secondary, maxWidth: .infinity)
            .disabled(!player.isReady)
            .accessibilityLabel(player.isPlayingExcerpt ? Text("Stop") : Text("Listen to \(label)"))
            if let problem = player.problem {
                StatusLine(text: HistoryText.playback(problem), tone: .warning).font(AvaTheme.metadata)
            }
        }
    }

    private func save() {
        guard !isSaving else { return }
        isSaving = true
        problem = nil
        Task {
            problem = await model.save(name, for: naming)
            isSaving = false
            if problem == nil { dismiss() }
        }
    }
}
