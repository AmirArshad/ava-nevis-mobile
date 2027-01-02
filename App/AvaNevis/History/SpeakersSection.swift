import AVCore
import SwiftUI

/// Above the first line: who speaks in the transcript, the work of finding out, or the offer
/// to do it.
struct SpeakersSection: View {
    let model: RecordingSpeakersModel
    /// Of each speaker, the same as in the lines.
    let color: (String) -> Color
    @Environment(AppPreferences.self) private var preferences: AppPreferences?
    @Environment(\.mayGoOnAway) private var mayGoOnAway
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if isShown {
            VStack(alignment: .leading, spacing: AvaTheme.groupGap) {
                if let job = model.job, model.isWorking {
                    work(job)
                } else if let failure = model.failure {
                    failed(failure)
                } else if let outcome = model.outcome {
                    StatusLine(text: outcome, symbol: "person.2").font(AvaTheme.metadata)
                } else if model.showsReadyButton {
                    Button("Find speakers", systemImage: "person.2") { model.find() }.contentButton(.quiet)
                } else if model.showsOffer(preferences: preferences), let preferences {
                    SpeakerOffer(
                        options: model.downloadOptions,
                        open: { model.isSettingUp = true },
                        dismiss: { preferences.speakerOfferDismissed = true }
                    )
                }
                if let found = model.found, !found.speakers.isEmpty {
                    SpeakersStrip(model: model, found: found, color: color)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, AvaTheme.gap)
        }
    }

    /// Nothing at all where there is nothing to say, also no room for it.
    private var isShown: Bool {
        model.isWorking || model.failure != nil || model.outcome != nil
            || model.found?.speakers.isEmpty == false
            || model.showsReadyButton
            || model.showsOffer(preferences: preferences)
    }

    // MARK: Work

    private func work(_ job: SpeakerJobState) -> some View {
        // Low, because there is a transcript to read below it.
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: AvaTheme.gap)) : AnyLayout(HStackLayout(spacing: AvaTheme.inset))
        return VStack(alignment: .leading, spacing: AvaTheme.gap) {
            layout {
                line(job).frame(maxWidth: .infinity, alignment: .leading)
                if job == .waiting(.needsSetup) {
                    Button("Set up") { model.isSettingUp = true }.contentButton(.secondary, maxWidth: typeSize.isAccessibilitySize ? .infinity : nil)
                }
                if job != .saving {
                    Button("Cancel") { model.cancel() }.contentButton(.secondary, maxWidth: typeSize.isAccessibilitySize ? .infinity : nil)
                        .accessibilityLabel("Cancel finding speakers")
                }
            }
            if let note = note(job) {
                Text(verbatim: note)
                    .font(.subheadline).foregroundStyle(AvaTheme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(AvaTheme.groupGap)
        .noticeShell()
    }

    private func note(_ job: SpeakerJobState) -> String? {
        switch job {
        case .waiting(.appNotActive): String(localized: "Starts over when you return to AvaNevis.")
        case .waiting, .saving: nil
        default:
            mayGoOnAway.contains(.speakers)
                ? String(localized: "May continue when you leave AvaNevis. Starts over if paused or if you record.")
                : String(localized: "Starts over if you leave AvaNevis or record.")
        }
    }

    @ViewBuilder private func line(_ job: SpeakerJobState) -> some View {
        switch job {
        case .waiting(let reason):
            StatusLine(text: SpeakerWording.waiting(reason), symbol: reason == .appNotActive || reason == .paused ? "pause.circle" : "clock")
        case .preparing: StatusLine(text: String(localized: "Preparing to find speakers"), symbol: "hourglass")
        case .running(let fraction): FractionProgress(title: String(localized: "Finding speakers"), fraction: fraction)
        case .saving: StatusLine(text: String(localized: "Saving speakers"), symbol: "hourglass")
        case .completed, .failed: EmptyView()
        }
    }

    private func failed(_ failure: SpeakerFailure) -> some View {
        InfoCard(title: String(localized: "Couldn’t find speakers"),
                 purpose: failure == .transcriptChanged
                     ? SpeakerWording.failure(failure)
                     : SpeakerWording.failure(failure) + "\n" + String(localized: "Your transcript hasn’t changed."),
                 tone: .error) {
            if model.page.canFindSpeakers {
                Button("Try again", systemImage: "arrow.clockwise") { model.find() }.contentButton(.secondary)
            }
        }
    }

}

/// On the surface of a notice. All of it opens the setup; only the cross does not.
private struct SpeakerOffer: View {
    let options: [SpeakerDownloadOption]
    let open: () -> Void
    let dismiss: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: AvaTheme.groupGap) {
                VStack(alignment: .leading, spacing: AvaTheme.small) {
                    HStack(alignment: .firstTextBaseline, spacing: AvaTheme.gap) {
                        RowSymbol(name: "person.2").foregroundStyle(AvaTheme.secondary)
                        Text("Find speakers").fontWeight(.semibold).foregroundStyle(AvaTheme.ink)
                    }
                    .font(.subheadline)
                    // Only the title makes room for the cross.
                    .padding(.trailing, AvaTheme.target - AvaTheme.inset)
                    Text("See who spoke when. Runs on this \(HistoryText.device).")
                        .foregroundStyle(AvaTheme.secondary)
                        .besideRowSymbol()
                }
                example
                    .padding(.horizontal, AvaTheme.groupGap)
                    .padding(.vertical, AvaTheme.gap)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(AvaTheme.elevated, in: .rect(cornerRadius: AvaTheme.buttonRadius))
                    .besideRowSymbol()
                if !options.isEmpty {
                    VStack(alignment: .leading, spacing: AvaTheme.small) {
                        ForEach(options) { option in optionRow(option) }
                    }
                    .besideRowSymbol()
                }
                VStack(alignment: .leading, spacing: AvaTheme.gap) {
                    Hairline()
                    Text("Set up")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AvaTheme.strong)
                }
                .besideRowSymbol()
            }
            .font(.footnote)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(AvaTheme.inset)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(NoticeButtonStyle())
        .overlay(alignment: .topTrailing) {
            Button("Dismiss speaker suggestion permanently", systemImage: "xmark", action: dismiss)
                .labelStyle(.iconOnly)
                .contentButton(.quietest)
                .font(.footnote)
                .accessibilitySortPriority(-1)
        }
    }

    private var example: some View {
        Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: AvaTheme.small) { exampleItems }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: AvaTheme.groupGap) { exampleItems }
                        .fixedSize(horizontal: true, vertical: false)
                    WrappingRow(spacing: AvaTheme.groupGap) { exampleItems }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Example, Speaker 1 and Speaker 2")
    }

    @ViewBuilder private var exampleItems: some View {
        Text("Example")
            .font(.footnote)
            .foregroundStyle(AvaTheme.secondary)
        exampleSpeaker("Speaker 1", color: AvaTheme.speakers[0])
        exampleSpeaker("Speaker 2", color: AvaTheme.speakers[1])
    }

    private func exampleSpeaker(_ label: String, color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            SpeakerDot()
            Text(verbatim: label)
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(color)
    }

    private func optionRow(_ option: SpeakerDownloadOption) -> some View {
        let size = option.sizeText
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: AvaTheme.small) {
                Text(verbatim: option.name).foregroundStyle(AvaTheme.ink)
                Text(verbatim: "·").foregroundStyle(AvaTheme.secondary).accessibilityHidden(true)
                Text(verbatim: size).foregroundStyle(AvaTheme.secondary)
            }
            .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: option.name).foregroundStyle(AvaTheme.ink)
                Text(verbatim: size).foregroundStyle(AvaTheme.secondary)
            }
        }
        .font(.footnote)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(option.name), \(size)")
    }
}

// MARK: - The speakers

private struct SpeakersStrip: View {
    let model: RecordingSpeakersModel
    let found: RecordingSpeakers
    let color: (String) -> Color
    @State private var showsAll = false
    @Environment(\.dynamicTypeSize) private var typeSize

    private static let few = 3

    /// One more button would take the place of the one it hides.
    private var hidden: Int { showsAll || found.speakers.count <= Self.few + 1 ? 0 : found.speakers.count - Self.few }

    var body: some View {
        VStack(alignment: .leading, spacing: AvaTheme.small) {
            Hairline()
            HStack(alignment: .center, spacing: AvaTheme.gap) {
                Text("\(found.speakers.count) speakers").font(AvaTheme.heading).foregroundStyle(AvaTheme.ink)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if model.page.canFindSpeakers, !model.isWorking {
                    Menu {
                        FindAgainMenu(model: model)
                        Divider()
                        Button("Remove speakers", systemImage: "trash", role: .destructive) { model.askToRemove() }
                    } label: {
                        Image(systemName: "ellipsis")
                            .frame(minWidth: AvaTheme.target, minHeight: AvaTheme.target)
                            .contentShape(.rect)
                    }
                    .foregroundStyle(AvaTheme.accent)
                    .accessibilityLabel("Speaker actions")
                }
            }
            .frame(minHeight: AvaTheme.target)
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0)) : AnyLayout(WrappingRow(spacing: AvaTheme.inset))
            layout {
                ForEach(found.speakers.prefix(found.speakers.count - hidden)) { speaker in name(speaker) }
                if found.speakers.count > Self.few + 1 {
                    Button(showsAll ? String(localized: "Show fewer") : String(localized: "Show \(hidden) more")) { showsAll.toggle() }
                        .contentButton(.quietest)
                }
            }
            Group {
                Text(verbatim: SpeakerWording.source(found.result))
                if let note = SpeakerWording.limitNote(found.result) { Text(verbatim: note) }
            }
            .font(AvaTheme.metadata).foregroundStyle(AvaTheme.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private func name(_ speaker: RecordingSpeaker) -> some View {
        let text = HStack(alignment: .firstTextBaseline, spacing: 6) {
            SpeakerDot()
            Text(verbatim: speaker.name ?? speaker.label)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(color(speaker.label))
        if speaker.canBeNamed {
            // A short name starts at the edge too, and not in the middle of its target.
            Button { model.askName(speaker.label) } label: {
                HStack(alignment: .firstTextBaseline, spacing: AvaTheme.small) {
                    text
                    Image(systemName: "pencil").font(.footnote).foregroundStyle(AvaTheme.secondary)
                }
                .frame(minWidth: AvaTheme.target, alignment: .leading)
            }
                .contentButton(.quiet)
                .accessibilityLabel(speaker.name.map { "Rename \(speaker.label), currently \($0)" } ?? "Name \(speaker.label)")
        } else {
            text.frame(minHeight: AvaTheme.target)
        }
    }
}

/// The number is a choice only here: most people need not think about it.
struct FindAgainMenu: View {
    let model: RecordingSpeakersModel

    var body: some View {
        Menu {
            Section("Number of speakers") {
                Button("Automatic") { model.find() }
                ForEach(Array(SpeakerRequest.choices), id: \.self) { count in
                    Button { model.find(count) } label: { Text(count, format: .number) }
                }
            }
        } label: {
            Label("Find speakers again", systemImage: "arrow.clockwise")
        }
    }
}

/// From the leading edge, going on in the next row where one is full.
struct WrappingRow: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = rows(in: proposal.width ?? .infinity, subviews)
        return CGSize(width: proposal.width ?? rows.map(\.width).max() ?? 0, height: rows.reduce(0) { $0 + $1.height })
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var top = bounds.minY
        for row in rows(in: bounds.width, subviews) {
            var leading = bounds.minX
            for (index, size) in row.items {
                subviews[index].place(at: CGPoint(x: leading, y: top + (row.height - size.height) / 2), proposal: ProposedViewSize(size))
                leading += size.width + spacing
            }
            top += row.height
        }
    }

    private struct Row {
        var items: [(Int, CGSize)] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func rows(in width: CGFloat, _ subviews: Subviews) -> [Row] {
        var rows = [Row()]
        for index in subviews.indices {
            var size = subviews[index].sizeThatFits(.unspecified)
            // A long name goes over two lines and does not leave the page.
            if size.width > width { size = subviews[index].sizeThatFits(ProposedViewSize(width: width, height: nil)) }
            if let last = rows.last, !last.items.isEmpty, last.width + spacing + size.width > width { rows.append(Row()) }
            let gap = rows[rows.count - 1].items.isEmpty ? 0 : spacing
            rows[rows.count - 1].items.append((index, size))
            rows[rows.count - 1].width += gap + size.width
            rows[rows.count - 1].height = max(rows[rows.count - 1].height, size.height)
        }
        return rows
    }
}
