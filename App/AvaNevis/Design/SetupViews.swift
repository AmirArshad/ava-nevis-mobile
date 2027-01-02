import AVCore
import Network
import SwiftUI

struct EmptyState: View {
    let title: String
    let symbol: String
    let message: String

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: symbol).accessibilityAddTraits(.isHeader)
        } description: {
            Text(message).foregroundStyle(AvaTheme.secondary)
        }
    }
}

struct InfoCard<Actions: View>: View {
    /// Empty when the page above says it.
    let title: String
    let purpose: String
    /// Puts the symbol of a result before the title.
    var tone: StatusLine.Tone?
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        VStack(alignment: .leading, spacing: AvaTheme.inset) {
            if !title.isEmpty || !purpose.isEmpty { words }
            actions()
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(AvaTheme.inset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(AvaTheme.ink)
        .noticeShell()
        .accessibilityElement(children: .contain)
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: AvaTheme.gap) {
            if !title.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: AvaTheme.gap) {
                    if let tone { RowSymbol(name: tone.symbol).foregroundStyle(tone.color) }
                    Text(title).accessibilityAddTraits(.isHeader)
                }
                .font(AvaTheme.heading)
            }
            if !purpose.isEmpty { Text(purpose).foregroundStyle(AvaTheme.secondary) }
        }
    }
}

/// The free space a download asks for and what is there.
struct ConsentSpace: Hashable {
    var needed: Int64?
    var free: Int64?
}

/// Compact text for the onboarding storage line. Pure.
enum ConsentStorageText {
    static func summary(needed: Int64?, free: Int64?) -> (primary: String, secondary: String?) {
        switch (needed, free) {
        case let (needed?, free?):
            (
                String(localized: "Needs \(ModelSetupPresentation.bytes(needed)) free to install"),
                String(localized: "\(ModelSetupPresentation.bytes(free)) available")
            )
        case let (needed?, nil):
            (
                String(localized: "Needs \(ModelSetupPresentation.bytes(needed)) free to install"),
                String(localized: "Available space not reported by the system.")
            )
        case let (nil, free?):
            (String(localized: "\(ModelSetupPresentation.bytes(free)) available"), nil)
        case (nil, nil):
            (String(localized: "Available space not reported by the system."), nil)
        }
    }
}

/// Presentation density for `ConsentCard`.
enum ConsentCardStyle: Equatable {
    case standard
    case onboarding
}

/// What is read before a download, in one order: what it is for, its size, the room it
/// needs, what stays here, the technical facts behind a closed row, mobile data and the
/// button. `facts` holds warnings and limits, which are never behind that row.
struct ConsentCard<Facts: View>: View {
    let model: ModelDescriptor
    /// What it is for. `nil`: the model's name, where an engine is chosen.
    var heading: String?
    /// `false`: the page above has the same words as its title.
    var showsHeading = true
    var showsPurpose = true
    var style: ConsentCardStyle = .standard
    var buttonTitle = String(localized: "Download")
    var isEnabled = true
    /// What the last attempt came to, when it has no card of its own.
    var status: ModelSetupState?
    var space: ConsentSpace?
    var mobileData: Binding<Bool>?
    /// Stands in place of the button.
    var block: DownloadBlock?
    var checkAgain: () -> Void = {}
    let download: @MainActor () -> Void
    @Environment(\.consentFooter) private var footer
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var id = UUID()
    @ViewBuilder let facts: () -> Facts

    private var isOnboarding: Bool { style == .onboarding }

    var body: some View {
        InfoCard(
            title: isOnboarding ? "" : (showsHeading ? heading ?? model.name : ""),
            purpose: isOnboarding ? model.purpose : (showsPurpose ? model.purpose : "")
        ) {
            if let status { ProgressRow(state: status) }
            VStack(alignment: .leading, spacing: isOnboarding ? AvaTheme.small : AvaTheme.gap) {
                if let bytes = model.downloadSize {
                    FactRow("Download size", ModelSetupPresentation.bytes(bytes)).font(.headline)
                } else if model.kind != .systemAsset {
                    StatusLine(text: String(localized: "Download unavailable until the size is known."), tone: .warning)
                }
                if let space {
                    if isOnboarding {
                        ConsentStorageSummary(space: space)
                    } else {
                        if let needed = space.needed { FactRow("Free space needed", ModelSetupPresentation.bytes(needed)) }
                        FactRow(
                            "Free space available",
                            space.free.map(ModelSetupPresentation.bytes) ?? String(localized: "Not reported by the system")
                        )
                    }
                }
                if !isOnboarding {
                    Text("Stays on this \(SettingsDependencies.deviceName) and is used only here.")
                        .foregroundStyle(AvaTheme.secondary)
                }
            }
            .font(.subheadline.monospacedDigit())
            facts()
            if isOnboarding {
                if let mobileData {
                    Hairline()
                    MobileDataChoice(isOn: mobileData, bytes: model.downloadSize)
                }
                Hairline()
                DownloadDetails(model: model)
            } else {
                DownloadDetails(model: model)
                if let mobileData { MobileDataChoice(isOn: mobileData, bytes: model.downloadSize) }
            }
            if model.kind == .systemAsset {
                Text("Apple doesn’t report the download size.")
                    .font(.subheadline)
                    .foregroundStyle(AvaTheme.secondary)
            }
            if let block {
                StatusLine(text: block.reason, tone: .warning)
                if let hint = block.hint { Text(hint).foregroundStyle(AvaTheme.secondary) }
                if block.canCheckAgain {
                    Button("Check again", action: checkAgain).contentButton(.secondary, maxWidth: .infinity)
                }
            } else if model.downloadSize != nil || model.kind == .systemAsset {
                // Without a size, the line that says so stays directly above the button.
                if let footer, model.kind != .systemAsset, !typeSize.isAccessibilitySize {
                    Color.clear.frame(height: 0).accessibilityHidden(true)
                        .onChange(of: Offer(title: buttonTitle, isEnabled: isEnabled), initial: true) { _, offer in
                            footer.offer(SetupAction(title: offer.title, isEnabled: offer.isEnabled, run: download), by: id)
                        }
                        .onDisappear { footer.withdraw(by: id) }
                } else {
                    button
                }
            }
        }
    }
}

private struct ConsentStorageSummary: View {
    let space: ConsentSpace
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let text = ConsentStorageText.summary(needed: space.needed, free: space.free)
        ViewThatFits(in: .horizontal) {
            if !typeSize.isAccessibilitySize, let secondary = text.secondary, space.free != nil {
                Text(verbatim: "\(text.primary) · \(secondary)")
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: text.primary)
                if let secondary = text.secondary {
                    Text(verbatim: secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(AvaTheme.secondary)
        .accessibilityElement(children: .combine)
    }
}

private struct Offer: Equatable {
    let title: String
    let isEnabled: Bool
}

extension ConsentCard {
    private var button: some View {
        Button(action: download) {
            if typeSize.isAccessibilitySize {
                // The size on a line of its own, and no symbol: the words need the width.
                VStack(spacing: AvaTheme.small) {
                    ForEach(buttonTitle.components(separatedBy: " · "), id: \.self) { Text(verbatim: $0) }
                }
                .multilineTextAlignment(.center)
            } else {
                Label(buttonTitle, systemImage: "arrow.down.circle")
            }
        }
        .contentButton(.primary, maxWidth: .infinity)
        .disabled(!isEnabled)
        .accessibilityLabel("\(buttonTitle), \(heading ?? model.name)")
        .accessibilityHint(model.purpose)
    }
}

extension ConsentCard where Facts == EmptyView {
    init(model: ModelDescriptor, download: @escaping @MainActor () -> Void) {
        self.init(model: model, download: download) { EmptyView() }
    }
}

/// A label and its value on one line where both fit, and below each other otherwise.
struct FactRow: View {
    private let label: LocalizedStringKey
    private let value: String

    init(_ label: LocalizedStringKey, _ value: String) {
        self.label = label
        self.value = value
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack { Text(label); Spacer(); Text(value).foregroundStyle(AvaTheme.ink) }
            VStack(alignment: .leading, spacing: 0) { Text(label); Text(value).foregroundStyle(AvaTheme.ink) }
        }
        .foregroundStyle(AvaTheme.secondary)
        .accessibilityElement(children: .combine)
    }
}

/// The technical facts, closed until asked for: the model, every place it comes from and
/// what pins it.
private struct DownloadDetails: View {
    let model: ModelDescriptor

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: AvaTheme.gap) {
                Text(verbatim: model.name).foregroundStyle(AvaTheme.ink)
                // Always whole: an address is never cut off.
                if let source = model.source {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("From")
                        Text(verbatim: source).foregroundStyle(AvaTheme.ink)
                    }
                    .accessibilityElement(children: .combine)
                }
                if let revision = model.revision { FactRow("Revision", revision) }
                if let license = model.license { FactRow("Licence", license) }
                if let bytes = model.downloadSize { FactRow("Exact size", ModelSetupPresentation.exactBytes(bytes)) }
            }
            .font(.footnote.monospacedDigit())
            .foregroundStyle(AvaTheme.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, AvaTheme.gap)
        } label: {
            Text("Download details").multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
        }
        .tint(AvaTheme.accent)
        .frame(minHeight: AvaTheme.target)
    }
}

/// The actual setting, and what it means for this download. Switching it starts nothing.
struct MobileDataChoice: View {
    @Binding var isOn: Bool
    var bytes: Int64?

    var body: some View {
        VStack(alignment: .leading, spacing: AvaTheme.small) {
            Toggle("Use mobile data", isOn: $isOn).tint(AvaTheme.deep)
            Text(ConsentWords.mobileData(allowed: isOn, bytes: bytes))
                .font(.footnote).foregroundStyle(AvaTheme.secondary)
        }
    }
}

/// Whether the connection is one a download does not use unless allowed: mobile data, a
/// hotspot or Low Data Mode. It only looks, and opens no connection.
struct MeteredReader<Content: View>: View {
    @ViewBuilder let content: (Bool) -> Content
    @Environment(\.assumedMeteredConnection) private var assumed
    @State private var isMetered = false

    var body: some View {
        content(assumed ?? isMetered)
            .task {
                for await path in NWPathMonitor() {
                    isMetered = path.isExpensive || path.isConstrained || path.usesInterfaceType(.cellular)
                        // Mobile data is switched off for the app, and nothing else is there.
                        || path.status != .satisfied && path.unsatisfiedReason == .cellularDenied
                }
            }
    }
}

extension EnvironmentValues {
    /// For previews. `nil`: what the system says.
    @Entry var assumedMeteredConnection: Bool?
}

struct ProgressRow: View {
    /// Of a model. Without one the row is part of that model's card.
    var name: String?
    let state: ModelSetupState
    var justFinished = false

    var body: some View {
        VStack(alignment: .leading, spacing: AvaTheme.gap) {
            if let name {
                Text(name).font(.headline).foregroundStyle(AvaTheme.ink)
            } else {
                Text("Status")
                    .font(AvaTheme.instrumentLabel).tracking(em: 0.08, of: .caption)
                    .foregroundStyle(AvaTheme.ink)
            }
            ModelStatus(state: state, justFinished: justFinished)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Where a model stands, as one mark: a symbol and its words. A tick means only that a model
/// is in use, and the drive that it is here.
struct MarkLine: View {
    let symbol: String
    let text: String
    var symbolColor = AvaTheme.secondary
    var textColor = AvaTheme.secondary
    /// What VoiceOver says in place of the words, where they say too little.
    var spoken: String?

    static var inUse: MarkLine {
        MarkLine(symbol: "checkmark", text: String(localized: "In use"), symbolColor: AvaTheme.accent, textColor: AvaTheme.ink)
    }

    /// For one run. What Settings use is `inUse`.
    static var selected: MarkLine {
        MarkLine(symbol: "checkmark", text: String(localized: "Selected"), symbolColor: AvaTheme.accent, textColor: AvaTheme.ink)
    }

    /// - Parameter spoken: for a list that knows whether it is in use.
    static func onDevice(spoken: String) -> MarkLine {
        MarkLine(
            symbol: "internaldrive", text: String(localized: "On device"),
            symbolColor: AvaTheme.companion, textColor: AvaTheme.ink, spoken: spoken
        )
    }

    static var notDownloaded: MarkLine { MarkLine(symbol: "arrow.down.circle", text: String(localized: "Not downloaded")) }
    static var partly: MarkLine { MarkLine(symbol: "arrow.down.circle.dotted", text: String(localized: "Partly downloaded")) }
    static var downloadNeeded: MarkLine { MarkLine(symbol: "arrow.down", text: String(localized: "Download needed")) }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: AvaTheme.gap) {
            RowSymbol(name: symbol).foregroundStyle(symbolColor)
            Text(text).foregroundStyle(textColor).fixedSize(horizontal: false, vertical: true)
        }
        .multilineTextAlignment(.leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken ?? text)
    }
}

/// The state of a model in a line, or its progress.
struct ModelStatus: View {
    let state: ModelSetupState
    /// A download came to its end just now: the one time that is green.
    var justFinished = false

    var body: some View {
        Group {
            switch state {
            case .notInstalled: MarkLine.notDownloaded
            case .waiting(let reason):
                StatusLine(text: reason == .waitingForWiFi ? String(localized: "Waiting for Wi-Fi") : String(localized: "Waiting for a connection"), symbol: "clock")
            // Nothing is measured yet.
            case .downloading(_, nil, let fraction) where fraction <= 0: StatusLine(text: QueueWording.downloading, symbol: "arrow.down.circle")
            case .downloading(_, _, let fraction): FractionProgress(title: String(localized: "Downloading"), fraction: fraction)
            case .verifying: StatusLine(text: String(localized: "Checking download…"), symbol: "checkmark.shield")
            case .preparing: StatusLine(text: String(localized: "Preparing"), symbol: "hourglass")
            case .ready:
                if justFinished {
                    StatusLine(text: String(localized: "Ready"), tone: .success)
                } else {
                    MarkLine.onDevice(spoken: String(localized: "Installed on this \(SettingsDependencies.deviceName)"))
                }
            case .updateRequired: StatusLine(text: String(localized: "Update required"), tone: .warning)
            case .removing: StatusLine(text: String(localized: "Removing"), symbol: "trash")
            case .failed(_, let message): StatusLine(text: message, tone: .error)
            }
        }
        .font(AvaTheme.metadata)
    }
}

/// A name and its value or state on one line where both fit, and below each other otherwise:
/// the value never squeezes the name. The value and the arrow of a link stand at one height in both.
struct ModelRow<Status: View>: View {
    let name: String
    /// Below the name: a size, what it is good at.
    var detail: String?
    var isTall = false
    @ViewBuilder let status: () -> Status
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.modelRowIsLink) private var isLink
    /// Room for every short name on one line. A longer one wraps between its words.
    @ScaledMetric(relativeTo: .body) private var nameWidth: CGFloat = 150

    var body: some View {
        Group {
            if isTall || typeSize.isAccessibilitySize {
                stacked
            } else {
                ViewThatFits(in: .horizontal) {
                    sideBySide
                    stacked
                }
            }
        }
        .foregroundStyle(AvaTheme.ink)
        .font(.body)
        .accessibilityElement(children: .combine)
    }

    /// A long name wraps, and the status keeps its column.
    private var sideBySide: some View {
        HStack(spacing: AvaTheme.gap) {
            title
                .fixedSize(horizontal: false, vertical: true)
                .frame(minWidth: 0, idealWidth: nameWidth, maxWidth: .infinity, alignment: .leading)
            status().fixedSize(horizontal: true, vertical: false)
            if isLink { arrow }
        }
    }

    private var stacked: some View {
        VStack(alignment: .leading, spacing: AvaTheme.small) {
            title
            if isLink {
                HStack(spacing: AvaTheme.gap) {
                    status().frame(maxWidth: .infinity, alignment: .leading)
                    arrow
                }
            } else {
                status()
            }
        }
    }

    /// The system's arrow is centred on the row and would stand between two lines. Only the row
    /// knows whether it has two, so it always draws the arrow itself.
    private var arrow: some View {
        Image(systemName: "chevron.forward")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.tertiary)
            .accessibilityHidden(true)
    }

    private var title: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name)
            if let detail {
                Text(verbatim: detail).font(.footnote).foregroundStyle(AvaTheme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

extension EnvironmentValues {
    /// The row is the label of a link.
    @Entry var modelRowIsLink = false
}

extension View {
    /// For a link whose label is a `ModelRow`.
    func modelRowLink() -> some View {
        environment(\.modelRowIsLink, true).navigationLinkIndicatorVisibility(.hidden)
    }
}

extension ModelRow where Status == ModelStatus {
    init(name: String, state: ModelSetupState) {
        self.init(name: name, isTall: state.needsWidth) { ModelStatus(state: state) }
    }
}

extension ModelSetupState {
    /// A bar needs the width, and a wait or a failure is a sentence.
    var needsWidth: Bool {
        switch self {
        case .waiting, .downloading, .failed: true
        default: false
        }
    }
}
