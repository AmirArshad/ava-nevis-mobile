import AVCore
import AVTranscription
import SwiftUI

/// One fact on the details sheet.
struct DetailFact: Hashable, Identifiable {
    let label: String
    let value: String
    var id: String { label }

    /// Nothing for a fact that was not stored: a row that says "Not recorded" helps nobody.
    init?(_ label: String, _ value: String?) {
        guard let value, !value.isEmpty, value != "unknown" else { return nil }
        self.label = label
        self.value = value
    }
}

/// What is known about a transcript, its speakers and the summary on screen, in words for
/// people. What only helps to find a fault is in `technical`.
@MainActor enum DetailFacts {
    static func transcript(_ run: EngineRun, language: LanguagePick?, thisModel: String, locale: Locale = .current) -> [DetailFact] {
        [
            DetailFact(String(localized: "Transcribed with"), run.engineLabel),
            DetailFact(String(localized: "Language"), language.map { LanguageNames.name($0) }),
            DetailFact(String(localized: "Made on"), device(run.deviceModel, thisModel: thisModel)),
            DetailFact(String(localized: "Date"), date(run.completedAt, locale)),
        ].compactMap(\.self)
    }

    static func speakers(_ result: RecordingSpeakers.Result, locale: Locale = .current) -> [DetailFact] {
        [
            DetailFact(String(localized: "Result"), SpeakerWording.found(result.speakerCount)),
            DetailFact(String(localized: "Found with"), SpeakerEngineName.label(result.model)),
            DetailFact(String(localized: "Made on"), SpeakerEngineName.isOwn(result.model) ? nil : String(localized: "Your computer")),
            DetailFact(String(localized: "Date"), result.completedAt.map { date($0, locale) }),
        ].compactMap(\.self)
    }

    static func summary(_ summary: RecordingSummary, thisModel: String, locale: Locale = .current) -> [DetailFact] {
        [
            DetailFact(String(localized: "Summarised with"), summary.model),
            DetailFact(String(localized: "Format"), summary.format.map(SummaryWording.formatName)),
            DetailFact(String(localized: "Made on"), summary.device.map { device($0.model, thisModel: thisModel) ?? $0.name } ?? String(localized: "Your computer")),
            DetailFact(String(localized: "Date"), summary.madeAt.map { date($0, locale) }),
        ].compactMap(\.self)
    }

    static func technical(_ run: EngineRun) -> [DetailFact] {
        [
            DetailFact(String(localized: "Model"), run.model),
            DetailFact(String(localized: "Revision"), run.modelRevision),
            DetailFact(String(localized: "Processor"), processor(run)),
            DetailFact(String(localized: "Device"), run.deviceModel),
            DetailFact(String(localized: "System"), run.osVersion),
            DetailFact(String(localized: "App version"), run.appVersion),
        ].compactMap(\.self)
    }

    /// What was asked for is never shown as what ran: the system may not have said.
    private static func processor(_ run: EngineRun) -> String? {
        if let used = compute(run.actualCompute) { return used }
        return compute(run.requestedCompute).map { String(localized: "\($0) requested. The system did not report which one ran.") }
    }

    private static func compute(_ value: String?) -> String? {
        switch value {
        case nil, "": nil
        case "all": String(localized: "Any available")
        case "cpuOnly": String(localized: "Main processor")
        case "cpuAndNeuralEngine": String(localized: "Main processor and Neural Engine")
        case "cpuAndGPU": String(localized: "Main processor and graphics")
        case .some(let other): other
        }
    }

    /// `nil` for a transcript that does not say it, as the desktop's.
    private static func device(_ model: String, thisModel: String) -> String? {
        if model.isEmpty { return nil }
        if model == thisModel { return String(localized: "This \(HistoryText.device)") }
        let kind = ["iPhone", "iPad"].first { model.hasPrefix($0) }
        return kind.map { String(localized: "Another \($0)") } ?? model
    }

    private static func date(_ date: Date, _ locale: Locale) -> String {
        date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale))
    }
}

/// What made the transcript, the speakers and the summary of a recording.
struct DetailsSheet: View {
    let run: EngineRun
    /// When somebody looked for speakers.
    var speakers: RecordingSpeakers.Result?
    var language: LanguagePick?
    var summary: RecordingSummary?
    /// Opened from the Summary side of the page.
    var summaryFirst = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.dismiss) private var dismiss
    #if DEBUG
    /// `-DetailsOpen YES`, to look at them.
    @State private var showsTechnical = UserDefaults.standard.bool(forKey: "DetailsOpen")
    private let startsTall = UserDefaults.standard.bool(forKey: "DetailsOpen")
    #else
    @State private var showsTechnical = false
    private let startsTall = false
    #endif
    private let thisModel = RunEnvironment.current().deviceModel

    var body: some View {
        NavigationStack {
            Form {
                if summaryFirst { summarySection }
                section("Transcript", DetailFacts.transcript(run, language: language, thisModel: thisModel))
                if let speakers { section("Speakers", DetailFacts.speakers(speakers)) }
                if !summaryFirst { summarySection }
                let technical = DetailFacts.technical(run)
                if !technical.isEmpty {
                    Section {
                        DisclosureGroup("Technical details", isExpanded: $showsTechnical) {
                            ForEach(technical) { DetailFactRow(fact: $0) }
                        }
                        .tint(AvaTheme.accent)
                        .foregroundStyle(AvaTheme.ink)
                    }
                    .listRowBackground(AvaTheme.surface)
                }
            }
            .settingsForm()
            .navigationTitle("Details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents(typeSize.isAccessibilitySize || startsTall ? [.large] : [.medium, .large])
    }

    @ViewBuilder private var summarySection: some View {
        if let summary { section("Summary", DetailFacts.summary(summary, thisModel: thisModel)) }
    }

    private func section(_ title: LocalizedStringKey, _ facts: [DetailFact]) -> some View {
        Section {
            ForEach(facts) { DetailFactRow(fact: $0) }
        } header: { Text(title).foregroundStyle(AvaTheme.secondary) }
            .listRowBackground(AvaTheme.surface)
    }
}

/// The name in one column, the value in another, on every row: the length of a value never
/// moves it. A long value wraps inside its column.
private struct DetailFactRow: View {
    let fact: DetailFact
    @Environment(\.dynamicTypeSize) private var typeSize
    /// Room for the longest name, "Summarised with", on one line.
    @ScaledMetric(relativeTo: .subheadline) private var nameWidth: CGFloat = 124

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: AvaTheme.small))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: AvaTheme.groupGap))
        layout {
            Text(verbatim: fact.label)
                .foregroundStyle(AvaTheme.secondary)
                .frame(width: typeSize.isAccessibilitySize ? nil : nameWidth, alignment: .leading)
            Text(verbatim: fact.value)
                .foregroundStyle(AvaTheme.ink)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.subheadline)
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }
}
