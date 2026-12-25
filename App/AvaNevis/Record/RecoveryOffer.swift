import AVCore
import SwiftUI

/// Captures that were never saved and never discarded, and what the user does with
/// them. Nothing is recovered or discarded without a tap.
@MainActor
@Observable
final class RecoveryModel: Identifiable {
    struct Item: Identifiable, Equatable {
        enum State: Equatable {
            case offered
            /// The audio is encoded again and saved.
            case recovering
            case discarding
            case saved(StoppedRecording)
            /// Failed; still offered.
            case failed(RecordWording.Message)
        }

        let capture: RecoverableCapture
        var state = State.offered
        var id: CaptureSessionID { capture.id }

        var isBusy: Bool { state == .recovering || state == .discarding }
    }

    private(set) var items: [Item] = []
    private(set) var damagedCount = 0
    private(set) var isLoaded = false

    let device: String
    private let services: AppServices
    private let damagedCaptureCount: (@Sendable () async -> Int)?

    init(services: AppServices, damagedCaptureCount: (@Sendable () async -> Int)?, device: String? = nil) {
        self.services = services
        self.damagedCaptureCount = damagedCaptureCount
        self.device = device ?? RecordWording.device
    }

    /// Nothing is left that the user could decide or read.
    var isFinished: Bool { isLoaded && items.isEmpty }

    func load() async {
        let captures = await services.recorder.recoverableCaptures()
        // Rows the user is working with keep their state.
        let known = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        let found = captures.map { known[$0.id] ?? Item(capture: $0) }
        let ids = Set(found.map(\.id))
        let kept = items.filter { item in
            guard !ids.contains(item.id) else { return false }
            if case .saved = item.state { return true }
            return item.isBusy
        }
        items = (found + kept).sorted { $0.capture.startedAt < $1.capture.startedAt }
        damagedCount = await damagedCaptureCount?() ?? 0
        isLoaded = true
    }

    func recover(_ id: CaptureSessionID) async {
        guard canAct(on: id) else { return }
        set(.recovering, id)
        do {
            let recording = try await services.recorder.recover(id)
            set(.saved(recording), id)
            // The engine chosen when it was recorded, if there was one.
            _ = await TranscriptionHandoff(library: services.library, transcription: services.transcription)
                .run(recording.recordingID)
        } catch {
            await failed(error, .recover, id)
        }
    }

    /// The user has confirmed.
    func discard(_ id: CaptureSessionID) async {
        guard canAct(on: id) else { return }
        set(.discarding, id)
        do {
            try await services.recorder.discardRecoverable(id)
            items.removeAll { $0.id == id }
        } catch {
            await failed(error, .discardRecovered, id)
        }
    }

    private func canAct(on id: CaptureSessionID) -> Bool {
        guard let item = items.first(where: { $0.id == id }), !item.isBusy else { return false }
        if case .saved = item.state { return false }
        return true
    }

    private func failed(_ error: RecorderError, _ action: RecordWording.Action, _ id: CaptureSessionID) async {
        if let message = RecordWording.message(for: error, during: action, device: device) {
            set(.failed(message), id)
        } else {
            // Another window is already working on it.
            set(.offered, id)
            await load()
        }
    }

    private func set(_ state: Item.State, _ id: CaptureSessionID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].state = state
    }
}

struct RecoverySheet: View {
    @State private var model: RecoveryModel
    @State private var discarding: RecoveryModel.Item?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openRecording) private var openRecording

    init(model: RecoveryModel) { _model = State(initialValue: model) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(model.items) { item in
                        row(item).listRowBackground(AvaTheme.surface)
                    }
                } header: {
                    Text("These recordings were cut off before they were saved. Their audio is still on this \(model.device).")
                        .font(.subheadline)
                        .foregroundStyle(AvaTheme.secondary)
                        .textCase(nil)
                        .padding(.bottom, AvaTheme.gap)
                } footer: {
                    if model.damagedCount > 0 {
                        Text("Damaged recordings that cannot be recovered: \(model.damagedCount). They are kept on this \(model.device).")
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(AvaTheme.background)
            .navigationTitle("Recover recordings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(isDecided ? "Done" : "Later") { dismiss() }
                }
            }
        }
        .task { await model.load() }
        .onChange(of: model.isFinished) { _, finished in if finished { dismiss() } }
        .confirmationDialog(
            "Discard this recording?",
            isPresented: Binding(get: { discarding != nil }, set: { if !$0 { discarding = nil } }),
            titleVisibility: .visible,
            presenting: discarding
        ) { item in
            Button("Discard recording", role: .destructive) { Task { await model.discard(item.id) } }
            Button("Keep", role: .cancel) {}
        } message: { _ in
            Text("The audio will be deleted. It cannot be recovered.")
        }
    }

    private var isDecided: Bool {
        model.items.allSatisfy { if case .saved = $0.state { true } else { false } }
    }

    private func row(_ item: RecoveryModel.Item) -> some View {
        VStack(alignment: .leading, spacing: AvaTheme.inset) {
            VStack(alignment: .leading, spacing: AvaTheme.small) {
                Text("Started \(item.capture.startedAt, format: .dateTime.month().day().hour().minute())")
                    .font(.headline)
                    .foregroundStyle(AvaTheme.ink)
                Text("\(RecordWording.length(item.capture.recoverableDuration)) of audio can be saved")
                if item.capture.audioOnly { Label("Audio only", systemImage: "waveform") }
            }
            .font(AvaTheme.metadata)
            .foregroundStyle(AvaTheme.secondary)
            .accessibilityElement(children: .combine)

            switch item.state {
            case .offered:
                buttons(item)
            case .failed(let message):
                StatusLine(text: "\(message.title). \(message.detail)", tone: .error).font(.subheadline)
                buttons(item)
            case .recovering:
                working("Saving the audio. A long recording can take minutes. You can close this; keep AvaNevis open.")
            case .discarding:
                working("Discarding")
            case .saved(let recording):
                StatusLine(
                    text: recording.endReason == .stopped
                        ? String(localized: "Saved, \(RecordWording.length(recording.duration))")
                        : String(localized: "Saved, \(RecordWording.length(recording.duration)). Marked as ended early."),
                    tone: .success
                )
                .font(.subheadline)
                if let openRecording {
                    Button("Open in History") {
                        dismiss()
                        openRecording(recording.recordingID)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .foregroundStyle(AvaTheme.ink)
                }
            }
        }
        .padding(.vertical, AvaTheme.gap)
    }

    private func working(_ text: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: AvaTheme.gap) {
            ProgressView()
            Text(text).font(.subheadline).foregroundStyle(AvaTheme.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func buttons(_ item: RecoveryModel.Item) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: AvaTheme.inset) { buttonPair(item) }
            VStack(alignment: .leading, spacing: AvaTheme.gap) { buttonPair(item) }
        }
        .controlSize(.large)
    }

    @ViewBuilder private func buttonPair(_ item: RecoveryModel.Item) -> some View {
        Button { Task { await model.recover(item.id) } } label: {
            Text("Recover").foregroundStyle(AvaTheme.background)
        }
        .buttonStyle(.borderedProminent)
        .tint(AvaTheme.accent)
        Button("Discard", role: .destructive) { discarding = item }
            .buttonStyle(.bordered)
    }
}

private struct RecoveryOffer: ViewModifier {
    let isAllowed: Bool
    @Environment(AppServices.self) private var services
    @Environment(\.damagedCaptures) private var damagedCaptures
    @State private var hasLooked = false
    @State private var offered: RecoveryModel?

    func body(content: Content) -> some View {
        content
            .task(id: isAllowed) {
                guard isAllowed, !hasLooked else { return }
                hasLooked = true
                let model = RecoveryModel(services: services, damagedCaptureCount: damagedCaptures?.count)
                await model.load()
                if !model.items.isEmpty { offered = model }
            }
            .sheet(item: $offered) { RecoverySheet(model: $0) }
    }
}

extension View {
    /// Offers recovery once per launch, when an earlier recording was never saved.
    /// Attach at the root.
    ///
    /// - Parameter isAllowed: pass `false` while another launch sheet is up; the
    ///   offer comes when it turns `true`.
    func recoveryOffer(when isAllowed: Bool = true) -> some View {
        modifier(RecoveryOffer(isAllowed: isAllowed))
    }
}
