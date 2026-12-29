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

    var body: some View {
        VStack(alignment: .leading, spacing: AvaTheme.gap) {
            if let name {
                Text(name).font(.headline).foregroundStyle(AvaTheme.ink)
            } else {
                Text("Status")
                    .font(AvaTheme.instrumentLabel).tracking(em: 0.08, of: .caption)
                    .foregroundStyle(AvaTheme.ink)
            }
            ModelStatus(state: state)
        }
        .accessibilityElement(children: .combine)
    }
}

/// The state of a model in a line, or its progress.
struct ModelStatus: View {
    let state: ModelSetupState

    var body: some View {
        Group {
            switch state {
            case .notInstalled: StatusLine(text: "Not installed", symbol: "arrow.down.circle")
            case .waiting(let reason):
                StatusLine(text: reason == .waitingForWiFi ? "Waiting for Wi-Fi" : "Waiting for a connection", symbol: "clock")
            case .downloading(_, _, let fraction): FractionProgress(title: "Downloading", fraction: fraction)
            case .verifying: StatusLine(text: "Verifying download", symbol: "checkmark.shield")
            case .preparing: StatusLine(text: "Preparing model", symbol: "hourglass")
            case .ready: StatusLine(text: "Ready", tone: .success)
            case .updateRequired: StatusLine(text: String(localized: "Update required"), tone: .warning)
            case .removing: StatusLine(text: "Removing model", symbol: "trash")
            case .failed(_, let message): StatusLine(text: message, tone: .error)
            }
        }
        .font(AvaTheme.metadata)
    }
}

/// A model and its state on one line where both fit, and below each other otherwise.
struct ModelRow<Status: View>: View {
    let name: String
    /// Below the name: a size, what it is good at.
    var detail: String?
    var isTall = false
    @ViewBuilder let status: () -> Status
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            if isTall || typeSize.isAccessibilitySize {
                stacked
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: AvaTheme.gap) {
                        title
                        Spacer(minLength: AvaTheme.gap)
                        status()
                    }
                    // A long name wraps, and the status keeps its column.
                    HStack(spacing: AvaTheme.gap) {
                        title
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(idealWidth: 150, maxWidth: .infinity, alignment: .leading)
                        status().fixedSize(horizontal: true, vertical: false)
                    }
                    stacked
                }
            }
        }
        .foregroundStyle(AvaTheme.ink)
        .font(.body)
        .accessibilityElement(children: .combine)
    }

    private var stacked: some View {
        VStack(alignment: .leading, spacing: AvaTheme.small) {
            title
            status()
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

extension ModelRow where Status == ModelStatus {
    init(name: String, state: ModelSetupState) {
        self.init(name: name, isTall: state.needsWidth) { ModelStatus(state: state) }
    }
}

extension ModelSetupState {
    /// A bar needs the width, and a failure is a sentence.
    var needsWidth: Bool {
        switch self {
        case .downloading, .failed: true
        default: false
        }
    }
}
