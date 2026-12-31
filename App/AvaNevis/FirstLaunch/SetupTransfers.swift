import AVCore
import AVModels
import SwiftUI

/// The downloads agreed to in the setup, as the one row on its later pages. Pure.
struct SetupTransfers: Equatable {
    enum Purpose: Hashable { case speech, speakers, summaries }

    struct Transfer: Equatable, Identifiable {
        var purpose: Purpose
        /// As in the status line of a recording, or `Speakers · 30%`.
        var line: String
        /// Measured, never guessed.
        var fraction: Double?
        var hasFailed: Bool
        var id: Purpose { purpose }
    }

    private(set) var all: [Transfer] = []

    /// - Parameters:
    ///   - speech: `nil` also where nobody takes the language.
    ///   - speakers: of the model that is wanted or in use, with the one it needs.
    init(
        speech: ModelSetupState? = nil, language: String? = nil, bytes: Int64? = nil,
        speakers: ModelSetupState? = nil, summaries: ModelSetupState? = nil, device: String = ""
    ) {
        if let speech, speech.isTransfer, let text = TextState(asset: speech, language: language, bytes: bytes) {
            all.append(Transfer(purpose: .speech, line: text.line(device: device), fraction: text.fraction, hasFailed: speech.isFailure))
        }
        if let found = Self.transfer(.speakers, String(localized: "Speakers"), speakers) { all.append(found) }
        if let found = Self.transfer(.summaries, String(localized: "Summaries"), summaries) { all.append(found) }
    }

    /// Without what the page itself shows.
    func besides(_ purpose: Purpose?) -> SetupTransfers {
        var others = self
        others.all.removeAll { $0.purpose == purpose }
        return others
    }

    /// `nil`: no row.
    var line: String? {
        guard let first = all.first else { return nil }
        guard all.count > 1 else { return first.line }
        let count = QueueWording.downloadCount(all.count)
        return all.contains(where: \.hasFailed) ? QueueWording.joined([count, QueueWording.needsAttention]) : count
    }

    var fraction: Double? { all.count == 1 ? all[0].fraction : nil }

    private static func transfer(_ purpose: Purpose, _ name: String, _ state: ModelSetupState?) -> Transfer? {
        guard let state, state.isTransfer else { return nil }
        var fraction: Double?
        let what: String
        switch state {
        case .waiting(let reason): what = QueueWording.download(reason)
        case .downloading(_, _, let part):
            fraction = part
            what = QueueWording.percent(part)
        case .failed: what = QueueWording.downloadFailed
        default: what = String(localized: "Checking download…")
        }
        return Transfer(purpose: purpose, line: QueueWording.joined([name, what]), fraction: fraction, hasFailed: state.isFailure)
    }
}

private extension ModelSetupState {
    var isFailure: Bool { if case .failed = self { true } else { false } }
    var isTransfer: Bool { isArriving || isFailure }
}

/// Follows the downloads of the setup for all its pages. It starts none.
@MainActor
@Observable
final class SetupTransfersModel {
    private let services: AppServices
    private let dependencies: SettingsDependencies
    private let preferences: AppPreferences
    private let assets = AssetStates()
    private let models: [ModelSetupModel]
    /// Arrived while the setup was open, and not shown yet.
    private(set) var arrived: String?
    @ObservationIgnored private var wasArriving: SpeechAsset?

    init(services: AppServices, dependencies: SettingsDependencies, preferences: AppPreferences) {
        self.services = services
        self.dependencies = dependencies
        self.preferences = preferences
        models = (SpeakerModels.all + ModelCatalogue.summaryModels).map {
            ModelSetupModel(model: $0, services: services, dependencies: dependencies, preferences: preferences)
        }
    }

    var speech: SetupSpeech { SetupSpeech(preferences.languages, table: preferences.table) }
    var speechState: ModelSetupState? { speech.asset.flatMap { assets.states[$0] } }
    var speechBytes: Int64? { speech.asset.flatMap(assets.bytes) }
    var speakerModel: ModelID? { preferences.wantedSpeakerModel ?? preferences.speakerModel }
    var summaryModel: ModelID? { preferences.wantedSummaryModel ?? preferences.summaryWriter.downloadedModel }

    var transfers: SetupTransfers {
        SetupTransfers(
            speech: speechState, language: speech.language, bytes: speechBytes, speakers: state(of: speakerModel),
            summaries: state(of: summaryModel), device: SettingsDependencies.deviceName
        )
    }

    private func state(of model: ModelID?) -> ModelSetupState? { models.first { $0.model == model }?.state }

    /// Until the task is cancelled.
    func follow() async {
        await withTaskGroup(of: Void.self) { group in
            for model in models { group.addTask { await model.observe(forRow: true) } }
            group.addTask { await self.followSpeech() }
            group.addTask { await self.noticeArrival() }
        }
    }

    private func followSpeech() async {
        var following: Task<Void, Never>?
        defer { following?.cancel() }
        var last: SpeechAsset?
        for await asset in Observations({ self.speech.asset }) {
            guard asset != last else { continue }
            last = asset
            following?.cancel()
            following = Task { await self.assets.follow([asset].compactMap(\.self), services: self.services, speech: self.dependencies.speech) }
        }
    }

    private func noticeArrival() async {
        for await state in Observations({ self.speechState }) {
            guard let state, let asset = speech.asset else { continue }
            if state.isArriving {
                wasArriving = asset
                arrived = nil
            } else if state.isUsable, wasArriving == asset {
                wasArriving = nil
                arrived = speech.readyLine
            }
        }
    }

    /// Said once: gone on the next page.
    func leftPage() { arrived = nil }
}

/// The downloads that go on while the setup does. Nothing where there are none, and nothing on
/// a step opened from Settings, whose own page shows its download.
struct SetupTransferRow: View {
    private let own: SetupTransfers.Purpose?
    @Environment(SetupTransfersModel.self) private var model: SetupTransfersModel?
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var isOpen = false

    init(besides own: SetupTransfers.Purpose? = nil) { self.own = own }

    var body: some View {
        if let model {
            let transfers = model.transfers.besides(own)
            Group {
                if let line = transfers.line {
                    Button { isOpen = true } label: { row(line, transfers) }
                        .buttonStyle(NoticeButtonStyle())
                        .accessibilityHint("Shows the download")
                } else if let arrived = model.arrived {
                    StatusLine(text: arrived, tone: .success)
                        .onDisappear { model.leftPage() }
                }
            }
            .sheet(isPresented: $isOpen) { SetupTransferSheet(model: model) }
        }
    }

    private func row(_ line: String, _ transfers: SetupTransfers) -> some View {
        HStack(spacing: AvaTheme.gap) {
            VStack(alignment: .leading, spacing: AvaTheme.gap) {
                HStack(alignment: .firstTextBaseline, spacing: AvaTheme.gap) {
                    let hasFailed = transfers.all.contains(where: \.hasFailed)
                    RowSymbol(name: hasFailed ? "exclamationmark.triangle" : "arrow.down.circle")
                        .foregroundStyle(hasFailed ? AvaTheme.warning : AvaTheme.secondary)
                    Text(verbatim: line).foregroundStyle(AvaTheme.ink).fixedSize(horizontal: false, vertical: true)
                }
                .font(AvaTheme.metadata)
                .multilineTextAlignment(.leading)
                if let fraction = transfers.fraction { ProgressView(value: fraction).tint(AvaTheme.accent).accessibilityHidden(true) }
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(AvaTheme.secondary)
                .accessibilityHidden(true)
        }
        .padding(AvaTheme.groupGap)
        .frame(maxWidth: .infinity, minHeight: AvaTheme.target, alignment: .leading)
    }
}

/// The page of the one download, or a list of several.
private struct SetupTransferSheet: View {
    let model: SetupTransfersModel
    /// What was on its way when the sheet opened: a page does not change into a list or away
    /// from what it showed because a download ends.
    @State private var opened: [SetupTransfers.Purpose] = []
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if let only = opened.first, opened.count == 1 {
                    page(only)
                } else {
                    SetupPage {
                        SetupCard {
                            ForEach(opened, id: \.self) { purpose in
                                if purpose != opened.first { Hairline() }
                                NavigationLink { page(purpose) } label: { ModelRow(name: line(purpose), status: { EmptyView() }) }
                                    .environment(\.modelRowIsLink, true)
                                    .buttonStyle(.plain)
                                    .frame(minHeight: AvaTheme.target)
                            }
                        }
                    }
                    .navigationTitle("Downloads")
                    .navigationBarTitleDisplayMode(.inline)
                }
            }
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .onAppear { if opened.isEmpty { opened = model.transfers.all.map(\.purpose) } }
    }

    /// One that has ended meanwhile keeps its name.
    private func line(_ purpose: SetupTransfers.Purpose) -> String {
        if let now = model.transfers.all.first(where: { $0.purpose == purpose }) { return now.line }
        return switch purpose {
        case .speech: model.speech.title
        case .speakers: String(localized: "Speakers")
        case .summaries: String(localized: "Summaries")
        }
    }

    @ViewBuilder private func page(_ purpose: SetupTransfers.Purpose) -> some View {
        switch purpose {
        case .speech:
            if let asset = model.speech.asset { SpeechAssetScreen(asset: asset, languages: model.speech.language.map { [$0] } ?? []) }
        case .speakers:
            if let id = model.speakerModel { ModelChoicePage(model: id) }
        case .summaries:
            if let id = model.summaryModel { ModelChoicePage(model: id) }
        }
    }
}
