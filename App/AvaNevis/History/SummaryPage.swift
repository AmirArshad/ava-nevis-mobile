import AVCore
import AVTranscription
import SwiftUI

/// The two sides of a recording's page.
enum DetailPage: Hashable, CaseIterable {
    case transcript, summary

    static var first: DetailPage {
        #if DEBUG
        if UserDefaults.standard.string(forKey: "HistoryPreview")?.hasPrefix("summary") == true { return .summary }
        #endif
        return .transcript
    }

    var title: LocalizedStringKey {
        switch self {
        case .transcript: "Transcript"
        case .summary: "Summary"
        }
    }
}

struct DetailPagePicker: View {
    @Binding var page: DetailPage
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let picker = Picker("Show", selection: $page) {
            ForEach(DetailPage.allCases, id: \.self) { Text($0.title) }
        }
        Group {
            // The words do not fit side by side.
            if typeSize.isAccessibilitySize {
                picker.pickerStyle(.menu).frame(maxWidth: .infinity, alignment: .leading)
            } else {
                picker.pickerStyle(.segmented)
            }
        }
        .frame(maxWidth: AvaTheme.readingWidth - 2 * AvaTheme.gap)
        .padding(.horizontal, AvaTheme.inset)
        .padding(.bottom, AvaTheme.gap)
        .frame(maxWidth: .infinity)
    }
}

/// The summary as one reading column: what is going on, what to be careful about, and the text.
struct SummaryPage<Header: View>: View {
    let model: RecordingSummaryModel
    let player: PlayerModel
    var readTranscript: () -> Void = {}
    @ViewBuilder let header: Header
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    #if DEBUG
    @State private var place = ScrollPosition(edge: .top)
    #endif
    private let thisModel = RunEnvironment.current().deviceModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AvaTheme.inset) {
                header
                Group {
                    SummaryStatus(model: model, readTranscript: readTranscript)
                    if let shown = model.shown {
                        // At the largest text the source fills a screen, and what to be careful about comes first.
                        if typeSize.isAccessibilitySize { SummaryCautions(model: model, summary: shown) }
                        SummarySourceRow(model: model, summary: shown, thisModel: thisModel)
                        if !typeSize.isAccessibilitySize { SummaryCautions(model: model, summary: shown) }
                        SummaryBody(summary: shown, player: player).id(shown.id)
                    }
                }
                .padding(.horizontal, AvaTheme.gap)
            }
            .frame(maxWidth: AvaTheme.readingWidth)
            .padding(.horizontal, AvaTheme.gap)
            .padding(.bottom, AvaTheme.section)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        #if DEBUG
        .scrollPosition($place)
        .task {
            let start = UserDefaults.standard.double(forKey: "SummaryScroll")
            guard start > 0 else { return }
            try? await Task.sleep(for: .seconds(1))
            place.scrollTo(y: start)
        }
        #endif
        .onChange(of: scenePhase) {
            if scenePhase == .active { Task { await model.refreshAvailability() } }
        }
    }
}

// MARK: - Making one

/// The offer, the work, or why there is neither.
private struct SummaryStatus: View {
    let model: RecordingSummaryModel
    let readTranscript: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.mayGoOnAway) private var mayGoOnAway

    var body: some View {
        if let job = model.job, model.isWorking {
            work(job)
        } else if let failure = model.failure {
            let reason = SummaryWording.failure(failure, writer: model.asked)
            // A refusal says by itself that there is no summary, and the way on has to clear the player.
            InfoCard(
                title: failure == .refused ? reason : String(localized: "Couldn’t make a summary"),
                purpose: failure == .refused ? "" : reason, tone: .error
            ) {
                SummaryOffer(model: model, offer: model.offer(after: failure, asked: model.asked), format: model.askedFormat ?? model.nextFormat) {
                    model.askToMake(instead: .downloaded($0))
                }
            }
        } else if let problem = model.problem {
            StatusLine(text: problem, tone: .error)
        } else if let availability = model.availability,
                  // Also beside a summary that is there: the chosen model is gone.
                  model.shown == nil || availability == .needsSetup {
            offer(availability)
        }
    }

    private func work(_ job: SummaryJobState) -> some View {
        VStack(alignment: .leading, spacing: AvaTheme.inset) {
            line(job)
            if job == .waiting(.needsSetup) {
                if model.asked != .apple {
                    Button("Set up") { model.isSettingUp = true }.contentButton(.secondary, maxWidth: .infinity)
                } else if model.unavailableInSettings != nil, let notice = AppleModelNotice(.turnedOff) {
                    Text(verbatim: [notice.reason, notice.directions].compactMap(\.self).joined(separator: " "))
                        .font(.subheadline).foregroundStyle(AvaTheme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if job != .saving, job != .waiting(.paused) {
                Text(mayGoOnAway.contains(.summary)
                    ? "May continue when you leave AvaNevis." : "Pauses when you leave AvaNevis and resumes when you return.")
                    .font(.subheadline).foregroundStyle(AvaTheme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if job != .saving {
                Button("Cancel") { model.cancel() }.contentButton(.secondary, maxWidth: .infinity)
                    .accessibilityLabel("Cancel summary")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(AvaTheme.inset)
        .background(AvaTheme.surface, in: .rect(cornerRadius: AvaTheme.contentRadius))
    }

    @ViewBuilder private func line(_ job: SummaryJobState) -> some View {
        switch job {
        case .waiting(let reason):
            StatusLine(text: SummaryWording.waiting(reason), symbol: [.appNotActive, .paused].contains(reason) ? "pause.circle" : "clock")
        case .preparing: StatusLine(text: String(localized: "Preparing summary"), symbol: "hourglass")
        case .running(let piece, let count):
            ProgressView(value: Double(piece - 1), total: Double(count)) {
                Text(count == 1 ? "Making summary" : "Making summary · Part \(piece) of \(count)")
                    .font(.headline).foregroundStyle(AvaTheme.ink)
            }
            .tint(AvaTheme.accent)
            .accessibilityLabel("Making summary")
            .accessibilityValue(count == 1 ? Text(verbatim: "") : Text("Part \(piece) of \(count)"))
        case .saving: StatusLine(text: String(localized: "Saving summary"), symbol: "hourglass")
        case .completed, .failed: EmptyView()
        }
    }

    @ViewBuilder private func offer(_ availability: SummaryAvailability) -> some View {
        if let way = model.wayOn {
            SummaryWayOnView(way: way, model: model, readTranscript: readTranscript)
        } else {
            make(availability)
        }
    }

    private func make(_ availability: SummaryAvailability) -> some View {
        VStack(alignment: .leading, spacing: AvaTheme.groupGap) {
            if let reason = SummaryWording.unavailable(availability, writer: model.writer) {
                StatusLine(text: reason)
                if availability == .needsSetup {
                    SummaryOffer(model: model, offer: .settings, format: model.nextFormat) { _ in }
                }
            } else {
                Button("Make a summary", systemImage: "text.alignleft") { model.askToMake() }
                    .contentButton(.primary, maxWidth: .infinity)
                    .accessibilityValue(SummaryWording.formatLine(model.nextFormat))
                VStack(alignment: .leading, spacing: AvaTheme.small) {
                    formatAndModel
                    Text(verbatim: SummaryWording.oftenWrong(model.writer, model.nextFormat) ?? SummaryWording.disclaimer)
                }
                .font(.subheadline)
                .foregroundStyle(AvaTheme.secondary)
                .fixedSize(horizontal: false, vertical: true)
                if let other = model.offerBeforeMaking {
                    SummaryOffer(model: model, offer: other, format: model.nextFormat) { model.askToMake(with: $0, under: nil) }
                }
                Menu {
                    FormatChoices(model: model)
                } label: {
                    HStack(spacing: AvaTheme.gap) {
                        Text("Summarise as…")
                        Image(systemName: "chevron.down").font(.caption).accessibilityHidden(true)
                    }
                    .contentLinkLabel(maxWidth: .infinity)
                }
                .contentLink()
                .accessibilityHint(FormatChoices.hint)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, AvaTheme.gap)
    }

    /// One line, or two at the largest text.
    @ViewBuilder private var formatAndModel: some View {
        let format = SummaryWording.formatLine(model.nextFormat)
        let uses = String(localized: "Uses \(SummaryModels.name(model.writer)) on this \(HistoryText.device).")
        if typeSize.isAccessibilitySize {
            Text(verbatim: format)
            Text(verbatim: uses)
        } else {
            Text(verbatim: "\(format) · \(uses)")
        }
    }
}

/// What can be done where the chosen writer is not the one to ask.
private struct SummaryOffer: View {
    let model: RecordingSummaryModel
    let offer: RecordingSummaryModel.Offer
    /// The one a picked model writes in.
    let format: SummaryFormat
    let choose: (ModelID) -> Void

    var body: some View {
        switch offer {
        case .retry: tryAgain
        case .memory:
            if let explanation = SummaryModels.explanation(model.fit) {
                Text(verbatim: explanation).foregroundStyle(AvaTheme.secondary)
            }
            tryAgain
        case .settings:
            Button("Choose summary model") { model.isSettingUp = true }
                .contentButton(.secondary, maxWidth: .infinity)
                .accessibilityHint("Opens summary model choices in AvaNevis")
        case .models(let ids):
            if let only = ids.first, ids.count == 1 {
                Button("Summarise with \(SummaryModels.name(.downloaded(only)))") { choose(only) }
                    .contentButton(.secondary, maxWidth: .infinity)
                    .accessibilityHint("Uses this model for this summary only, in \(formatName) format.")
            } else {
                Menu {
                    ForEach(ids, id: \.self) { id in
                        Button(SummaryModels.name(.downloaded(id))) { choose(id) }
                    }
                } label: {
                    HStack(spacing: AvaTheme.gap) {
                        Text("Summarise with…")
                        Image(systemName: "chevron.down").font(.caption).accessibilityHidden(true)
                    }
                    .contentLinkLabel(maxWidth: .infinity)
                }
                .contentLink()
                .accessibilityHint("Uses the model you pick for this summary only, in \(formatName) format.")
            }
        }
    }

    private var formatName: String { SummaryWording.formatName(format) }

    private var tryAgain: some View {
        Button("Try again", systemImage: "arrow.clockwise") { model.tryAgain() }.contentButton(.secondary)
    }
}

/// Every format, for one summary. The recording's tag stays.
private struct FormatChoices: View {
    let model: RecordingSummaryModel

    static var hint: Text { Text("Choose a format for this summary only. The recording tag stays the same.") }

    var body: some View {
        ForEach(SummaryFormat.allCases, id: \.self) { format in
            Button { model.askToMake(as: format) } label: {
                Text(verbatim: SummaryWording.formatName(format))
                if let mark = SummaryWording.formatMark(format, tag: model.tag) { Text(verbatim: mark) }
            }
            .accessibilityLabel(SummaryWording.spokenChoice(format, tag: model.tag))
        }
    }
}

// MARK: - One that is there

/// Where and when it was made, the choice between two, and what can be done with it.
private struct SummarySourceRow: View {
    let model: RecordingSummaryModel
    let summary: RecordingSummary
    let thisModel: String
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: AvaTheme.gap) {
            HStack(alignment: .top, spacing: AvaTheme.gap) {
                VStack(alignment: .leading, spacing: 2) {
                    if model.summaries.count > 1 {
                        choice
                    } else {
                        Text(verbatim: SummaryWording.madeOn(summary, thisModel: thisModel)).foregroundStyle(AvaTheme.ink)
                    }
                    Group {
                        if let format = summary.format { Text(verbatim: SummaryWording.formatLine(format)) }
                        if !summary.model.isEmpty { Text(verbatim: summary.model) }
                        if let date = summary.madeAt { Text(verbatim: HistoryText.date(date)) }
                    }
                }
                .font(AvaTheme.metadata)
                .foregroundStyle(AvaTheme.secondary)
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Menu { actions } label: {
                    Image(systemName: "ellipsis")
                        .frame(minWidth: AvaTheme.target, minHeight: AvaTheme.target)
                        .contentShape(.rect)
                }
                .foregroundStyle(AvaTheme.accent)
                .accessibilityLabel("Summary actions")
            }
            // Beside one from the computer. With one made here, "Make again" is in the menu.
            if !hasOwn, model.availability == .ready, !model.isWorking, model.failure == nil {
                Button("Make a summary on this \(HistoryText.device)", systemImage: "text.alignleft") { model.askToMake() }
                    .contentButton(.secondary, maxWidth: typeSize.isAccessibilitySize ? .infinity : nil)
                    .accessibilityValue(SummaryWording.formatLine(model.nextFormat))
            }
        }
        .padding(.top, AvaTheme.gap)
    }

    private var hasOwn: Bool { model.summaries.contains { !$0.isFromDesktop } }

    /// The system's own menu picker cuts off a label of two lines.
    private var choice: some View {
        Menu {
            Picker("Choose a summary", selection: Binding { summary.id } set: { id in model.shown = model.summaries.first { $0.id == id } }) {
                ForEach(model.summaries) { Text(verbatim: SummaryWording.madeOn($0, thisModel: thisModel)).tag($0.id) }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: AvaTheme.small) {
                Text(verbatim: SummaryWording.madeOn(summary, thisModel: thisModel)).multilineTextAlignment(.leading)
                Image(systemName: "chevron.up.chevron.down").font(.footnote).accessibilityHidden(true)
            }
            .frame(minHeight: AvaTheme.target)
            .contentShape(.rect)
        }
        .foregroundStyle(AvaTheme.accent)
        .accessibilityHint("Switches between summaries")
    }

    @ViewBuilder private var actions: some View {
        if summary.text != nil {
            Button("Copy summary", systemImage: "doc.on.doc") { Task { await model.copy(summary) } }
            Button("Share", systemImage: "square.and.arrow.up") { Task { await model.share(summary) } }
        }
        if !model.isWorking {
            Group {
                if hasOwn { makeAgain }
                Menu("Summarise as…", systemImage: "list.bullet") { FormatChoices(model: model) }
                    .accessibilityHint(FormatChoices.hint)
            }
            .disabled(model.availability != .ready)
        }
        Divider()
        Button("Delete this summary", systemImage: "trash", role: .destructive) { model.question = .delete(summary) }
    }

    /// Names the format: in words when it is another one, else for VoiceOver.
    @ViewBuilder private var makeAgain: some View {
        if let format = model.otherFormat {
            Button("Make again in \(SummaryWording.formatName(format)) format", systemImage: "arrow.clockwise") { model.askToMake() }
        } else {
            Button("Make again", systemImage: "arrow.clockwise") { model.askToMake() }
                .accessibilityLabel("Make again, \(SummaryWording.formatLine(model.nextFormat))")
        }
    }
}

private struct SummaryBody: View {
    let summary: RecordingSummary
    let player: PlayerModel
    @State private var open: Set<String>

    init(summary: RecordingSummary, player: PlayerModel) {
        self.summary = summary
        self.player = player
        // The first list says what it was about. The rest is there with its number.
        _open = State(initialValue: Set([summary.text?.sections.first { !$0.items.isEmpty }?.key].compactMap(\.self)))
    }

    var body: some View {
        if let text = summary.text {
            SummaryProse(text: text.overview).padding(.vertical, AvaTheme.gap)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(text.sections) { section in
                    Hairline()
                    DisclosureGroup(isExpanded: Binding { open.contains(section.key) } set: { isOpen in
                        if isOpen { open.insert(section.key) } else { open.remove(section.key) }
                    }) {
                        VStack(alignment: .leading, spacing: AvaTheme.inset) {
                            ForEach(Array(section.items.enumerated()), id: \.offset) { SummaryItemView(item: $0.element, player: player) }
                        }
                        .padding(.vertical, AvaTheme.gap)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: AvaTheme.gap) {
                            Text(verbatim: SummaryWording.section(section.key)).font(.headline).foregroundStyle(AvaTheme.ink)
                            Spacer(minLength: AvaTheme.gap)
                            Text(section.items.count, format: .number).monospacedDigit().foregroundStyle(AvaTheme.secondary)
                        }
                        .frame(minHeight: AvaTheme.target)
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(.isHeader)
                    }
                    .tint(AvaTheme.accent)
                    .padding(.vertical, AvaTheme.small)
                }
            }
        } else {
            StatusLine(text: String(localized: "This summary could not be read."), tone: .error)
        }
    }
}

private struct SummaryItemView: View {
    let item: SummaryItem
    let player: PlayerModel
    @Environment(\.layoutDirection) private var layout

    var body: some View {
        VStack(alignment: .leading, spacing: AvaTheme.small) {
            if let title = item.title, !title.isEmpty { SummaryProse(text: title, isTitle: true) }
            if !item.text.isEmpty { SummaryProse(text: item.text) }
            if let note = item.note, !note.isEmpty { SummaryProse(text: note, color: AvaTheme.secondary) }
            if item.owner != nil || item.due != nil {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: AvaTheme.inset) { who }
                    VStack(alignment: .leading, spacing: AvaTheme.small) { who }
                }
                .font(AvaTheme.metadata)
                .foregroundStyle(AvaTheme.secondary)
                .labelStyle(RowLabelStyle())
                .frame(maxWidth: .infinity, alignment: edge)
            }
            if !item.times.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: AvaTheme.gap) { times }
                    VStack(alignment: .leading, spacing: 0) { times }
                }
                .frame(maxWidth: .infinity, alignment: edge)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// On the side where the text begins.
    private var edge: Alignment { item.text.edge(in: layout) }

    @ViewBuilder private var who: some View {
        if let owner = item.owner {
            Label { Text(verbatim: owner) } icon: { Image(systemName: "person") }.accessibilityLabel("Who: \(owner)")
        }
        if let due = item.due {
            Label { Text(verbatim: due) } icon: { Image(systemName: "calendar") }.accessibilityLabel("Due: \(due)")
        }
    }

    private var times: some View {
        // Where it was said, to be heard again. The summary stays in place.
        ForEach(Array(item.times.enumerated()), id: \.offset) { time in
            TimestampChip(seconds: time.element, state: nil) { player.seek(to: time.element) }
        }
    }
}

/// Words of a summary, each in its own direction. Not in the transcript's face: these
/// were not spoken.
private struct SummaryProse: View {
    let text: String
    var isTitle = false
    var color = AvaTheme.ink
    @Environment(\.layoutDirection) private var layout

    var body: some View {
        Text(verbatim: text)
            .font(text.isInArabicScript ? ArabicFont.font(.body, bold: isTitle) : isTitle ? .body.weight(.semibold) : .body)
            .writingDirection(strategy: .contentBased)
            .multilineTextAlignment(strategy: .writingDirectionBased)
            .foregroundStyle(color)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: text.edge(in: layout))
    }
}

extension String {
    fileprivate func edge(in layout: LayoutDirection) -> Alignment {
        guard let isRightToLeft else { return .leading }
        return isRightToLeft == (layout == .rightToLeft) ? .leading : .trailing
    }
}

/// What to be careful about. It stays: it has no cross. The disclaimer stands under every
/// summary and is calm; only what is wrong with this one has the warning colour.
private struct SummaryCautions: View {
    let model: RecordingSummaryModel
    let summary: RecordingSummary

    var body: some View {
        VStack(alignment: .leading, spacing: AvaTheme.gap) {
            if summary.isOutdated || summary.languageIsUnsure || !summary.missing.isEmpty {
                row(.warning) {
                    if summary.isOutdated { Text("The transcript has changed since this summary was made.") }
                    if summary.languageIsUnsure { Text("This summary may be in the wrong language.") }
                    if !summary.missing.isEmpty {
                        Text("Left out of this summary: \(SummaryWording.ranges(summary.missing))")
                            .accessibilityLabel("Left out of this summary: \(SummaryWording.spokenRanges(summary.missing))")
                    }
                }
                .fontWeight(.medium)
                .background(AvaTheme.warningBannerFill, in: .rect(cornerRadius: AvaTheme.contentRadius))
                .overlay { RoundedRectangle(cornerRadius: AvaTheme.contentRadius).strokeBorder(AvaTheme.warningBannerEdge, lineWidth: 1) }
            }
            row(.neutral) { Text(verbatim: SummaryWording.oftenWrong(summary.writer, summary.format) ?? SummaryWording.disclaimer) }.noticeShell()
            if let other = model.offer(under: summary) {
                SummaryOffer(model: model, offer: other, format: summary.format ?? model.nextFormat) { model.askToMake(with: $0, under: summary) }
            }
        }
    }

    private func row(_ tone: StatusLine.Tone, @ViewBuilder _ words: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: AvaTheme.gap) {
            RowSymbol(name: tone.symbol).foregroundStyle(tone.color)
            VStack(alignment: .leading, spacing: AvaTheme.gap) { words() }.foregroundStyle(AvaTheme.ink)
        }
        .font(.subheadline)
        .fixedSize(horizontal: false, vertical: true)
        .padding(AvaTheme.groupGap)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
