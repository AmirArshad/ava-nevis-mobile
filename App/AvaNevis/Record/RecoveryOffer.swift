import AVCore
import SwiftUI

/// The captures that were never saved and never discarded, as the recovery sheet
/// offers them. The facts, the work and the results are those of "Needs attention" in
/// History; this only chooses. Nothing is recovered or discarded without a tap.
@MainActor
@Observable
final class RecoveryModel: Identifiable {
    private(set) var isLoaded = false
    let attention: NeedsAttentionModel
    /// Results from before the sheet was opened are History's to show.
    private let lastOldNotice: Int

    init(attention: NeedsAttentionModel) {
        self.attention = attention
        lastOldNotice = attention.newestNotice
    }

    var device: String { attention.device }
    var items: [KeptCaptureItem] { attention.unsaved }

    /// Why captures have left the sheet since it was opened. A discard the user has just
    /// confirmed needs no explanation here; History keeps its notice.
    var notices: [AttentionNotice] {
        attention.notices.filter { notice in
            guard notice.id > lastOldNotice, notice.outcome != .deleted, case .capture(let capture) = notice.subject else { return false }
            return KeptCaptureItem(capture: capture).isUnsaved
        }.reversed()
    }

    /// What History lists beside the captures offered here.
    var otherCount: Int { attention.count - items.count }

    /// Nothing is left that the user could decide or read.
    var isFinished: Bool { isLoaded && items.isEmpty && notices.isEmpty }

    func load() async {
        await attention.load()
        isLoaded = true
    }

    func recover(_ id: CaptureSessionID) async { await attention.recover(id) }

    /// The user has confirmed.
    func discard(_ capture: KeptCapture) async { await attention.delete(capture) }
}

struct RecoverySheet: View {
    @State private var model: RecoveryModel
    @State private var discarding: KeptCapture?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openRecording) private var openRecording

    init(model: RecoveryModel) { _model = State(initialValue: model) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(model.notices) { notice in
                        AttentionNoticeRow(notice: notice, model: model.attention, openTitle: RecordNoticeContent.openHint, open: open)
                    }
                    ForEach(model.items) { row($0) }
                } header: {
                    if !model.items.isEmpty {
                        // "Not saved" is untrue for one that the library lists.
                        Group {
                            if model.items.contains(where: { $0.capture.repairs != nil }) {
                                Text("Their audio is still on this \(model.device).")
                            } else {
                                Text("Not saved. Their audio is still on this \(model.device).")
                            }
                        }
                            .font(.subheadline)
                            .foregroundStyle(AvaTheme.secondary)
                            .textCase(nil)
                            .padding(.bottom, AvaTheme.gap)
                    }
                } footer: {
                    if model.otherCount > 0 {
                        Text("\(model.otherCount) more need attention. See Library.")
                    }
                }
                .listRowBackground(AvaTheme.surface)
            }
            .scrollContentBackground(.hidden)
            .background(AvaTheme.background)
            .navigationTitle("Recover recordings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(model.items.isEmpty ? "Done" : "Later") { dismiss() }
                }
            }
        }
        .task { await model.load() }
        .onChange(of: model.isFinished) { _, finished in if finished { dismiss() } }
        .confirmationDialog(
            "Discard this recording permanently?",
            isPresented: Binding(get: { discarding != nil }, set: { if !$0 { discarding = nil } }),
            titleVisibility: .visible,
            presenting: discarding
        ) { capture in
            Button("Discard recording", role: .destructive) { Task { await model.discard(capture) } }
            Button("Keep", role: .cancel) {}
        } message: { capture in
            Text(verbatim: AttentionWording.deleteMessage(for: capture, device: model.device))
        }
    }

    private var open: ((RecordingID) -> Void)? {
        guard let openRecording else { return nil }
        return { id in
            dismiss()
            openRecording(id)
        }
    }

    private func row(_ item: KeptCaptureItem) -> some View {
        VStack(alignment: .leading, spacing: AvaTheme.inset) {
            let entry = AttentionWording.entry(for: item.capture)
            AttentionText(entry: entry)
            AttentionProgressOrFailure(state: item.state)
            if !item.state.isBusy {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: AvaTheme.groupGap) { buttonPair(item) }
                    VStack(alignment: .leading, spacing: AvaTheme.groupGap) { buttonPair(item) }
                }
                .besideRowSymbol(always: false)
            }
            AttentionDetails(entry: entry)
        }
        .padding(.vertical, AvaTheme.gap)
        .separatorFromEdge()
    }

    @ViewBuilder private func buttonPair(_ item: KeptCaptureItem) -> some View {
        if item.capture.canRecover {
            Button("Recover") { Task { await model.recover(item.id) } }.contentButton(.primary)
        }
        if item.capture.deletion == .allowed {
            Button("Discard", role: .destructive) { discarding = item.capture }.contentButton(.destructive)
        }
    }
}

private struct RecoveryOffer: ViewModifier {
    let isWanted: Bool
    @Environment(AppServices.self) private var services: AppServices?
    @Environment(RecordingStartRequests.self) private var startRequests: RecordingStartRequests?
    /// `nil` until the recorder has said it: a shortcut can start a recording at launch.
    @State private var phase: RecorderPhase?
    /// Absent in previews that keep no audio.
    @Environment(NeedsAttentionModel.self) private var attention: NeedsAttentionModel?
    @State private var hasLooked = false
    @State private var offered: RecoveryModel?

    /// Never over a recording, or over the start of one.
    private var isAllowed: Bool { isWanted && phase == .idle && startRequests?.isUnderWay != true }

    func body(content: Content) -> some View {
        content
            .task {
                guard let services else { return phase = .idle }
                for await status in await services.recorder.statusStream() where status.phase != phase { phase = status.phase }
            }
            .task(id: isAllowed) {
                guard isAllowed, !hasLooked, let attention else { return }
                let model = RecoveryModel(attention: attention)
                await model.load()
                // A recording began meanwhile: nothing covers it, and the offer comes after it.
                guard !Task.isCancelled else { return }
                hasLooked = true
                if !model.items.isEmpty { offered = model }
            }
            .onChange(of: isAllowed) {
                guard !isAllowed, offered != nil else { return }
                offered = nil
                hasLooked = false
            }
            .sheet(item: $offered) { RecoverySheet(model: $0) }
    }
}

extension View {
    /// Offers recovery once per launch, when an earlier recording was never saved.
    /// Attach at the root.
    ///
    /// - Parameter isWanted: pass `false` while another launch sheet is up; the
    ///   offer comes when it turns `true`. It also waits for the end of a recording.
    func recoveryOffer(when isWanted: Bool = true) -> some View {
        modifier(RecoveryOffer(isWanted: isWanted))
    }
}
