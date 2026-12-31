import AVCore
import AVModels
import FoundationModels
import SwiftUI

/// What the page about summaries offers. Pure.
struct SetupSummaries: Equatable {
    /// The button at the bottom.
    enum Main: Equatable {
        case chooseLanguage, done, useApple, use(ModelID)
        /// The card of the selected download has it, or nothing is selected.
        case none
    }

    /// Nobody knows yet what could be offered.
    var needsLanguage = false
    /// Makes summaries now, in this language.
    var current: SummaryWriter?
    /// The system's model works here, and another one is chosen.
    var offersApple = false
    /// Why the system's model, which is chosen, makes none.
    var notice: AppleModelNotice?
    /// Agreed to and on its way.
    var arriving: ModelID?
    /// The download that fits the language best. Nothing is said about it while a choice works.
    var suggestion: ModelID?
    /// Why none is offered.
    var explanation: String?

    /// - Parameters:
    ///   - apple: for this language, on this device.
    ///   - states: of the downloadable models, as far as they are known.
    @MainActor init(
        language: String?, writer: SummaryWriter, wanted: ModelID?, apple: SummaryAvailability,
        fit: SummaryModelFit, states: [ModelID: ModelSetupState]
    ) {
        guard let language else {
            needsLanguage = true
            return
        }
        func isUsable(_ model: ModelID) -> Bool { fit == .fits && states[model]?.isUsable == true }
        arriving = [wanted, writer.downloadedModel].compactMap(\.self).first { states[$0]?.isArriving == true }
        let works = writer.downloadedModel.map(isUsable) ?? (apple == .ready)
        if works { current = writer }
        guard !works, arriving == nil else { return }
        offersApple = apple == .ready
        if !offersApple { notice = AppleModelNotice(apple) }
        if fit == .fits { suggestion = SummaryModels.ordered(for: language).first } else { explanation = SummaryModels.explanation(fit) }
    }

    /// - Parameter selected: the download the person tapped.
    func main(selected: ModelID?, states: [ModelID: ModelSetupState]) -> Main {
        if needsLanguage { return .chooseLanguage }
        if current != nil || arriving != nil { return .done }
        if let selected, selected == suggestion { return states[selected]?.isUsable == true ? .use(selected) : .none }
        if offersApple { return .useApple }
        return suggestion == nil ? .done : .none
    }
}

/// What the device says about its own summary model and its memory. Replaced in previews.
struct SummaryProbe: Sendable {
    var fit = SummaryModelFit.thisDevice
    /// `nil`: the app's own question to the system.
    var apple: (@Sendable () async -> SummaryAvailability)?

    /// Whether the system's model works for `language`.
    @MainActor func readApple(for language: String?, service: any SummaryService) async -> SummaryAvailability {
        if let apple { return await apple() }
        if let problem = await SummaryModels.appleProblem(service) { return problem }
        guard let language, !SystemLanguageModel.default.supportsLocale(Locale(identifier: language)) else { return .ready }
        return .unsupportedLanguage(language)
    }
}

extension EnvironmentValues {
    @Entry var summaryProbe = SummaryProbe()
}

struct SummariesStep: View {
    @Environment(AppPreferences.self) private var preferences
    @Environment(AppServices.self) private var services
    @Environment(SettingsDependencies.self) private var dependencies

    var body: some View {
        SummariesPage(rows: ModelCatalogue.summaryModels.map {
            ModelSetupModel(model: $0, services: services, dependencies: dependencies, preferences: preferences)
        })
    }
}

private struct SummariesPage: View {
    @State var rows: [ModelSetupModel]
    @State private var apple: SummaryAvailability?
    @State private var selected: ModelID?
    @State private var isChoosingLanguage = false
    @State private var showsOthers = false
    /// Counts the taps on "Check again".
    @State private var checks = 0
    @Environment(SetupFlow.self) private var flow: SetupFlow?
    @Environment(AppPreferences.self) private var preferences
    @Environment(AppServices.self) private var services
    @Environment(SettingsDependencies.self) private var dependencies
    @Environment(\.summaryProbe) private var probe
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss

    private struct Question: Equatable {
        var isActive: Bool
        var language: String?
        var checks: Int
    }

    private var device: String { SettingsDependencies.deviceName }
    private var advance: SetupAdvance { SetupAdvance(flow: flow, dismiss: dismiss) }
    private var states: [ModelID: ModelSetupState] {
        Dictionary(uniqueKeysWithValues: rows.compactMap { row in row.state.map { (row.model, $0) } })
    }

    private var content: SetupSummaries? {
        apple.map {
            SetupSummaries(
                language: preferences.languages.usual, writer: preferences.summaryWriter, wanted: preferences.wantedSummaryModel,
                apple: $0, fit: probe.fit, states: states
            )
        }
    }

    var body: some View {
        let content = content
        SetupFrame(.summaries, title: String(localized: "Summaries"), isOptional: true, action: content.flatMap(action)) {
            VStack(alignment: .leading, spacing: AvaTheme.gap) {
                Text("Make a summary on this \(device) whenever you choose.").foregroundStyle(AvaTheme.secondary)
                if flow != nil {
                    TransferRow(SetupTransfers.items(preferences, on: .summaries))
                    if let id = preferences.tryOutRecording { TryOutLinkRow(id: id).id(id) }
                }
            }
            if let content { choices(content) } else { ProgressView("Checking what is installed").frame(maxWidth: .infinity) }
        }
        .languageSheet(isPresented: $isChoosingLanguage, selection: preferences.languages.usual) {
            SetupLanguages.save($0, in: preferences)
        }
        .sheet(isPresented: $showsOthers) {
            NavigationStack {
                SummaryModelScreen(fit: probe.fit, readApple: othersApple)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showsOthers = false } } }
            }
        }
        .task {
            await withTaskGroup(of: Void.self) { group in
                for row in rows { group.addTask { await row.observe(forRow: true) } }
            }
        }
        // Again after a visit to the Settings app.
        .task(id: Question(isActive: scenePhase == .active, language: preferences.languages.usual, checks: checks)) {
            let found = await probe.readApple(for: preferences.languages.usual, service: services.summaryService)
            if !Task.isCancelled { apple = found }
        }
    }

    @ViewBuilder private func choices(_ content: SetupSummaries) -> some View {
        if let writer = content.current {
            SetupCard {
                ModelRow(name: SummaryModels.name(writer), detail: writer == .apple ? String(localized: "On device") : nil) {
                    MarkLine.inUse.font(AvaTheme.metadata)
                }
            }
        }
        if content.offersApple {
            SetupCard {
                ModelRow(name: SummaryModels.name(.apple), detail: SummaryModels.lead(.apple)) {
                    MarkLine.onDevice(spoken: String(localized: "On device")).font(AvaTheme.metadata)
                }
            }
        }
        if let notice = content.notice {
            VStack(alignment: .leading, spacing: AvaTheme.gap) {
                StatusLine(text: notice.reason, tone: .warning)
                if let directions = notice.directions {
                    Text(directions).foregroundStyle(AvaTheme.secondary).fixedSize(horizontal: false, vertical: true).besideRowSymbol()
                }
                if notice.canCheckAgain { Button("Check again") { checks += 1 }.contentButton(.secondary) }
            }
        }
        if let model = content.arriving { setup(model) }
        if let model = content.suggestion {
            let row = rows.first { $0.model == model }
            let isHere = row?.state?.isUsable == true
            SetupCard {
                SetupChoice(
                    title: SummaryModels.lead(.downloaded(model)), detail: SummaryModels.name(.downloaded(model)),
                    isSelected: selected == model
                ) { selected = model } mark: {
                    if isHere { MarkLine.onDevice(spoken: String(localized: "Installed on this \(device), not in use")) }
                }
            }
            if selected == model, !isHere { setup(model) }
        }
        if let explanation = content.explanation { Text(verbatim: explanation).foregroundStyle(AvaTheme.secondary) }
        // Where nothing fits, there are none.
        if !content.needsLanguage, probe.fit == .fits {
            Button("Other options") { showsOthers = true }.contentButton(.quiet)
        }
    }

    /// The consent, and then its progress. It stays: "Done" is there at once.
    private func setup(_ model: ModelID) -> some View {
        DownloadSetup(model: ModelSetupModel(model: model, services: services, dependencies: dependencies, preferences: preferences))
            .id(model)
    }

    /// Without the language, which its list knows nothing about.
    private var othersApple: (@Sendable () async -> SummaryAvailability?)? {
        guard let apple = probe.apple else { return nil }
        return {
            let found = await apple()
            return found == .ready ? nil : found
        }
    }

    private func action(_ content: SetupSummaries) -> SetupAction? {
        switch content.main(selected: selected, states: states) {
        case .none: nil
        case .done: advance.action(from: .summaries)
        case .chooseLanguage: SetupAction(title: String(localized: "Choose language")) { isChoosingLanguage = true }
        case .useApple:
            SetupAction(title: String(localized: "Use Apple Intelligence")) {
                ModelChoices.choose(.apple, preferences)
                advance(from: .summaries)
            }
        case .use(let model):
            SetupAction(title: String(localized: "Use for summaries")) {
                ModelChoices.choose(.downloaded(model), preferences)
                advance(from: .summaries)
            }
        }
    }
}
