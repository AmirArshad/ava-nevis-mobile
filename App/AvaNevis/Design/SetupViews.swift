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
                Text(purpose).foregroundStyle(AvaTheme.secondary)
            }
            actions()
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(AvaTheme.inset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(AvaTheme.ink)
        .background(AvaTheme.surface, in: .rect(cornerRadius: AvaTheme.contentRadius))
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
            if let status { ProgressRow(name: String(localized: "Status"), state: status) }
            if let source = model.source {
                Text("From \(source)").font(.footnote).foregroundStyle(AvaTheme.secondary)
            }
            if let bytes = model.downloadSize {
                Text("Download size: \(bytes, format: .byteCount(style: .file))").font(.headline)
            } else if model.kind == .systemAsset {
                Text("Apple doesn’t report the download size. After you install it, iOS keeps this language pack up to date by itself.")
            } else {
                StatusLine(text: "Download unavailable until the size is known.", tone: .warning)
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

extension ConsentCard where Facts == EmptyView {
    init(model: ModelDescriptor, download: @escaping () -> Void) {
        self.init(model: model, download: download) { EmptyView() }
    }
}

struct ProgressRow: View {
    let name: String
    let state: ModelSetupState

    var body: some View {
        VStack(alignment: .leading, spacing: AvaTheme.gap) {
            Text(name).font(.headline).foregroundStyle(AvaTheme.ink)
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
