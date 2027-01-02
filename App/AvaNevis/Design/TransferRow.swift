import AVCore
import AVModels
import SwiftUI

/// One download that a later page of the setup, Record or Import shows.
enum TransferItem: Hashable, Identifiable {
    /// Speech to text, with the language it is named by.
    case speech(SpeechAsset, language: String?)
    /// A model that finds speakers or writes summaries.
    case model(ModelID)

    var id: Self { self }

    /// The model the app downloads for it. `nil` for Apple's packs, which the system downloads.
    @MainActor var pinned: ModelID? {
        switch self {
        case .speech(let asset, _): AssetStates.model(of: asset)
        case .model(let model): model
        }
    }
}

/// What is said about one download. Pure.
struct TransferContent: Hashable, Identifiable {
    let item: TransferItem
    var line: String
    /// Only when progress is measured.
    var fraction: Double?
    /// `187.4 MB of 632.2 MB`, when both are known.
    var amounts: String?
    var isFailed = false
    var isFinished = false
    /// What VoiceOver hears once when it changes: the line without the ticking number.
    var announcement: String

    var id: TransferItem { item }
    /// The app downloads it, so it can be cancelled and mobile data says something about it.
    @MainActor var canBeControlled: Bool { item.pinned != nil && !isFailed && !isFinished }

    /// `nil`: there is nothing to say about this download.
    /// - Parameters:
    ///   - bytes: the size of the whole download, when it is known.
    ///   - wasArriving: it was on its way while this was followed, so being here is news.
    @MainActor init?(item: TransferItem, state: ModelSetupState, bytes: Int64?, wasArriving: Bool, device: String) {
        self.item = item
        let purpose: String?
        let language: String?
        switch item {
        case .speech(_, let code):
            purpose = nil
            language = code.map { LanguageNames.name(LanguageNames.base($0)) }
        case .model(let model):
            purpose = SpeakerModels.all.contains(model) ? String(localized: "Speaker model") : String(localized: "Summary model")
            language = nil
        }
        /// A model that is not speech is named by its purpose first.
        func said(_ words: String) -> String { purpose.map { QueueWording.joined([$0, words]) } ?? words }
        switch state {
        case .waiting(let reason):
            line = said(TextState.waitingForDownload(reason, bytes: bytes).line(device: device))
            announcement = line
        case .downloading(let received, let total, let fraction):
            let plain: String = switch item {
            case .speech: language.map { String(localized: "Downloading \($0)") } ?? QueueWording.downloading
            case .model(let model):
                SpeakerModels.all.contains(model)
                    ? String(localized: "Downloading speaker model") : String(localized: "Downloading summary model")
            }
            announcement = plain
            guard fraction > 0 else { line = plain; break }
            self.fraction = fraction
            line = QueueWording.joined([
                item.pinned == nil ? LanguageNames.engine(.appleSpeech) : plain, QueueWording.percent(fraction),
            ])
            if let total {
                amounts = String(localized: "\(ModelSetupPresentation.bytes(received)) of \(ModelSetupPresentation.bytes(total))")
            }
        case .verifying:
            line = said(TextState.checkingDownload.line(device: device))
            announcement = line
        case .failed(let code, _) where code != ModelSetupPresentation.removeFailedCode:
            // Beside other downloads it has to say which one.
            line = language.map { String(localized: "\($0) download failed · Try again") }
                ?? said(TextState.downloadFailed.line(device: device))
            announcement = line
            isFailed = true
        case .ready where wasArriving, .preparing where wasArriving:
            line = switch item {
            case .model(let model) where SpeakerModels.all.contains(model): String(localized: "Ready to find speakers")
            case .model: String(localized: "Ready for summaries")
            case .speech: language.map { String(localized: "\($0) is ready") } ?? String(localized: "Transcription is ready")
            }
            announcement = line
            isFinished = true
        case .notInstalled, .updateRequired, .removing, .ready, .preparing, .failed:
            return nil
        }
    }
}

/// The one row for however many downloads there are. Pure.
struct TransferSummary: Hashable {
    var line: String
    var fraction: Double?
    var needsAttention: Bool
    /// What a tap shows. Empty when all that is left to say is that one arrived.
    var open: [TransferContent]
    var announcement: String

    init?(_ contents: [TransferContent]) {
        // One that arrived yields to what is still going on.
        open = contents.filter { !$0.isFinished }
        needsAttention = open.contains(where: \.isFailed)
        if open.count > 1 {
            line = QueueWording.downloadCount(open.count)
            if needsAttention { line = QueueWording.joined([line, QueueWording.needsAttention]) }
            announcement = line
        } else if let one = open.first ?? contents.first {
            (line, fraction, announcement) = (one.line, one.fraction, one.announcement)
        } else {
            return nil
        }
    }
}

/// Follows downloads. It only looks: nothing here downloads.
@MainActor
@Observable
final class Transfers {
    /// To the whole percent, for the row.
    private var states: [TransferItem: ModelSetupState] = [:]
    /// Every byte, for the sheet.
    private var exact: [TransferItem: ModelSetupState] = [:]
    private var arrived: Set<TransferItem> = []
    private var sizes: [ModelID: Int64] = [:]
    private var items: [TransferItem] = []
    private(set) var hasLoaded = false
    @ObservationIgnored private var reported: Set<TransferItem> = []
    @ObservationIgnored private var generation = 0

    /// - Parameter forSheet: with the bytes as they are now. Whoever asks for them is drawn
    ///   again with each of them.
    func contents(device: String, forSheet: Bool = false) -> [TransferContent] {
        let states = forSheet ? exact : states
        return items.compactMap { item in
            states[item].flatMap {
                TransferContent(
                    item: item, state: $0, bytes: item.pinned.flatMap { sizes[$0] },
                    wasArriving: arrived.contains(item), device: device
                )
            }
        }
    }

    /// The whole size of the downloads that mobile data would be used for.
    func bytes(of contents: [TransferContent]) -> Int64? {
        let known = contents.filter(\.canBeControlled).compactMap { $0.item.pinned.flatMap { sizes[$0] } }
        return known.isEmpty ? nil : known.reduce(0, +)
    }

    /// Until the task is cancelled.
    func follow(_ items: [TransferItem], services: AppServices, speech: (any SpeechLanguageSetup)?) async {
        generation += 1
        let turn = generation
        self.items = items
        let itemSet = Set(items)
        states = states.filter { itemSet.contains($0.key) }
        exact = exact.filter { itemSet.contains($0.key) }
        arrived = arrived.intersection(itemSet)
        reported = []
        if items.isEmpty {
            hasLoaded = true
            return
        }
        hasLoaded = false
        for model in await services.models.models() { sizes[model.id] = model.downloadSize }
        guard !Task.isCancelled, generation == turn else { return }
        await withTaskGroup(of: Void.self) { group in
            for item in items {
                group.addTask { [self] in
                    let updates: AsyncStream<ModelSetupState>? = switch item {
                    case .speech(let asset, _): await AssetStates.stream(of: asset, services: services, speech: speech)
                    case .model(let model): await services.models.stateStream(of: model)
                    }
                    if let updates {
                        for await state in updates { await receive(state, of: item, turn: turn) }
                    }
                    if !Task.isCancelled { await markReported(item, turn: turn) }
                }
            }
        }
    }

    private func receive(_ state: ModelSetupState, of item: TransferItem, turn: Int) {
        guard generation == turn else { return }
        exact[item] = state
        if states[item]?.looksLike(state) != true { states[item] = state }
        if state.isArriving, !arrived.contains(item) { arrived.insert(item) }
        // A cancelled download that comes back later is not this one.
        if state == .notInstalled, arrived.contains(item) { arrived.remove(item) }
        markReported(item, turn: turn)
    }

    private func markReported(_ item: TransferItem, turn: Int) {
        guard generation == turn else { return }
        reported.insert(item)
        if !hasLoaded, reported.count >= items.count { hasLoaded = true }
    }
}

/// The compact row of the downloads that run, wait, failed or just arrived, with its sheet.
/// Nothing is drawn when there is none.
struct TransferRow: View {
    let items: [TransferItem]
    @Environment(AppServices.self) private var services
    @Environment(SettingsDependencies.self) private var dependencies
    @State private var transfers = Transfers()
    @State private var isOpen = false

    init(_ items: [TransferItem]) { self.items = items }

    var body: some View {
        let summary = TransferSummary(transfers.contents(device: SettingsDependencies.deviceName))
        VStack(spacing: 0) {
            if let summary { row(summary) }
        }
        .task(id: items) { await transfers.follow(items, services: services, speech: dependencies.speech) }
        .onChange(of: summary?.announcement) { _, news in
            if let news { AccessibilityNotification.Announcement(news).post() }
        }
        .sheet(isPresented: $isOpen) { TransferSheet(transfers: transfers) }
    }

    private func row(_ summary: TransferSummary) -> some View {
        Button { isOpen = true } label: {
            HStack(spacing: AvaTheme.gap) {
                VStack(alignment: .leading, spacing: AvaTheme.small) {
                    Text(summary.line)
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(AvaTheme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    if let fraction = summary.fraction {
                        ProgressView(value: fraction).tint(AvaTheme.accent).accessibilityHidden(true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .multilineTextAlignment(.leading)
                if summary.needsAttention {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(AvaTheme.warning).accessibilityHidden(true)
                }
                if !summary.open.isEmpty {
                    Image(systemName: "chevron.forward").font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary).accessibilityHidden(true)
                }
            }
            .padding(.horizontal, AvaTheme.groupGap)
            .padding(.vertical, AvaTheme.gap)
            .frame(minHeight: AvaTheme.target)
        }
        .buttonStyle(NoticeButtonStyle())
        // Nothing is left to open once it is here.
        .allowsHitTesting(!summary.open.isEmpty)
    }
}

/// What each download is doing, and what can be done about it.
struct TransferSheet: View {
    let transfers: Transfers
    @Environment(\.dismiss) private var dismiss
    @Environment(AppServices.self) private var services
    @Environment(SettingsDependencies.self) private var dependencies
    @Environment(AppPreferences.self) private var preferences
    @State private var cancelling: TransferItem?

    var body: some View {
        let contents = transfers.contents(device: SettingsDependencies.deviceName, forSheet: true)
        let open = contents.filter { !$0.isFinished }
        NavigationStack {
            Group {
                // One that failed alone opens its own page, with the reason, the size and the room.
                if open.count == 1, open[0].isFailed {
                    page(open[0].item)
                } else {
                    SetupPage {
                        if contents.isEmpty {
                            if transfers.hasLoaded {
                                Text("No active downloads.")
                                    .foregroundStyle(AvaTheme.secondary)
                            } else {
                                ProgressView("Checking downloads")
                                    .frame(maxWidth: .infinity)
                            }
                        } else {
                            ForEach(open.isEmpty ? contents : open) { card($0) }
                            if open.contains(where: \.canBeControlled) {
                                MobileDataChoice(isOn: mobileData, bytes: transfers.bytes(of: open))
                            }
                        }
                    }
                    .navigationTitle(open.count > 1 ? QueueWording.downloads : String(localized: "Download"))
                    .navigationBarTitleDisplayMode(.inline)
                }
            }
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        // Cancelled or deleted: dismiss when a previously visible download disappears.
        .onChange(of: contents.isEmpty) { wasEmpty, isEmpty in if !wasEmpty, isEmpty { dismiss() } }
        .confirmationDialog(
            "Cancel download?", isPresented: Binding { cancelling != nil } set: { if !$0 { cancelling = nil } },
            titleVisibility: .visible, presenting: cancelling
        ) { item in
            Button("Cancel download", role: .destructive) { cancel(item) }
            Button("Keep downloading", role: .cancel) {}
        } message: { _ in
            Text("Files downloaded so far are kept.")
        }
    }

    private func card(_ content: TransferContent) -> some View {
        InfoCard(title: content.line, purpose: content.amounts ?? "") {
            if let fraction = content.fraction {
                ProgressView(value: fraction).tint(AvaTheme.accent)
                    .accessibilityValue(fraction.formatted(.percent.precision(.fractionLength(0))))
            }
            if content.isFailed {
                NavigationLink("Try again") { page(content.item) }.contentButton(.secondary, maxWidth: .infinity)
            }
            if content.canBeControlled {
                Button("Cancel download") { cancelling = content.item }.contentButton(.secondary, maxWidth: .infinity)
            }
        }
    }

    @ViewBuilder private func page(_ item: TransferItem) -> some View {
        switch item {
        case .speech(let asset, let language): SpeechAssetScreen(asset: asset, languages: language.map { [$0] } ?? [])
        case .model(let model): ModelChoicePage(model: model)
        }
    }

    private var mobileData: Binding<Bool> {
        Binding {
            preferences.allowCellularModelDownloads
        } set: { allowed in
            preferences.allowCellularModelDownloads = allowed
            let details = dependencies.modelDetails
            Task { await details.setMobileDataAllowed(allowed) }
        }
    }

    private func cancel(_ item: TransferItem) {
        guard let model = item.pinned else { return }
        let setup = ModelSetupModel(model: model, services: services, dependencies: dependencies, preferences: preferences)
        Task { await setup.perform(.cancel) }
    }
}
