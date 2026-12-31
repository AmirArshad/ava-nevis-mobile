import AVCore
import SwiftUI

/// The Record tab.
///
/// The screen may switch off as usual: recording with a locked screen is the
/// normal case, and keeping it on would cost battery for nothing. So nothing here
/// touches `isIdleTimerDisabled`.
struct RecordScreen: View {
    @Environment(AppServices.self) private var services
    @Environment(AppPreferences.self) private var preferences
    /// The largest text needs the room of a large title.
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var ownModel: RecordModel?
    /// Starts asked for from outside the app. Absent in previews.
    @Environment(RecordingStartRequests.self) private var startRequests: RecordingStartRequests?

    private let system: RecordEnvironment
    private let sharedModel: RecordModel?

    /// - Parameter model: pass one that lives longer when the layout destroys this
    ///   view while a recording runs, as a split view's detail does. A tab does not.
    init(model: RecordModel? = nil, system: RecordEnvironment = .live) {
        sharedModel = model
        self.system = system
    }

    var body: some View {
        NavigationStack {
            Group {
                if let model = sharedModel ?? ownModel {
                    if let startRequests {
                        RecordContent(model: model)
                            .onRecordingStartRequest(startRequests) { audioOnly in
                                await model.startFromOutside(audioOnly: audioOnly)
                            }
                    } else {
                        RecordContent(model: model)
                    }
                } else {
                    AvaTheme.background.ignoresSafeArea()
                }
            }
            .background(AvaTheme.background)
            .brandedTitle("Record", inline: typeSize.isAccessibilitySize)
        }
        .onAppear {
            if sharedModel == nil, ownModel == nil {
                ownModel = RecordModel(services: services, preferences: preferences, system: system)
            }
        }
    }
}

private struct RecordContent: View {
    let model: RecordModel

    @Environment(NeedsAttentionModel.self) private var attention
    @Environment(AppPreferences.self) private var preferences
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.horizontalSizeClass) private var width
    @Environment(\.openRecording) private var openRecording
    /// Absent in previews that show no saved recording.
    @Environment(TextSetup.self) private var textSetup: TextSetup?
    @State private var setup: SavedSetup?
    @State private var isShowingRecovery = false
    /// The list of every language, and the recording it is about.
    @State private var isChoosingLanguage = false
    @State private var languageSession: CaptureSessionID?
    @State private var scroll = ScrollPosition(edge: .top)
    /// Of everything between the bars.
    @State private var height: CGFloat = 0
    /// Of the status and the notice above it.
    @State private var usedHeadHeight: CGFloat = 0

    var body: some View {
        let display = model.display
        let notice = noticeContent
        ScrollView {
            // Everything stands on the axis of the timer.
            VStack(spacing: isLarge ? AvaTheme.gap : AvaTheme.inset) {
                VStack(spacing: AvaTheme.gap) {
                    head(display, notice)
                    if isLarge { retry }
                    RecordingTimer(seconds: model.shownStatus.capturedDuration, expanded: width == .regular && !isLarge)
                }
                RecordTrace(model: model).frame(height: waveformHeight)
                RecordFacts(model: model, showsLanguage: isLanguageCrowded)
                if display.controls == .start { textOffer }
                // In the free room, where they move nothing. The largest text has the way to go
                // on above the timer.
                if display.waveform == .interrupted, !isLarge { retry }
                if display.controls == .start { idleChoices }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: AvaTheme.columnWidth)
            .padding(.horizontal, AvaTheme.inset)
            // A tall card grows into the room above before it moves the timer.
            .padding(.top, isLarge ? topSpace : max(AvaTheme.gap, topSpace - max(0, usedHeadHeight - headHeight)))
            .padding(.bottom, AvaTheme.gap)
            .frame(maxWidth: .infinity)
        }
        .scrollPosition($scroll)
        // A centred block can grow beyond the viewport when text is enlarged.
        // Keep the warning at its start in view after the change.
        .onChange(of: typeSize) { scroll.scrollTo(edge: .top) }
        .onChange(of: display.concern) { _, concern in
            if typeSize.isAccessibilitySize, concern != nil { scroll.scrollTo(edge: .top) }
        }
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .bottom) { controls }
        // With the controls, whose place depends on it.
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        .toolbar {
            // Always there, so that the bar stays still: dimmed while nothing can be chosen.
            ToolbarItem(placement: .primaryAction) {
                languageMenu.disabled(display.controls == .starting || display.controls == .finishing)
            }
            ToolbarItem(placement: .primaryAction) {
                tagMenu.disabled(display.controls == .starting || display.controls == .finishing)
            }
            ToolbarItem(placement: .primaryAction) {
                switch display.controls {
                case .start, .starting: options.disabled(display.controls == .starting)
                case .session, .finishing: RecordMoreMenu(model: model).disabled(display.controls == .finishing)
                }
            }
        }
        .background(AvaTheme.background)
        .recordSession(model)
        .savedSetup($setup, isCurrent: { !model.isBeginning && model.isShowing($0) }) { await model.chooseSavedLanguage($0, of: $1) }
        // A recording started from outside must not begin behind a sheet, and its own sheet
        // has to find the place free.
        .onChange(of: model.isBeginning) { _, isBeginning in
            if isBeginning { (setup, isChoosingLanguage, isShowingRecovery) = (nil, false, false) }
        }
        // Its download is followed also in a language that is not among the chosen ones.
        .task(id: savedRequest) {
            if let savedRequest { textSetup?.need([savedRequest]) }
        }
        // Not for the outcome of its transcription, which can change while the user reads.
        .onChange(of: noticeContent.map { [$0.title, $0.detail] }) { _, words in
            if words != nil { scroll.scrollTo(edge: .top) }
        }
        .alert(
            Text(verbatim: model.tagProblem?.title ?? ""),
            isPresented: Binding(get: { model.tagProblem != nil }, set: { if !$0 { model.dismissTagProblem() } }),
            presenting: model.tagProblem
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { problem in
            Text(verbatim: problem.detail)
        }
        .languageSheet(isPresented: $isChoosingLanguage, selection: model.languagePick?.language) { code in
            let session = languageSession
            Task { await model.chooseLanguage(.language(code), for: session) }
        }
        .sheet(isPresented: $isShowingRecovery, onDismiss: { Task { await model.recoveryClosed(unsaved: attention.unsaved.map(\.id)) } }) {
            RecoverySheet(model: RecoveryModel(attention: attention))
        }
    }

    private var noticeContent: RecordNoticeContent? {
        model.notice.map {
            RecordNoticeContent($0, text: savedText, device: model.device, canOpenHistory: openRecording != nil)
        }
    }

    private var savedRequest: TranscriptionRequest? {
        if case .saved(let saved) = model.notice { saved.request } else { nil }
    }

    /// Where the text of the saved recording stands now.
    private var savedText: TextState? {
        guard case .saved(let saved) = model.notice, let outcome = saved.transcription else { return nil }
        return textSetup?.state(after: outcome, of: saved.id, request: saved.request)
    }

    private func noticeView(_ content: RecordNoticeContent) -> some View {
        let id: RecordingID? = if case .saved(let saved) = model.notice { saved.id } else { nil }
        return NoticeView(
            content: content, recordingID: id, dismiss: { model.dismissNotice() },
            showRecovery: { isShowingRecovery = true },
            setUp: {
                guard let id else { return }
                setup = textSetup?.setup(tapping: savedText, of: id, request: savedRequest)
            }
        )
    }

    private var isLarge: Bool { typeSize.isAccessibilitySize }

    /// The room above the timer, the same in every state: for the status, and above it the
    /// notice of a saved recording or the sentence of a warning. The timer and all below it
    /// stay where they are when a recording starts, pauses or is saved.
    @ScaledMetric private var headHeight: CGFloat = 174
    /// The upper part of that room, in whose middle the row of a saved recording stands,
    /// however many lines it has.
    @ScaledMetric private var noticeRoom: CGFloat = 112
    /// What the page and its controls take on a phone without the trace.
    @ScaledMetric private var heightWithoutTrace: CGFloat = 532

    private static let tallestTrace: CGFloat = 168

    /// What the window has more than the page and its controls need. It depends on nothing
    /// else, so that everything has the same place in every state.
    private var freeHeight: CGFloat {
        isLarge ? 0 : max(0, height - heightWithoutTrace - (width == .regular ? 240 : Self.tallestTrace))
    }

    private var topSpace: CGFloat {
        isLarge ? AvaTheme.gap : max(AvaTheme.gap, freeHeight * (width == .regular ? 0.4 : 0.5))
    }

    /// In a tall wide window the controls stay near what they control. On a phone they are
    /// near the thumb, clearly above the tab bar.
    private var bottomSpace: CGFloat {
        AvaTheme.inset * 2 + (width == .regular ? freeHeight * 0.4 : 0)
    }

    /// The status, close to the timer, and above it what the last recording came to.
    private func head(_ display: RecordDisplay, _ notice: RecordNoticeContent?) -> some View {
        let status = RecordStatusBlock(line: display.line)
        return Group {
            if let notice, notice.place == .row, !isLarge {
                VStack(spacing: 0) {
                    noticeView(notice).frame(maxWidth: .infinity, minHeight: noticeRoom)
                    status.frame(minHeight: headHeight - noticeRoom, alignment: .bottom)
                }
            } else {
                VStack(spacing: AvaTheme.inset) {
                    if let notice { noticeView(notice) }
                    status
                }
                .frame(minHeight: isLarge ? nil : headHeight, alignment: .bottom)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { usedHeadHeight = $0 }
    }

    @ViewBuilder private var retry: some View {
        if model.shownStatus.phase == .interrupted {
            Button("Try to continue now", systemImage: "arrow.clockwise") {
                Task { await model.continueAfterInterruption() }
            }
            .contentButton(.secondary)
            .font(isLarge ? .subheadline : .body)
            .disabled(model.isChangingPause)
        }
    }

    private var waveformHeight: CGFloat {
        if isLarge { return width == .regular ? 120 : 72 }
        // A short phone gives up some of the trace before the page has to scroll.
        return width == .regular ? 200 : min(Self.tallestTrace, max(64, height - heightWithoutTrace))
    }

    /// A long name, or large text, would crowd the title: a globe stands for it in the bar,
    /// and the name stands under the storage.
    private var isLanguageCrowded: Bool { isLarge || LanguageNames.name(model.languagePick).count > 10 }

    private var languageLabel: String {
        model.tagSession == nil ? String(localized: "Next recording language") : String(localized: "Recording language")
    }

    private var languageMenu: some View {
        let pick = model.languagePick
        // The recording can end while the menu is open, and its choice is still about that one.
        let session = model.tagSession
        return Menu {
            LanguageChoices(selection: pick) { chosen in
                Task { await model.chooseLanguage(chosen, for: session) }
            } other: {
                languageSession = session
                isChoosingLanguage = true
            }
        } label: {
            if isLanguageCrowded {
                Label("Language", systemImage: "globe").labelStyle(.iconOnly)
            } else {
                Text(verbatim: LanguageNames.name(pick))
            }
        }
        .accessibilityLabel(languageLabel)
        .accessibilityValue(LanguageNames.name(pick))
    }

    /// Optional, and never asked for.
    private var tagMenu: some View {
        // The recording can end while the menu is open, and its choice is still about that one.
        let tag = model.tag
        let label = TagWording.label(tag)
        let shown = label == nil ? nil : tag
        let session = model.tagSession
        return Menu("Recording tag", systemImage: label == nil ? "tag" : "tag.fill") {
            RecordingTagPicker(selection: Binding {
                shown
            } set: { slug in
                // Choosing "No tag" again must not remove a tag this app does not know.
                guard slug != shown else { return }
                Task { await model.chooseTag(slug, for: session) }
            })
        }
        .accessibilityValue(label ?? String(localized: "No tag"))
    }

    /// What the next recording is made with. The sentence on the page says what is chosen.
    private var options: some View {
        @Bindable var preferences = preferences
        return Menu("Recording options", systemImage: "ellipsis") {
            Toggle("Record audio only", systemImage: "waveform", isOn: $preferences.recordAudioOnly)
        }
    }

    private var textOffer: some View {
        TextOfferSlot(
            request: preferences.request(for: model.languagePick),
            audioOnly: preferences.recordAudioOnly,
            // By the notice of the recording that was just saved.
            isSaidElsewhere: savedText.map { $0.needsPerson || $0.isDownload } == true,
            isInTheWay: model.isBeginning,
            // Here it is seen before Record is tapped, also on the first visit.
            liveActivities: model.showsLiveActivityOffer ? LiveActivityOffer() : nil
        )
    }

    /// Of centred lines, which are hard to read when long.
    private var textWidth: CGFloat? { isLarge ? nil : 320 }

    @ViewBuilder private var idleChoices: some View {
        // Below the facts, where it moves nothing above it when it goes.
        if model.showsBackupNote { BackupNote().frame(maxWidth: textWidth) }
        if !model.showsBackupNote || !model.plan.canMakeRoom {
            Text(model.plan.text(device: model.device))
                .font(.footnote)
                .foregroundStyle(AvaTheme.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: textWidth)
        }
        if case .language(let code)? = model.languagePick, preferences.table.isWeak(code), !preferences.recordAudioOnly {
            Text(verbatim: LanguageNames.weak)
                .font(.footnote)
                .foregroundStyle(AvaTheme.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: textWidth)
        }
        if !attention.unsaved.isEmpty {
            Button("Recordings to recover: \(attention.unsaved.count)", systemImage: "arrow.counterclockwise") {
                isShowingRecovery = true
            }
            .contentButton(.quiet)
            .font(.footnote)
        }
        // Below everything, where it moves nothing. Only a tap on it asks for the permission.
        if case .saved = model.notice, model.canAskForNotifications {
            Button("Notify me if a recording is interrupted", systemImage: "bell") {
                Task { await model.allowNotifications() }
            }
            .contentButton(.quiet)
            .font(.subheadline)
        }
    }

    private var controls: some View {
        RecordActions(model: model)
            .padding(.horizontal, AvaTheme.inset)
            .padding(.top, AvaTheme.gap)
            .padding(.bottom, bottomSpace)
            .frame(maxWidth: .infinity)
            .background(AvaTheme.background)
    }
}

struct SettingsButton: View {
    var minSize = RecordControls.soleSize
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button {
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        } label: {
            Label("Open AvaNevis settings", systemImage: "gearshape")
        }
        .contentButton(.primary, minSize: minSize)
        .accessibilityHint("Opens the AvaNevis page in Settings")
    }
}
