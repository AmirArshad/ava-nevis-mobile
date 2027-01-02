import AVCore
import SwiftUI

/// A scrolling column of cards with a readable width.
struct SetupPage<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AvaTheme.section) { content() }
                .frame(maxWidth: AvaTheme.columnWidth, alignment: .leading)
                .padding()
                .frame(maxWidth: .infinity)
        }
        .background(AvaTheme.background)
    }
}

// MARK: - Downloads

/// The cards for every state of a downloadable model.
struct DownloadSetup: View {
    @State private var model: ModelSetupModel
    /// The page around this follows the model already.
    private let isFollowed: Bool
    /// The model's name, where its own list of languages is longer than what was chosen.
    private let title: String?
    /// The languages it is for here. Empty: the chosen ones that use it.
    private let languages: [String]
    private let showsHeading: Bool
    /// `false`: the page above has said what it is for.
    private let showsPurpose: Bool
    private let consentStyle: ConsentCardStyle
    /// Called when the consent, with its button, comes up.
    private let onConsent: () -> Void
    /// Called when a download the user agreed to starts. Not when there turns out to
    /// be no room for it.
    private let onAgree: () -> Void
    @Environment(AppPreferences.self) private var preferences
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.recordingToLabel) private var recordingToLabel
    @State private var confirming: ModelSetupPresentation.Action?

    init(model: ModelSetupModel, isFollowed: Bool = false, title: String? = nil, languages: [String] = [], showsHeading: Bool = true,
         showsPurpose: Bool = true, consentStyle: ConsentCardStyle = .standard, onConsent: @escaping () -> Void = {},
         onAgree: @escaping () -> Void = {}) {
        _model = State(initialValue: model)
        self.isFollowed = isFollowed
        self.title = title
        self.languages = languages
        self.showsHeading = showsHeading
        self.showsPurpose = showsPurpose
        self.consentStyle = consentStyle
        self.onConsent = onConsent
        self.onAgree = onAgree
    }

    var body: some View {
        Group {
            if let presentation = model.presentation, model.hasLoaded {
                if presentation.row != nil || presentation.title != nil { stateCard(presentation) }
                if let notice = model.notice { StatusLine(text: notice) }
                if presentation.showsFacts { consentCard(presentation) }
                let maintenance = presentation.actions.filter(\.isMaintenance)
                let isUsable = model.state?.isUsable == true
                if isUsable || !maintenance.isEmpty {
                    VStack(alignment: .leading, spacing: AvaTheme.groupGap) {
                        if isUsable {
                            if model.findsSpeakers || model.writesSummaries { ChoiceUse(model: model) }
                        }
                        if let blocked = model.removal.blocked, maintenance.contains(where: { $0.isDestructive && $0 != .deletePartial }) {
                            Text(verbatim: blocked).font(.footnote).foregroundStyle(AvaTheme.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        buttons(maintenance.filter { $0 == .deletePartial || !$0.isDestructive || model.removal.blocked == nil })
                    }
                }
            } else {
                ProgressView("Checking what is installed").frame(maxWidth: .infinity)
            }
        }
        .task { if isFollowed { await model.reopen() } else { await model.observe() } }
        // What may be removed follows the choice.
        .onChange(of: preferences.speakerModel) { Task { await model.refresh() } }
        .onChange(of: preferences.summaryWriter) { Task { await model.refresh() } }
        .onChange(of: scenePhase) {
            // The user may have made room in the meantime.
            if scenePhase == .active { Task { await model.refresh() } }
        }
        .confirmationDialog(
            confirmation.title, isPresented: Binding { confirming != nil } set: { if !$0 { confirming = nil } },
            titleVisibility: .visible, presenting: confirming
        ) { action in
            Button(action.title, role: .destructive) { run(action) }
        } message: { _ in
            Text(confirmation.message)
        }
    }

    /// For the question before something is deleted.
    private var name: String {
        if model.findsSpeakers { return SpeakerModels.name(model.model) }
        if model.writesSummaries { return SummaryModels.name(.downloaded(model.model)) }
        return title ?? model.facts?.name ?? "Parakeet v3"
    }

    private var heading: String { model.heading(languages: languages) }

    /// Above the state on a step, which said before the consent what it is for and its limits.
    private var stepName: String {
        if model.findsSpeakers { return String(localized: "Speaker labels") }
        return model.writesSummaries ? String(localized: "Summaries") : name
    }

    private func stateCard(_ presentation: ModelSetupPresentation) -> some View {
        let purpose = showsPurpose ? [model.purpose(languages: languages), ModelChoices.about(model.model)].compactMap(\.self) : []
        return InfoCard(
            title: presentation.title ?? (showsHeading ? heading : showsPurpose ? "" : stepName),
            purpose: (presentation.title == nil ? purpose.joined(separator: "\n") : presentation.notes.first) ?? ""
        ) {
            if let row = presentation.row { ProgressRow(state: row, justFinished: model.justFinished) }
            if let problem = presentation.problem { StatusLine(text: problem, tone: .error) }
            ForEach(presentation.title == nil ? presentation.notes : Array(presentation.notes.dropFirst()), id: \.self) {
                Text($0).font(.footnote.monospacedDigit()).foregroundStyle(AvaTheme.secondary)
            }
            if presentation.showsMobileData, !presentation.showsFacts {
                MobileDataChoice(isOn: mobileData, bytes: model.facts?.downloadBytes)
            }
            ForEach(presentation.actions.filter { !$0.startsDownload && !$0.isMaintenance }, id: \.self) { action in
                Button(action.title) { tapped(action) }.contentButton(.secondary, maxWidth: .infinity)
            }
        }
    }

    private func buttons(_ actions: [ModelSetupPresentation.Action]) -> some View {
        ForEach(actions, id: \.self) { action in
            Button(action.title, role: action.isDestructive ? .destructive : nil) { tapped(action) }
                .contentButton(action.isDestructive ? .destructive : .secondary, maxWidth: .infinity)
        }
    }

    @ViewBuilder private func consentCard(_ presentation: ModelSetupPresentation) -> some View {
        if let facts = model.facts, let action = presentation.actions.first(where: \.startsDownload) {
            MeteredReader { isMetered in
                ConsentCard(
                    model: descriptor(facts), heading: heading, showsHeading: showsHeading, showsPurpose: showsPurpose,
                    style: consentStyle,
                    buttonTitle: model.button(for: action, isMetered: isMetered),
                    space: ConsentSpace(needed: model.details?.neededBytes, free: model.freeBytes),
                    mobileData: mobileData, block: DownloadBlock(model.gate),
                    checkAgain: { Task { await model.refresh() } }, download: { run(action) }
                ) {
                    // A limit of this model is never behind the fold.
                    if let about = ModelChoices.about(model.model) {
                        Text(about).font(.footnote).foregroundStyle(AvaTheme.secondary)
                    }
                }
            }
            .onAppear(perform: onConsent)
        } else {
            StatusLine(text: String(localized: "This download can’t start because its details are missing."), tone: .warning)
        }
    }

    private var mobileData: Binding<Bool> {
        Binding {
            preferences.allowCellularModelDownloads
        } set: { allowed in
            Task { await model.setMobileData(allowed) }
        }
    }

    private func descriptor(_ facts: ModelFacts) -> ModelDescriptor {
        ModelDescriptor(
            id: model.model, name: facts.name, purpose: model.purpose(languages: languages), kind: .pinnedDownload,
            downloadSize: facts.downloadBytes, source: facts.source,
            revision: facts.revision, license: facts.license, attribution: facts.attribution
        )
    }

    private var confirmation: (title: String, message: String) {
        if confirming == .deletePartial {
            return (
                String(localized: "Delete the partial download?"),
                String(localized: "Deletes the files downloaded so far. Recordings and transcripts stay.")
            )
        }
        return (String(localized: "Remove \(name)?"), model.removalMessage)
    }

    private func tapped(_ action: ModelSetupPresentation.Action) {
        switch action {
        case .remove, .deletePartial: confirming = action
        default: run(action)
        }
    }

    /// Not tied to the view: a download goes on when the user leaves the screen.
    private func run(_ action: ModelSetupPresentation.Action) {
        let model = model
        let onAgree = onAgree
        let recording = recordingToLabel
        Task { await model.perform(action, labelling: recording, willDownload: onAgree) }
    }
}

/// For an installed summary or speaker model: says whether it is the chosen one, and offers it.
private struct ChoiceUse: View {
    let model: ModelSetupModel
    @Environment(AppPreferences.self) private var preferences
    @Environment(AppServices.self) private var services
    @Environment(\.recordingToLabel) private var recordingToLabel

    var body: some View {
        if model.isChosen {
            MarkLine.inUse.font(AvaTheme.metadata)
        } else {
            Button(model.writesSummaries ? "Use for summaries" : "Use to find speakers") {
                if model.writesSummaries {
                    ModelChoices.choose(.downloaded(model.model), preferences)
                } else {
                    ModelChoices.useSpeakers(model.model, labelling: recordingToLabel, preferences, services.speakerService)
                }
            }
            .contentButton(.secondary, maxWidth: .infinity)
        }
    }
}

