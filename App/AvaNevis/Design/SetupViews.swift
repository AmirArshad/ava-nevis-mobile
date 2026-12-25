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
            Text(message)
        }
    }
}

struct InfoCard<Actions: View>: View {
    let title: String
    let purpose: String
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        VStack(alignment: .leading, spacing: AvaTheme.inset) {
            Text(title).font(.title3.bold()).accessibilityAddTraits(.isHeader)
            Text(purpose).foregroundStyle(AvaTheme.secondary)
            actions()
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(AvaTheme.inset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(AvaTheme.ink)
        .background(AvaTheme.surface, in: .rect(cornerRadius: AvaTheme.radius))
        .accessibilityElement(children: .contain)
    }
}

struct ConsentCard: View {
    let model: ModelDescriptor
    let download: () -> Void

    var body: some View {
        InfoCard(title: model.name, purpose: model.purpose) {
            if let source = model.source {
                Text("From \(source)").font(.footnote).foregroundStyle(AvaTheme.secondary)
            }
            if let bytes = model.downloadSize {
                Text("Download size: \(bytes, format: .byteCount(style: .file))").font(.headline)
            } else if model.kind == .systemAsset {
                Text("Apple doesn’t provide the download size. The system may update this language pack automatically.")
            } else {
                StatusLine(text: "Download unavailable until the size is known.", tone: .warning)
            }
            if model.downloadSize != nil || model.kind == .systemAsset {
                Button(action: download) {
                    Label("Download", systemImage: "arrow.down.circle")
                        .frame(maxWidth: .infinity, minHeight: AvaTheme.target)
                        .foregroundStyle(AvaTheme.background)
                }
                .buttonStyle(.borderedProminent).tint(AvaTheme.accent)
                .accessibilityLabel("Download \(model.name)")
                .accessibilityHint(model.purpose)
            }
        }
    }
}

struct ProgressRow: View {
    let name: String
    let state: ModelSetupState

    var body: some View {
        VStack(alignment: .leading, spacing: AvaTheme.gap) {
            Text(name).font(.headline).foregroundStyle(AvaTheme.ink)
            switch state {
            case .notInstalled: StatusLine(text: "Not installed", symbol: "arrow.down.circle")
            case .waiting(let reason):
                StatusLine(text: reason == .waitingForWiFi ? "Waiting for Wi-Fi" : "Waiting for a connection", symbol: "clock")
            case .downloading(_, _, let fraction): FractionProgress(title: "Downloading", fraction: fraction)
            case .verifying: StatusLine(text: "Verifying download", symbol: "checkmark.shield")
            case .preparing: StatusLine(text: "Preparing model", symbol: "hourglass")
            case .ready: StatusLine(text: "Ready", tone: .success)
            case .removing: StatusLine(text: "Removing model", symbol: "trash")
            case .failed(_, let message): StatusLine(text: message, tone: .error)
            }
        }
        .font(AvaTheme.metadata)
        .accessibilityElement(children: .combine)
    }
}
