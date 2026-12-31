import AVCore
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// The Import tab: choose a file, decide, and see how it goes, all in one place, so that a
/// visit to Settings comes back to the chosen file.
struct ImportScreen: View {
    @Environment(ImportModel.self) private var model
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        NavigationStack {
            ImportContent(model: model)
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
    @Environment(AppPreferences.self) private var preferences
    @Environment(WaitingFilesModel.self) private var waiting: WaitingFilesModel?
    @Environment(SettingsDependencies.self) private var settings: SettingsDependencies?
    @Environment(\.openRecording) private var openRecording
    @Environment(\.scenePhase) private var scenePhase
    /// Absent in previews that show no saved import.
    @Environment(TextSetup.self) private var textSetup: TextSetup?
    @State private var setup: SavedSetup?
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
        let notice = model.result.map {
            RecordNoticeContent($0, text: savedText, device: model.device, canOpenHistory: openRecording != nil)
        }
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
                            otherWaitingText: waitingDisplay?.otherWaitingText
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
        .savedSetup($setup, isCurrent: { model.isShowing($0) && model.display.showsSources }) { await model.chooseSavedLanguage($0, of: $1) }
        // Its download is followed also in a language that is not among the chosen ones.
        .task(id: savedRequest) {
            if let savedRequest { textSetup?.need([savedRequest]) }
        }
        .onAppear {
            model.isOnScreen = true
            // Another tab can have asked meanwhile.
            Task { canAskForNotifications = await RecordEnvironment.live.canAskForNotifications() }
        }
        .onDisappear { model.isOnScreen = false }
        .task(id: model.choice.request) { await model.replan() }
        // Again when the person is back: they may have been asked elsewhere.
        .task(id: scenePhase) {
            canAskForNotifications = await RecordEnvironment.live.canAskForNotifications()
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

    private var savedRequest: TranscriptionRequest? {
        if case .saved(let saved) = model.result { saved.request } else { nil }
    }

    /// Where the text of the saved import stands now.
    private var savedText: TextState? {
        guard case .saved(let saved) = model.result, let outcome = saved.transcription else { return nil }
        return textSetup?.state(after: outcome, of: saved.recording.recordingID, request: saved.request)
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
                ImportNoteView(note: note, isCentred: true).padding(.bottom, AvaTheme.inset)
            }
            VStack(spacing: AvaTheme.groupGap) {
                sourceButton("Choose from Files", "Audio or video", symbol: "folder") { isChoosingFile = true }
                sourceButton("Choose from Photos", "Video", symbol: "photo.on.rectangle") { isChoosingVideo = true }
            }
            .disabled(!display.canChoose)
            Text(ImportWording.original)
                .font(.footnote)
                .foregroundStyle(AvaTheme.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                // Breaks between words that belong together at the usual sizes.
                .frame(maxWidth: isLarge ? nil : 280)
                .padding(.top, AvaTheme.inset)
            TextOfferSlot(
                request: preferences.request(for: nil),
                // By the notice of the import that was just saved.
                isSaidElsewhere: savedText.map { $0.needsPerson || $0.isDownload } == true
            )
            .padding(.top, AvaTheme.gap)
            // Where it moves nothing above it. Only a tap on it asks for the permission.
            if canAskForNotifications {
                Button("Notify me when a shared file is ready", systemImage: "bell") {
                    Task {
                        _ = await RecordEnvironment.live.requestNotifications()
                        canAskForNotifications = await RecordEnvironment.live.canAskForNotifications()
                    }
                }
                .contentButton(.quiet)
                .font(.subheadline)
            }
            if model.showsBackupNote {
                BackupNote().frame(maxWidth: isLarge ? nil : 280).padding(.top, AvaTheme.gap)
            }
            if !isLarge, let note = display.idleNote {
                ImportNoteView(note: note, isCentred: true).padding(.top, AvaTheme.section)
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

    static let buttonWidth = NoticeView.rowWidth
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
        return NoticeView(content: content, recordingID: id, dismiss: { model.dismissResult() }, setUp: {
            guard let id else { return }
            setup = textSetup?.setup(tapping: savedText, of: id, request: savedRequest)
        })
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
    @Environment(AppPreferences.self) private var preferences
    @Environment(\.dynamicTypeSize) private var typeSize

    /// The largest text has the reason why the import cannot start before everything else:
    /// where it belongs, it would be far below the edge.
    private var isLarge: Bool { typeSize.isAccessibilitySize }

    var body: some View {
        VStack(alignment: .leading, spacing: AvaTheme.section) {
            if isLarge {
                ForEach([display.startNote, display.spaceNote].compactMap(\.self), id: \.text) {
                    ImportNoteView(note: $0)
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
                if !isLarge, let note = display.spaceNote { ImportNoteView(note: note) }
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

    private func note(_ text: String) -> some View {
        Text(verbatim: text)
            .font(AvaTheme.metadata)
            .foregroundStyle(AvaTheme.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, AvaTheme.groupGap)
    }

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
            // Audio only keeps the language for later.
            LanguageRow(
                selection: choice.pick,
                label: String(localized: "Language for \(model.state.name ?? "")")
            ) { choice.choose($0) }
            Hairline()
            if choice.audioOnly {
                note(ImportWording.noTranscript)
            } else {
                if let language = choice.pick?.language, preferences.table.isWeak(language) {
                    note(LanguageNames.weak)
                }
                if let note = display.languageNote {
                    ImportNoteView(note: note).padding(.top, AvaTheme.groupGap)
                }
            }
            if model.showsBackupNote { BackupNote().frame(maxWidth: .infinity).padding(.top, AvaTheme.gap) }
            // For the language chosen here. Without a transcript there is nothing to set up.
            TextOfferSlot(request: choice.request, audioOnly: choice.audioOnly)
                .padding(.top, AvaTheme.gap)
        }
    }
}

/// A line about a choice or the state of things.
private struct ImportNoteView: View {
    let note: ImportDisplay.Note
    var isCentred = false

    var body: some View {
        StatusLine(text: note.text, tone: note.tone, symbol: note.symbol).font(AvaTheme.metadata)
            .frame(maxWidth: .infinity, alignment: isCentred ? .center : .leading)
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
