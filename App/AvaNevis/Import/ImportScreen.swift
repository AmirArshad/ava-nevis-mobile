import AVCore
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// The Import tab: choose a file, decide, and see how it goes, all in one place, so that a
/// visit to Settings comes back to the chosen file.
struct ImportScreen: View {
    let openSettings: () -> Void
    @Environment(ImportModel.self) private var model
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        NavigationStack {
            ImportContent(model: model, openSettings: openSettings)
                .background(AvaTheme.background)
                .brandedTitle("Import", inline: typeSize.isAccessibilitySize)
        }
        // Outside the stack: when the tab appears, not on the way back from a choice for the file.
        .task { await model.refresh() }
    }
}

/// What can be picked. Wider than what can be imported: a file the system cannot open is
/// refused with a sentence, and not greyed out without a word.
enum ImportTypes {
    static let all: [UTType] = [.audio, .movie, .audiovisualContent] + endings.compactMap { UTType(filenameExtension: $0) }
    /// Those the system may not count as audio or video by itself.
    static let endings = ["opus", "ogg", "oga", "m4v", "mkv", "mka", "webm", "avi", "flac", "wma", "wmv", "amr", "3gp"]
}

private struct ImportContent: View {
    let model: ImportModel
    let openSettings: () -> Void
    @Environment(WaitingFilesModel.self) private var waiting: WaitingFilesModel?
    @Environment(SettingsDependencies.self) private var settings: SettingsDependencies?
    @Environment(\.openRecording) private var openRecording
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var isChoosingFile = false
    @State private var isChoosingVideo = false
    @State private var video: PhotosPickerItem?
    /// The person has not been asked about notifications yet.
    @State private var canAskForNotifications = false
    @State private var scroll = ScrollPosition(edge: .top)
    /// Of everything between the bars.
    @State private var height: CGFloat = 0
    @AccessibilityFocusState private var isResultFocused: Bool
    @AccessibilityFocusState private var waitingFocus: WaitingFilesSection.FocusTarget?

    private var isLarge: Bool { typeSize.isAccessibilitySize }
    private var isLocked: Bool { settings?.appLock.isLocked ?? false }

    private func waitingDisplay(canImport: Bool) -> WaitingFilesDisplay? {
        guard let waiting else { return nil }
        return WaitingFilesDisplay(
            files: waiting.files,
            isUnreadable: waiting.isUnreadable,
            removing: waiting.removing,
            notRemoved: waiting.notRemoved,
            alreadySaved: waiting.alreadySaved,
            unchecked: waiting.unchecked,
            isLocked: isLocked,
            excluding: model.currentSharedID,
            canImport: canImport
        )
    }

    var body: some View {
        let display = model.display
        let waitingDisplay = waitingDisplay(canImport: display.canChoose)
        let notice = model.result.map { RecordNoticeContent($0, device: model.device, canOpenHistory: openRecording != nil) }
        ScrollView {
            Group {
                if display.showsSources {
                    sources(display, notice, waitingDisplay)
                } else {
                    VStack(alignment: .leading, spacing: AvaTheme.section) {
                        if let notice { noticeView(notice) }
                        ImportFilePage(
                            model: model,
                            display: display,
                            otherWaitingText: waitingDisplay?.otherWaitingText,
                            openSettings: openSettings
                        )
                        // Fixed to the edge they would cover what the largest text needs.
                        if isLarge { ImportActions(model: model, display: display) }
                    }
                    .padding(.top, AvaTheme.section)
                }
            }
            .frame(maxWidth: AvaTheme.columnWidth, alignment: .leading)
            .padding(.horizontal, AvaTheme.inset)
            .padding(.bottom, AvaTheme.inset)
            .frame(maxWidth: .infinity)
        }
        .scrollPosition($scroll)
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !isLarge, !display.showsSources {
                ImportActions(model: model, display: display)
                    .padding(AvaTheme.inset)
                    .frame(maxWidth: .infinity)
                    .background(AvaTheme.background)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        .background(AvaTheme.background)
        .fileImporter(isPresented: $isChoosingFile, allowedContentTypes: ImportTypes.all) { result in
            switch result {
            case .success(let url): model.choose(url, from: .files)
            case .failure(let error): model.choosingFailed(error)
            }
        }
        // In its current form: a conversion would cost time and room, and only the sound is wanted.
        .photosPicker(isPresented: $isChoosingVideo, selection: $video, matching: .videos, preferredItemEncoding: .current)
        .onChange(of: video) { _, chosen in
            guard let chosen else { return }
            video = nil
            model.choose(VideoTransfer(chosen))
        }
        .onAppear { model.isOnScreen = true }
        .onDisappear { model.isOnScreen = false }
        .task(id: model.choice.request) { await model.replan() }
        .task(id: model.hasSavedSharedFile) {
            canAskForNotifications = model.hasSavedSharedFile ? await RecordEnvironment.live.canAskForNotifications() : false
        }
        .onChange(of: display.showsSources) { scroll.scrollTo(edge: .top) }
        .onChange(of: waiting?.notRemoved) { _, title in
            guard title != nil else { return }
            if isLarge { scroll.scrollTo(edge: .top) }
            waitingFocus = .notRemoved
        }
        // Not for the outcome of the transcription, which can change while the user reads.
        .onChange(of: notice.map { [$0.title, $0.detail] }) { _, words in
            guard words != nil else { return }
            scroll.scrollTo(edge: .top)
            isResultFocused = true
        }
    }

    // MARK: Choosing

    private func sources(
        _ display: ImportDisplay,
        _ notice: RecordNoticeContent?,
        _ waitingDisplay: WaitingFilesDisplay?
    ) -> some View {
        VStack(spacing: 0) {
            // The room above the buttons is the same with and without a result, so that they
            // stay where they are. The largest text needs that room.
            Group {
                if let notice { noticeView(notice) } else { Color.clear.frame(height: 0) }
            }
            .padding(.bottom, notice == nil && isLarge ? 0 : AvaTheme.section)
            .frame(minHeight: isLarge ? nil : roomAbove, alignment: .bottom)
            // Below the buttons the largest text would start behind the tab bar.
            if isLarge, let waiting, let waitingDisplay, waitingDisplay.hasError {
                WaitingFilesErrors(waiting: waiting, display: waitingDisplay, focus: $waitingFocus).padding(.bottom, AvaTheme.inset)
            }
            if isLarge, let note = display.idleNote {
                ImportNoteView(note: note, isCentred: true, openSettings: openSettings).padding(.bottom, AvaTheme.inset)
            }
            VStack(spacing: AvaTheme.groupGap) {
                sourceButton("Choose from Files", "Audio or video", symbol: "folder") { isChoosingFile = true }
                sourceButton("Choose from Photos", "Video", symbol: "photo.on.rectangle") { isChoosingVideo = true }
            }
            .disabled(!display.canChoose)
            // Where it moves nothing above it. Only a tap on it asks for the permission.
            if canAskForNotifications {
                Button("Notify me when a shared file is ready to import", systemImage: "bell") {
                    Task {
                        _ = await RecordEnvironment.live.requestNotifications()
                        canAskForNotifications = await RecordEnvironment.live.canAskForNotifications()
                    }
                }
                .contentButton(.quiet)
                .font(.subheadline)
                .padding(.top, AvaTheme.gap)
            }
            Text(ImportWording.original)
                .font(.footnote)
                .foregroundStyle(AvaTheme.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                // Breaks between words that belong together at the usual sizes.
                .frame(maxWidth: isLarge ? nil : 280)
                .padding(.top, AvaTheme.inset)
            if !isLarge, let note = display.idleNote {
                ImportNoteView(note: note, isCentred: true, openSettings: openSettings).padding(.top, AvaTheme.section)
            }
            if let waiting, let waitingDisplay, waitingDisplay.showsSection {
                WaitingFilesSection(waiting: waiting, display: waitingDisplay, onImport: { file in
                    // The list may have changed since the row was drawn.
                    if waiting.canImport(file.id) { model.choose(file) }
                }, focus: $waitingFocus, showsErrors: !isLarge)
                .padding(.top, AvaTheme.section)
            }
        }
        .padding(.top, isLarge ? AvaTheme.gap : 0)
        .frame(maxWidth: .infinity)
    }

    static let buttonWidth: CGFloat = 320
    /// Of the two buttons together.
    @ScaledMetric private var buttonsHeight: CGFloat = 140
    /// A card with one sentence. A phone on its side has no middle to speak of.
    @ScaledMetric private var leastRoom: CGFloat = 200

    /// Puts the buttons near the middle.
    private var roomAbove: CGFloat { max(leastRoom, height * 0.46 - buttonsHeight / 2) }

    private func sourceButton(
        _ title: LocalizedStringKey, _ caption: LocalizedStringKey, symbol: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label {
                VStack(alignment: .leading, spacing: AvaTheme.small) {
                    Text(title)
                    Text(caption).font(.footnote).fontWeight(.regular)
                }
                .fixedSize(horizontal: false, vertical: true)
            } icon: {
                // Small enough for the column, so that both titles start together.
                Image(systemName: symbol).font(.subheadline)
            }
            .labelStyle(RowLabelStyle())
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentButton(.secondary, minSize: CGSize(width: AvaTheme.target, height: 64), maxWidth: .infinity)
        .frame(maxWidth: isLarge ? nil : Self.buttonWidth)
    }

    private func noticeView(_ content: RecordNoticeContent) -> some View {
        let id: RecordingID? = if case .saved(let saved) = model.result { saved.recording.recordingID } else { nil }
        // As wide as the two buttons below it, the row and the card alike.
        return NoticeView(content: content, recordingID: id, width: Self.buttonWidth, dismiss: { model.dismissResult() })
            .frame(maxWidth: content.place == .card && !isLarge ? Self.buttonWidth : nil)
            .frame(maxWidth: .infinity)
            .accessibilityFocused($isResultFocused)
    }
}

/// The chosen file, and below it the choices for it or how the import is going.
private struct ImportFilePage: View {
    let model: ImportModel
    let display: ImportDisplay
    var otherWaitingText: String? = nil
    let openSettings: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    /// The largest text has the reason why the import cannot start before everything else:
    /// where it belongs, it would be far below the edge.
    private var isLarge: Bool { typeSize.isAccessibilitySize }

    var body: some View {
        VStack(alignment: .leading, spacing: AvaTheme.section) {
            if isLarge {
                ForEach([display.startNote, display.spaceNote].compactMap(\.self), id: \.text) {
                    ImportNoteView(note: $0, openSettings: openSettings)
                }
            }
            if let name = model.state.name { file(name) }
            if display.showsChoices || display.status != nil || otherWaitingText != nil {
                VStack(alignment: .leading, spacing: AvaTheme.groupGap) {
                    if display.showsChoices { choices }
                    if let status = display.status { ImportStatusView(status: status) }
                    if let otherWaitingText {
                        Text(verbatim: otherWaitingText)
                            .font(AvaTheme.metadata)
                            .foregroundStyle(AvaTheme.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func file(_ name: String) -> some View {
        VStack(alignment: .leading, spacing: AvaTheme.groupGap) {
            Text(verbatim: name)
                .font(AvaTheme.recordingName(name))
                .foregroundStyle(AvaTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            if let candidate = model.state.candidate {
                facts(candidate)
                if !isLarge, let note = display.spaceNote { ImportNoteView(note: note, openSettings: openSettings) }
                if let tracks = ImportWording.tracks(candidate) {
                    Label(tracks, systemImage: "waveform")
                        .labelStyle(RowLabelStyle())
                        .font(AvaTheme.metadata)
                        .foregroundStyle(AvaTheme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func facts(_ candidate: ImportCandidate) -> some View {
        ViewThatFits(in: .horizontal) {
            if !isLarge {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: AvaTheme.section) {
                    GridRow { length(candidate); space(candidate) }
                }
            }
            VStack(alignment: .leading, spacing: AvaTheme.gap) { length(candidate); space(candidate) }
        }
        .labelStyle(RowLabelStyle())
        .font(AvaTheme.metadata)
    }

    private func length(_ candidate: ImportCandidate) -> some View {
        fact("Length", symbol: "clock", spoken: candidate.duration.map { DurationText.spoken($0) }) {
            if let duration = candidate.duration { DurationText(seconds: duration) } else { Text("Unknown") }
        }
    }

    private func space(_ candidate: ImportCandidate) -> some View {
        let size = candidate.neededBytes.map { ImportWording.size($0) }
        return fact("Space needed", symbol: "internaldrive", spoken: size) {
            if let size { Text(verbatim: size) } else { Text("Unknown") }
        }
    }

    private func fact(
        _ name: LocalizedStringKey, symbol: String, spoken: String?, @ViewBuilder value: () -> some View
    ) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(name).foregroundStyle(AvaTheme.secondary)
                value().foregroundStyle(AvaTheme.ink)
            }
        } icon: {
            Image(systemName: symbol).foregroundStyle(AvaTheme.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(name))
        .accessibilityValue(spoken.map { Text(verbatim: $0) } ?? Text("Unknown"))
    }

    // MARK: Choices

    private var choices: some View {
        @Bindable var choice = model.choice
        return VStack(alignment: .leading, spacing: 0) {
            Text("For this file")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AvaTheme.secondary)
                .accessibilityAddTraits(.isHeader)
                .padding(.bottom, AvaTheme.gap)
            Hairline()
            Toggle("Audio only", isOn: $choice.audioOnly)
                .tint(AvaTheme.deep)
                .foregroundStyle(AvaTheme.ink)
                .padding(.vertical, AvaTheme.gap)
                .frame(minHeight: AvaTheme.target)
            Hairline()
            if choice.audioOnly {
                Text(ImportWording.noTranscript)
                    .font(AvaTheme.metadata)
                    .foregroundStyle(AvaTheme.secondary)
                    .padding(.vertical, AvaTheme.groupGap)
            } else {
                ImportEngineRows(model: model, display: display, openSettings: openSettings)
            }
        }
    }
}

/// The engine and the language of this file, each with what is wrong about it below.
private struct ImportEngineRows: View {
    let model: ImportModel
    let display: ImportDisplay
    let openSettings: () -> Void
    @Environment(AppServices.self) private var services
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var engines: [EngineDescriptor] = []

    var body: some View {
        let choice = model.choice
        VStack(alignment: .leading, spacing: 0) {
            row("Engine", value: engineName) { EngineChoiceScreen(file: choice) }
            note(display.engineNote)
            Hairline()
            row("Language", value: languageName) { LanguageScreen(engine: choice.transcriptionEngine, file: choice) }
            note(display.languageNote)
            Hairline()
        }
        .task { engines = await services.transcription.engines() }
    }

    private var engineName: String {
        guard let engine = model.choice.transcriptionEngine else { return String(localized: "Not chosen") }
        return engines.first { $0.id == engine }?.name ?? engine.rawValue
    }

    private var languageName: String {
        LanguageNames.value(of: model.choice)
    }

    @ViewBuilder private func note(_ note: ImportDisplay.Note?) -> some View {
        if let note { ImportNoteView(note: note, openSettings: openSettings).padding(.bottom, AvaTheme.groupGap) }
    }

    private func row(_ name: LocalizedStringKey, value: String, @ViewBuilder destination: @escaping () -> some View) -> some View {
        NavigationLink(destination: destination) {
            HStack(spacing: AvaTheme.gap) {
                let layout = typeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: AvaTheme.small))
                    : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: AvaTheme.gap))
                layout {
                    Text(name).foregroundStyle(AvaTheme.ink)
                    if !typeSize.isAccessibilitySize { Spacer(minLength: AvaTheme.gap) }
                    Text(verbatim: value).foregroundStyle(AvaTheme.secondary)
                }
                if typeSize.isAccessibilitySize { Spacer(minLength: AvaTheme.gap) }
                Image(systemName: "chevron.forward")
                    .font(typeSize.isAccessibilitySize ? .caption.weight(.semibold) : .footnote.bold())
                    .foregroundStyle(AvaTheme.tertiary)
                    .accessibilityHidden(true)
            }
            .multilineTextAlignment(.leading)
            .padding(.vertical, AvaTheme.gap)
            .frame(minHeight: AvaTheme.target)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

/// A line about a choice or the state of things, and the way to Settings where that helps.
private struct ImportNoteView: View {
    let note: ImportDisplay.Note
    var isCentred = false
    let openSettings: () -> Void

    var body: some View {
        VStack(alignment: isCentred ? .center : .leading, spacing: AvaTheme.small) {
            StatusLine(text: note.text, tone: note.tone, symbol: note.symbol).font(AvaTheme.metadata)
            if note.leadsToSettings {
                Button("Open Settings", action: openSettings)
                    .contentButton(.quiet)
                    .font(.subheadline)
                    .modifier(BesideSymbolUnlessCentred(isCentred: isCentred))
            }
        }
    }
}

private struct BesideSymbolUnlessCentred: ViewModifier {
    let isCentred: Bool
    func body(content: Content) -> some View {
        if isCentred { content } else { content.besideRowSymbol() }
    }
}

/// How the import is going: one line, with a bar where there is something to measure.
private struct ImportStatusView: View {
    let status: ImportDisplay.Status

    var body: some View {
        Group {
            switch status.indicator {
            case .spinner:
                HStack(spacing: AvaTheme.gap) {
                    ProgressView().accessibilityHidden(true)
                    Text(verbatim: status.text).foregroundStyle(AvaTheme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            case .bar(let fraction):
                FractionProgress(title: status.text, fraction: fraction)
            case .waiting(let fraction):
                VStack(alignment: .leading, spacing: AvaTheme.small) {
                    StatusLine(text: status.text, symbol: "clock")
                    if let fraction { ProgressView(value: fraction).tint(AvaTheme.accent) }
                }
                .accessibilityElement(children: .combine)
            }
        }
        .font(AvaTheme.metadata)
        .accessibilityAddTraits(.updatesFrequently)
    }
}

/// The one filled button of the tab, and Cancel below it, which stays in its place.
private struct ImportActions: View {
    let model: ImportModel
    let display: ImportDisplay
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(spacing: AvaTheme.gap) {
            if !typeSize.isAccessibilitySize, let note = display.startNote {
                StatusLine(text: note.text, tone: note.tone, symbol: note.symbol).font(AvaTheme.metadata)
            }
            if let start = display.start {
                Button(start.title) { model.start() }
                    .contentButton(.primary, minSize: CGSize(width: AvaTheme.target, height: AvaTheme.controlHeight), maxWidth: .infinity)
                    .disabled(!start.isEnabled)
            }
            if let cancel = display.cancel {
                Button("Cancel") { model.cancel() }
                    .contentButton(.quietest, maxWidth: .infinity)
                    .disabled(cancel != .shown)
                    .opacity(cancel == .roomOnly ? 0 : 1)
                    .accessibilityHidden(cancel == .roomOnly)
            }
        }
        .frame(maxWidth: typeSize.isAccessibilitySize ? .infinity : ImportContent.buttonWidth)
        .frame(maxWidth: .infinity)
    }
}
