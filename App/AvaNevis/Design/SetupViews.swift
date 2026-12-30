import AVCore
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
    let title: String
    let purpose: String
    /// Puts the symbol of a result before the title.
    var tone: StatusLine.Tone?
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        VStack(alignment: .leading, spacing: AvaTheme.inset) {
            VStack(alignment: .leading, spacing: AvaTheme.gap) {
                HStack(alignment: .firstTextBaseline, spacing: AvaTheme.gap) {
                    if let tone { RowSymbol(name: tone.symbol).foregroundStyle(tone.color) }
                    Text(title).accessibilityAddTraits(.isHeader)
                }
                .font(AvaTheme.heading)
                // Empty when the title says it all.
                if !purpose.isEmpty { Text(purpose).foregroundStyle(AvaTheme.secondary) }
            }
            actions()
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(AvaTheme.inset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(AvaTheme.ink)
        .noticeShell()
        .accessibilityElement(children: .contain)
    }
}

/// `facts` holds whatever else must be read before the button, and stands above it.
struct ConsentCard<Facts: View>: View {
    let model: ModelDescriptor
    var buttonTitle = String(localized: "Download")
    var isEnabled = true
    /// What the last attempt came to, when it has no card of its own.
    var status: ModelSetupState?
    let download: () -> Void
    @ViewBuilder let facts: () -> Facts

    var body: some View {
        InfoCard(title: model.name, purpose: model.purpose) {
            if let status { ProgressRow(state: status) }
            if let bytes = model.downloadSize {
                Text("Download size: \(bytes, format: .byteCount(style: .file))").font(.headline)
            } else if model.kind == .systemAsset {
                Text("Apple doesn’t report the download size. Once installed, the system updates this pack automatically.")
            } else {
                StatusLine(text: "Download unavailable until the size is known.", tone: .warning)
            }
            // Below the size: two long addresses would push it off the first screen.
            if let source = model.source {
                SourceLine(source: source)
            }
            facts()
            if model.downloadSize != nil || model.kind == .systemAsset {
                Button(action: download) {
                    Label(buttonTitle, systemImage: "arrow.down.circle")
                }
                .contentButton(.primary, maxWidth: .infinity)
                .disabled(!isEnabled)
                .accessibilityLabel("\(buttonTitle), \(model.name)")
                .accessibilityHint(model.purpose)
            }
        }
    }
}

/// Where a download comes from, always whole. An address says by itself what it is; a
/// name needs the word before it, and VoiceOver says it for both.
private struct SourceLine: View {
    let source: String

    var body: some View {
        (source.contains("/") ? Text(verbatim: source) : spoken)
            .font(.footnote)
            .foregroundStyle(AvaTheme.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(spoken)
    }

    private var spoken: Text { Text("From \(source)") }
}

extension ConsentCard where Facts == EmptyView {
    init(model: ModelDescriptor, download: @escaping () -> Void) {
        self.init(model: model, download: download) { EmptyView() }
    }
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
                StatusLine(text: reason == .waitingForWiFi ? "Waiting for Wi-Fi" : "Waiting for a connection", symbol: "clock")
            case .downloading(_, _, let fraction): FractionProgress(title: "Downloading", fraction: fraction)
            case .verifying: StatusLine(text: "Verifying download", symbol: "checkmark.shield")
            case .preparing: StatusLine(text: "Preparing model", symbol: "hourglass")
            case .ready:
                if justFinished {
                    StatusLine(text: String(localized: "Ready"), tone: .success)
                } else {
                    MarkLine.onDevice(spoken: String(localized: "Installed on this \(SettingsDependencies.deviceName)"))
                }
            case .updateRequired: StatusLine(text: String(localized: "Update required"), tone: .warning)
            case .removing: StatusLine(text: "Removing model", symbol: "trash")
            case .failed(_, let message): StatusLine(text: message, tone: .error)
            }
        }
        .font(AvaTheme.metadata)
    }
}

/// A model and its state on one line where both fit, and below each other otherwise. The
/// status and the arrow of a link stand at one height in both.
struct ModelRow<Status: View>: View {
    let name: String
    /// Below the name: a size, what it is good at.
    var detail: String?
    var isTall = false
    @ViewBuilder let status: () -> Status
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.modelRowIsLink) private var isLink

    var body: some View {
        Group {
            if isTall || typeSize.isAccessibilitySize {
                stacked
            } else if isLink {
                // The system's arrow is centred on the row, so nothing may stack by itself.
                sideBySide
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
                .frame(idealWidth: 150, maxWidth: .infinity, alignment: .leading)
            status().fixedSize(horizontal: true, vertical: false)
        }
    }

    private var stacked: some View {
        VStack(alignment: .leading, spacing: AvaTheme.small) {
            title
            if isLink {
                // The system's arrow would stand between the two lines, so it is drawn here.
                HStack(spacing: AvaTheme.gap) {
                    status().frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.forward")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            } else {
                status()
            }
        }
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
    /// For a link whose label is a `ModelRow`, with the row's `isTall`.
    func modelRowLink(isTall: Bool = false) -> some View { modifier(ModelRowLink(isTall: isTall)) }
}

private struct ModelRowLink: ViewModifier {
    let isTall: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    func body(content: Content) -> some View {
        content
            .environment(\.modelRowIsLink, true)
            .navigationLinkIndicatorVisibility(isTall || typeSize.isAccessibilitySize ? .hidden : .automatic)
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
