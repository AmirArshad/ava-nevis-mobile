import AVCore
import SwiftUI

/// One job or download: what it is, of what, where it stands, and what can be done.
struct QueueJobRow: View {
    let model: QueueModel
    let item: QueueItem
    @Environment(HistoryHost.self) private var host: HistoryHost?
    @Environment(AppPreferences.self) private var preferences: AppPreferences?
    @State private var sheet: RecordingStatus.Tap?

    var body: some View {
        // The status line is the way to the download, so no second button says it.
        let actions = model.actions(for: item).filter { $0 != .setUpModel || lineStatus?.tap == nil }
        VStack(alignment: .leading, spacing: AvaTheme.groupGap) {
            information(leavesRoomForMenu: actions.contains(.cancel))
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                .accessibilityActions {
                    if let lineStatus, let tap = lineStatus.tap { Button(lineStatus.text) { sheet = tap } }
                    ForEach(actions, id: \.self) { action in
                        Button(QueueWording.button(action)) { choose(action) }
                    }
                }
                // Beside the headline only, so that a large text has the whole width below it.
                .overlay(alignment: .topTrailing) {
                    if actions.contains(.cancel) { menu.offset(y: -AvaTheme.gap) }
                }
            if let technical { TechnicalDetails(text: technical) }
            buttons(actions.filter { $0 != .cancel })
        }
        .sheet(item: $sheet) { tap in
            switch tap {
            case .setUp(let asset, let language): SpeechAssetSetupSheet(asset: asset, language: language)
            case .download(let asset, let language): SpeechDownloadSheet(item: .speech(asset, language: language))
            }
        }
        .padding(.vertical, AvaTheme.small)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if actions.contains(.cancel) {
                Button(QueueWording.button(.cancel), systemImage: "xmark") { choose(.cancel) }
                    .tint(AvaTheme.recording)
            }
        }
    }

    private func information(leavesRoomForMenu: Bool) -> some View {
        VStack(alignment: .leading, spacing: AvaTheme.small) {
            Text(kind).font(.headline).foregroundStyle(AvaTheme.ink)
                .padding(.trailing, leavesRoomForMenu ? AvaTheme.target : 0)
            Text(verbatim: name)
                .font(nameFont)
                .foregroundStyle(AvaTheme.ink)
                .writingDirection(strategy: .contentBased)
                .multilineTextAlignment(strategy: .writingDirectionBased)
            status.font(AvaTheme.metadata)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var status: some View {
        switch item {
        case .job(let job):
            if case .running(let fraction?) = job.state {
                FractionProgress(title: model.status(of: job), fraction: fraction)
            } else if case .failed = job.state {
                StatusLine(text: model.status(of: job), tone: .error)
            } else if let lineStatus, lineStatus.tap != nil {
                RecordingStatusLine(status: lineStatus, act: { sheet = $0 }, isInRow: true)
            } else {
                StatusLine(text: model.status(of: job), symbol: symbol(of: job))
            }
            if job.isUnderWay, !job.runsAfterLeaving {
                Text(QueueWording.pausesOnLeaving).foregroundStyle(AvaTheme.secondary)
            }
        case .download(let download):
            switch download.state {
            case .downloading(_, _, let fraction):
                ProgressView(value: fraction) {
                    Text(QueueWording.progress(download.state)).foregroundStyle(AvaTheme.secondary)
                }
                .tint(AvaTheme.accent)
            case .failed: StatusLine(text: QueueWording.progress(download.state), tone: .error)
            case .waiting: StatusLine(text: QueueWording.progress(download.state), symbol: "clock")
            case .verifying: StatusLine(text: QueueWording.progress(download.state), symbol: "checkmark.shield")
            }
        }
    }

    /// Set for a transcription that waits for its files or for a person.
    private var lineStatus: RecordingStatus? {
        guard case .job(let job) = item, case .waiting = job.state, let state = model.textState(of: job),
              let request = model.requests[job.recordingID], let preferences else { return nil }
        return RecordingStatus(
            state, asset: preferences.withEngine(request).asset,
            language: request.language ?? preferences.languages.usual, device: model.device
        )
    }

    private func symbol(of job: WorkJob) -> String {
        if job.isPausing || job.state == .waiting(.paused) { return "pause.circle" }
        return job.isUnderWay ? "hourglass" : "clock"
    }

    private var kind: String {
        switch item {
        case .job(let job):
            if case .failed = job.state { QueueWording.failed(job.kind) } else { QueueWording.kind(job.kind) }
        case .download(let download): download.isFailed ? QueueWording.downloadFailed : QueueWording.download
        }
    }

    private var name: String {
        switch item {
        case .job(let job): model.name(of: job)
        // What the download is for. The names of these models say nothing here.
        case .download(let download) where SpeakerModels.all.contains(download.id): String(localized: "Speaker labels")
        case .download(let download) where SummaryModels.ordered(for: nil).contains(download.id): String(localized: "Summaries")
        case .download(let download): download.name
        }
    }

    private var nameFont: Font {
        if case .job = item { AvaTheme.recordingName(name) } else { .body }
    }

    private var technical: String? {
        if case .job(let job) = item, case .failed(let failure) = job.state { failure.technical } else { nil }
    }

    private var menu: some View {
        Menu {
            Button(QueueWording.button(.cancel), systemImage: "xmark", role: .destructive) { choose(.cancel) }
        } label: {
            Image(systemName: "ellipsis")
                .frame(width: AvaTheme.target, height: AvaTheme.target)
                .contentShape(.rect)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(Text(verbatim: "\(QueueWording.more), \(kind), \(name)"))
    }

    @ViewBuilder private func buttons(_ actions: [QueueAction]) -> some View {
        if !actions.isEmpty {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: AvaTheme.groupGap) { ForEach(actions, id: \.self) { button($0) }.lineLimit(1) }
                VStack(alignment: .leading, spacing: AvaTheme.groupGap) { ForEach(actions, id: \.self) { button($0) } }
            }
        }
    }

    @ViewBuilder private func button(_ action: QueueAction) -> some View {
        if action == .setUpModel, host == nil {
            Text(QueueWording.inSettings).font(AvaTheme.metadata).foregroundStyle(AvaTheme.secondary)
        } else {
            // In a list, a button without a style of its own would take the whole row's tap.
            Button(QueueWording.button(action)) { choose(action) }
                .contentButton(action == .dismiss ? .quiet : .secondary)
                .font(.subheadline)
                .accessibilityLabel(QueueWording.spoken(action, kind, name))
        }
    }

    private func choose(_ action: QueueAction) {
        if action == .setUpModel {
            host?.openModelSetup()
        } else {
            Task { await model.choose(action, on: item) }
        }
    }
}
