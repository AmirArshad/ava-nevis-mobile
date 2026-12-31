import SwiftUI

/// The compact sheet shown after AvaNevis is chosen in another app's share menu.
/// Only ever about the one file being shared.
struct ShareView: View {
    let status: ShareStatus
    let cancel: () -> Void
    let done: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                content
                    .frame(maxWidth: AvaTheme.columnWidth, alignment: .leading)
                    .padding(.horizontal, AvaTheme.inset)
                    .padding(.top, AvaTheme.section)
                    .padding(.bottom, AvaTheme.inset)
                    .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .background(AvaTheme.background)
            .navigationTitle("AvaNevis")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbarItems }
            .onChange(of: announcementKey) { _, _ in
                AccessibilityNotification.Announcement(announcementText).post()
            }
        }
    }

    @ViewBuilder private var content: some View {
        switch status {
        case .copying(let fraction):
            copying(fraction)
        case .waiting(let title, let hasBanner):
            waiting(ShareKeptText(title: title, hasBanner: hasBanner))
        case .failed(let failure):
            failed(failure)
        }
    }

    @ViewBuilder private func copying(_ fraction: Double?) -> some View {
        if let fraction {
            let clamped = Self.clamped(fraction)
            FractionProgress(title: String(localized: "Copying file"), fraction: clamped)
                .font(AvaTheme.metadata)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HStack(spacing: AvaTheme.gap) {
                ProgressView()
                    .accessibilityHidden(true)
                Text("Copying file")
                    .foregroundStyle(AvaTheme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(AvaTheme.metadata)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.updatesFrequently)
        }
    }

    private func waiting(_ text: ShareKeptText) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            StatusLine(text: text.heading, symbol: "clock")
                .font(.headline)
            if let name = text.name {
                Text(verbatim: name)
                    .font(AvaTheme.recordingName(name))
                    .foregroundStyle(AvaTheme.ink)
                    .writingDirection(strategy: .contentBased)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, AvaTheme.groupGap)
            }
            Text(verbatim: text.next)
                .font(.subheadline)
                .foregroundStyle(AvaTheme.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, AvaTheme.gap)
        }
    }

    private func failed(_ failure: ShareFailure) -> some View {
        VStack(alignment: .leading, spacing: AvaTheme.gap) {
            StatusLine(text: String(localized: "Couldn’t copy file"), tone: .error)
                .font(.headline)
            Text(verbatim: Self.reason(for: failure))
                .font(.subheadline)
                .foregroundStyle(AvaTheme.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ToolbarContentBuilder private var toolbarItems: some ToolbarContent {
        switch status {
        case .copying:
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel", action: cancel)
            }
        case .waiting:
            ToolbarItem(placement: .confirmationAction) {
                Button("Done", action: done)
            }
        case .failed:
            ToolbarItem(placement: .confirmationAction) {
                Button("Close", action: done)
            }
        }
    }

    private enum AnnouncementKey: Equatable {
        case copying
        case waiting(String)
        case failed(ShareFailure)
    }

    private var announcementKey: AnnouncementKey {
        switch status {
        case .copying: .copying
        case .waiting(let title, _): .waiting(title)
        case .failed(let failure): .failed(failure)
        }
    }

    private var announcementText: String {
        switch status {
        case .copying:
            String(localized: "Copying file")
        case .waiting(let title, let hasBanner):
            ShareKeptText(title: title, hasBanner: hasBanner).spoken
        case .failed(let failure):
            String(localized: "Couldn’t copy file. \(Self.reason(for: failure))")
        }
    }

    static func clamped(_ fraction: Double) -> Double {
        guard fraction.isFinite else { return 0 }
        return min(1, max(0, fraction))
    }

    static func reason(for failure: ShareFailure) -> String {
        switch failure {
        case .notEnoughSpace(let needed?):
            let size = needed.formatted(.byteCount(style: .file))
            return String(localized: "Not enough storage. Needs about \(size). Free some space, then try again.")
        case .notEnoughSpace(nil):
            return String(localized: "Not enough storage to copy this file. Free some space, then try again.")
        case .unsupported:
            return String(localized: "AvaNevis can’t import this item. Share an audio or video file instead.")
        case .notHandedOver:
            return String(localized: "The other app didn’t send this file. Try again.")
        case .notCopied:
            return String(localized: "AvaNevis couldn’t save a copy of this file. Try again.")
        }
    }
}

#if DEBUG
#Preview("Copying (measured)") {
    ShareView(status: .copying(fraction: 0.42), cancel: {}, done: {})
}

#Preview("Copying (unmeasured)") {
    ShareView(status: .copying(fraction: nil), cancel: {}, done: {})
}

#Preview("Waiting") {
    ShareView(status: .waiting(title: "Planning call.m4a", hasBanner: true), cancel: {}, done: {})
}

#Preview("Waiting (no notification)") {
    ShareView(status: .waiting(title: "Planning call.m4a", hasBanner: false), cancel: {}, done: {})
}

#Preview("Failed") {
    ShareView(status: .failed(.notEnoughSpace(needed: 1_260_000_000)), cancel: {}, done: {})
}
#endif
