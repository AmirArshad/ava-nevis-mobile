import AVCore
import SwiftUI

/// The question and the sheet on screen in one window. The model behind them is shared.
@MainActor
@Observable
final class AttentionQuestions {
    /// The capture as the question describes it.
    var deleting: KeptCapture?
    var exporting: KeptCapture?
    var removing: UnreadableDeletedEntry?
}

/// "Needs attention" at the top of Library: every kept capture and every finding of the
/// library, and why others have left. Nothing here is hidden or settled without a tap.
struct NeedsAttentionSection: View {
    let model: NeedsAttentionModel
    let questions: AttentionQuestions
    let open: (RecordingID) -> Void
    let deleteRecording: (Recording) -> Void
    let checkAgain: () async -> Void

    var body: some View {
        Section {
            // What stops new recordings from being saved comes before everything else.
            findingRows(blocking: true)
            ForEach(model.notices) { notice in
                AttentionNoticeRow(notice: notice, model: model, open: open) { model.dismiss(notice) }
            }
            if model.importedCount > 0 { imported }
            ForEach(model.captures) { item in
                let entry = AttentionWording.entry(for: item.capture)
                row(entry, state: item.state, capture: item.capture)
            }
            findingRows(blocking: false)
        } header: {
            Text(model.count > 0 ? "Needs attention (\(model.count))" : "Notices")
                .font(.headline)
                .foregroundStyle(AvaTheme.ink)
                .textCase(nil)
        }
        .listRowBackground(AvaTheme.surface)
        .selectionDisabled()
    }

    private func findings(blocking: Bool) -> [(id: String, finding: LibraryFinding, entry: AttentionEntry)] {
        model.findings
            .map { ($0.id, $0, AttentionWording.entry(for: $0, in: model.library)) }
            .filter { ($0.2.tone == .error) == blocking }
    }

    private func findingRows(blocking: Bool) -> some View {
        ForEach(findings(blocking: blocking), id: \.id) { _, finding, entry in
            if let unreadable = finding.unreadable {
                UnreadableEntryRow(entry: unreadable, model: model, questions: questions)
            } else {
                row(entry)
            }
        }
    }

    private func row(_ entry: AttentionEntry, state: AttentionWork = .idle, capture: KeptCapture? = nil) -> some View {
        VStack(alignment: .leading, spacing: AvaTheme.inset) {
            AttentionText(entry: entry)
            AttentionProgressOrFailure(state: state)
            if !state.isBusy, !entry.actions.isEmpty {
                Group {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: AvaTheme.groupGap) { buttons(entry.actions, capture).lineLimit(1) }
                        VStack(alignment: .leading, spacing: AvaTheme.groupGap) {
                            HStack(spacing: AvaTheme.groupGap) { buttons(entry.actions.dropLast(), capture).lineLimit(1) }
                            buttons(entry.actions.suffix(1), capture)
                        }
                        VStack(alignment: .leading, spacing: AvaTheme.groupGap) { buttons(entry.actions, capture) }
                    }
                    if entry.actions.contains(.checkAgain), let checkedAt = model.checkedAt, !model.isChecking {
                        Text("Last checked at \(checkedAt, format: .dateTime.hour().minute().second()).")
                            .font(.footnote).foregroundStyle(AvaTheme.secondary)
                    }
                }
                .besideRowSymbol(always: false)
            }
            AttentionDetails(entry: entry)
        }
        .padding(.vertical, AvaTheme.gap)
        .separatorFromEdge()
    }

    private func buttons(_ actions: some Sequence<AttentionAction>, _ capture: KeptCapture?) -> some View {
        ForEach(Array(actions), id: \.self) { button($0, capture) }
    }

    @ViewBuilder private func button(_ action: AttentionAction, _ capture: KeptCapture?) -> some View {
        switch action {
        case .recover:
            Button("Recover") { if let capture { Task { await model.recover(capture.id) } } }.attentionButton(.primary)
        case .saveRawAudio:
            Button("Save raw audio") { questions.exporting = capture }.attentionButton()
        case .deleteCapture:
            Button("Delete", role: .destructive) { questions.deleting = capture }.attentionButton(.destructive)
        case .open(let id):
            Button("Open") { open(id) }.attentionButton()
        case .deleteRecording(let recording):
            Button("Delete", role: .destructive) { deleteRecording(recording) }.attentionButton(.destructive)
        case .removeUnreadable(let entry):
            Button("Remove anyway", role: .destructive) { questions.removing = entry }.attentionButton(.destructive)
        case .checkAgain:
            Button("Check again") { Task { await checkAgain() } }
                .attentionButton()
                .disabled(model.isChecking)
        }
    }

    private var imported: some View {
        HStack(alignment: .top, spacing: AvaTheme.gap) {
            StatusLine(text: AttentionWording.imported(model.importedCount)).font(.subheadline)
                .padding(.vertical, AvaTheme.gap)
            Spacer(minLength: 0)
            DismissButton { model.dismissImported() }
        }
        .separatorFromEdge()
    }
}

/// An entry of Recently Deleted that cannot be read, in History and on its own screen.
struct UnreadableEntryRow: View {
    let entry: UnreadableDeletedEntry
    let model: NeedsAttentionModel
    let questions: AttentionQuestions

    var body: some View {
        let state = model.work(on: entry.id)
        VStack(alignment: .leading, spacing: AvaTheme.inset) {
            AttentionText(entry: AttentionWording.entry(for: entry))
            AttentionProgressOrFailure(state: state)
            if !state.isBusy {
                Button("Remove anyway", role: .destructive) { questions.removing = entry }
                    .attentionButton(.destructive)
                    .besideRowSymbol(always: false)
            }
        }
        .padding(.vertical, AvaTheme.gap)
        .separatorFromEdge()
    }
}

private extension View {
    func attentionButton(_ role: ContentButtonStyle.Role = .secondary) -> some View {
        contentButton(role).font(.subheadline)
    }
}

/// Headline, facts and why. Read out as one element.
struct AttentionText: View {
    let entry: AttentionEntry

    var body: some View {
        VStack(alignment: .leading, spacing: AvaTheme.small) {
            HStack(alignment: .firstTextBaseline, spacing: AvaTheme.gap) {
                RowSymbol(name: entry.tone.symbol).foregroundStyle(entry.tone.color)
                Text(verbatim: entry.title).foregroundStyle(entry.tone == .neutral ? AvaTheme.secondary : AvaTheme.ink)
            }
            .font(entry.tone == .neutral ? .subheadline.bold() : .headline)
            Group {
                Text(verbatim: entry.facts).font(AvaTheme.metadata)
                Text(verbatim: entry.reason).font(.subheadline)
                    .foregroundStyle(entry.tone == .neutral ? AvaTheme.secondary : AvaTheme.ink)
            }
            .besideRowSymbol(always: false)
        }
        .foregroundStyle(AvaTheme.secondary)
        // A sidebar otherwise limits text to one line.
        .lineLimit(nil)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }
}

/// The rest of an entry, closed until somebody asks.
struct AttentionDetails: View {
    let entry: AttentionEntry

    var body: some View {
        if !entry.details.isEmpty {
            TechnicalDetails(text: entry.details.joined(separator: "\n")).besideRowSymbol(always: false)
        }
    }
}

/// What is being done with a capture, or why the last thing did not happen.
struct AttentionProgressOrFailure: View {
    let state: AttentionWork

    var body: some View {
        switch state {
        case .idle: EmptyView()
        case .recovering:
            AttentionProgress(text: String(localized: "Saving audio. This can take minutes. Keep AvaNevis open."))
        case .exporting: AttentionProgress(text: String(localized: "Preparing the audio"))
        case .deleting: AttentionProgress(text: String(localized: "Deleting"))
        case .failed(let message):
            StatusLine(text: "\(message.title). \(message.detail)", tone: .error).font(.subheadline)
        }
    }
}

struct AttentionProgress: View {
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: AvaTheme.gap) {
            ProgressView()
            Text(verbatim: text).font(.subheadline).foregroundStyle(AvaTheme.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Why an item is gone, and which one it was.
struct AttentionNoticeRow: View {
    let notice: AttentionNotice
    let model: NeedsAttentionModel
    var openTitle = String(localized: "Open")
    var open: ((RecordingID) -> Void)?
    var dismiss: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: AvaTheme.gap) {
            VStack(alignment: .leading, spacing: AvaTheme.gap) {
                VStack(alignment: .leading, spacing: AvaTheme.small) {
                    StatusLine(text: AttentionWording.text(for: notice), tone: AttentionWording.tone(of: notice))
                        .font(.subheadline.bold())
                    Group {
                        Text(verbatim: AttentionWording.subject(of: notice, in: model.library))
                            .font(.footnote.monospacedDigit())
                        if let detail = notice.detail { Text(verbatim: detail).font(.footnote) }
                    }
                    .besideRowSymbol(always: false)
                }
                .foregroundStyle(AvaTheme.secondary)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
                if let open, let id = notice.recordingID {
                    Button(openTitle) { open(id) }.attentionButton().besideRowSymbol(always: false)
                }
            }
            .padding(.vertical, AvaTheme.gap)
            Spacer(minLength: 0)
            if let dismiss { DismissButton(action: dismiss) }
        }
        .separatorFromEdge()
    }
}

private struct DismissButton: View {
    let action: () -> Void

    var body: some View {
        Button("Dismiss", systemImage: "xmark", action: action)
            .labelStyle(.iconOnly)
            .contentButton(.quietest)
    }
}

extension View {
    /// Shows the question and the sheet of `questions`.
    func attentionQuestions(_ questions: AttentionQuestions, model: NeedsAttentionModel) -> some View {
        modifier(AttentionQuestionsPresenter(questions: questions, model: model))
    }
}

private struct AttentionQuestionsPresenter: ViewModifier {
    @Bindable var questions: AttentionQuestions
    let model: NeedsAttentionModel
    @State private var deletions = 0

    func body(content: Content) -> some View {
        content
            .alert(
                "Delete this recording permanently?",
                isPresented: Binding { questions.deleting != nil } set: { if !$0 { questions.deleting = nil } },
                presenting: questions.deleting
            ) { capture in
                Button("Delete permanently", role: .destructive) {
                    deletions += 1
                    Task { await model.delete(capture) }
                }
                Button("Keep", role: .cancel) {}
            } message: { capture in
                Text(verbatim: AttentionWording.facts(of: capture) + "\n\n"
                    + AttentionWording.deleteMessage(for: capture, device: model.device))
            }
            .alert(
                "Remove this entry anyway?",
                isPresented: Binding { questions.removing != nil } set: { if !$0 { questions.removing = nil } },
                presenting: questions.removing
            ) { entry in
                Button("Remove anyway", role: .destructive) {
                    deletions += 1
                    Task { await model.removeUnreadable(entry) }
                }
                Button("Keep", role: .cancel) {}
            } message: { entry in
                Text(verbatim: AttentionWording.removeMessage(for: entry, device: model.device))
            }
            .sheet(item: $questions.exporting) { RawAudioSheet(capture: $0, attention: model) }
            .sensoryFeedback(.warning, trigger: deletions)
    }
}
