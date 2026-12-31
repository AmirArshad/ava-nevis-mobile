#if DEBUG
import AVCore
import AVModels
import Foundation

/// Summaries for looking at every state of their page. All of it is made up.
actor SummaryFixture: SummaryLibrary, SummaryService {
    enum State: String, CaseIterable {
        /// `summary` alone: one made here, with a part left out.
        case summary
        case summaryoffer, summaryineligible, summaryoff, summarygetting, summarypersian, summarylittle
        case summarypreparing, summaryrunning, summarybusy, summaryrecording, summarypaused, summarysaving, summaryfailed
        case summaryold, summarydesktop, summaryboth, summaryunread, summaryfa
        case summarydelete, summarybeside, summaryagain
        /// Formats: none yet and a tag, a tag to open "Summarise as…" on, a meeting's five parts, a tag
        /// that changed since, the question then, and a Persian meeting.
        case summarytagged, summarymenu, summarymeeting, summaryretagged, summaryretaggedagain, summaryfameeting
        /// Apple's model declined: one or two downloaded models ready.
        case summaryrefused, summaryrefusedtwo
        /// A downloaded model is chosen: ready, gone, or gone while its job waits for it.
        case summarydownloaded, summarymissing, summarysetup
        /// Apple's model in a format it often gets wrong, with a downloaded model ready: before and after.
        /// Without one, before: `summarymenu`.
        case summaryweak, summaryweakmade
        /// Apple's model cannot be used here, and a downloaded one is installed.
        case summaryinstalled

        var ready: [ModelID] {
            switch self {
            case .summaryrefused, .summarydownloaded, .summaryweak, .summaryweakmade: [ModelCatalogue.summaryGemma]
            case .summaryinstalled: [ModelCatalogue.summaryBonsai]
            case .summaryrefusedtwo: ModelCatalogue.summaryModels
            default: []
            }
        }
        /// Shown on the Persian recording.
        var isPersian: Bool { self == .summaryfa || self == .summaryfameeting }
        /// The recording's.
        var tag: String? {
            switch self {
            case .summarytagged, .summaryretagged, .summaryretaggedagain: "interview"
            case .summarymenu, .summaryweak, .summaryweakmade: "lecture"
            case .summarymeeting, .summaryfameeting: "meeting"
            default: nil
            }
        }
        var writer: SummaryWriter {
            [.summarydownloaded, .summarymissing, .summarysetup].contains(self) ? .downloaded(ModelCatalogue.summaryGemma) : .apple
        }
    }

    private let state: State
    private var kept: [RecordingSummary]
    private var job: SummaryJobState?
    private var listeners: [AsyncStream<SummaryJobUpdate>.Continuation] = []
    private let device: SummaryDevice

    init(_ state: State, deviceModel: String, deviceName: String) {
        self.state = state
        device = SummaryDevice(model: deviceModel, name: deviceName, osVersion: "27.3", appVersion: "0.1.0")
        let own = RecordingSummary(
            id: SummaryID("own"), text: Self.garden, model: "Apple on-device model", device: device, madeAt: .now.addingTimeInterval(-600),
            isOutdated: state == .summaryold, missing: state == .summary ? [SummaryRange(start: 26, end: 33), SummaryRange(start: 52, end: 61)] : [],
            languageIsUnsure: false, format: .other, writer: .apple
        )
        var minutes = own
        minutes.text = Self.fullMeeting
        minutes.format = .meeting
        var desktop = RecordingSummary(
            id: SummaryID("desktop"), text: Self.meeting, model: "Gemma 4 E4B", device: nil, madeAt: .now.addingTimeInterval(-86_400),
            isOutdated: false, missing: [], languageIsUnsure: false, format: .meeting
        )
        switch state {
        case .summary, .summaryold, .summarydelete, .summaryagain, .summaryfailed: kept = [own]
        case .summarymeeting, .summaryretagged, .summaryretaggedagain: kept = [minutes]
        case .summaryweakmade:
            var lecture = own
            lecture.format = .lecture
            kept = [lecture]
        case .summaryfameeting:
            minutes.text = Self.persianMeeting
            kept = [minutes]
        case .summarydesktop, .summarybeside: kept = [desktop]
        case .summaryboth: kept = [own, desktop]
        case .summaryunread:
            desktop.text = nil
            kept = [desktop]
        case .summaryfa:
            desktop.text = Self.persian
            desktop.format = .other
            kept = [desktop]
        default: kept = []
        }
        job = switch state {
        case .summarypreparing: .preparing
        case .summaryrunning: .running(piece: 3, of: 9)
        case .summarybusy: .waiting(.deviceBusy)
        case .summaryrecording: .waiting(.recording)
        case .summarysetup: .waiting(.needsSetup)
        case .summarypaused: .waiting(.appNotActive)
        case .summarysaving: .saving
        case .summaryfailed, .summaryrefused, .summaryrefusedtwo: .failed(.refused)
        default: nil
        }
    }

    nonisolated func question(for summary: RecordingSummary?) -> RecordingSummaryModel.Question? {
        switch state {
        case .summarydelete: summary.map { .delete($0) }
        case .summarybeside: .makeBeside
        case .summaryagain: .makeAgain
        case .summaryretaggedagain: .makeInFormat(.interview, replacing: .meeting)
        default: nil
        }
    }

    func summaries(for id: RecordingID) -> [RecordingSummary] { kept }
    func summarySource(for id: RecordingID) -> SummarySource? { nil }
    func saveSummary(_ summary: FinishedSummary, for id: RecordingID, replacing replaced: SummaryID?) {}
    func summaryIsSaved(by job: WorkJobID, for id: RecordingID) -> Bool { false }
    func deleteSummary(_ summary: SummaryID, for id: RecordingID) { kept.removeAll { $0.id == summary } }
    func exportSummary(_ summary: SummaryID, for id: RecordingID) throws -> URL {
        let file = FileManager.default.temporaryDirectory.appending(path: "Garden interview summary.md")
        try Data("# Garden interview".utf8).write(to: file)
        return file
    }
    func plainSummary(_ summary: SummaryID, for id: RecordingID) -> String { "Garden interview" }

    func availability(for id: RecordingID, with writer: SummaryWriter) -> SummaryAvailability {
        // What Apple's model cannot do says nothing about a downloaded one.
        if let model = writer.downloadedModel, state.writer == .apple, state != .summarylittle {
            return state.ready.contains(model) ? .ready : .needsSetup
        }
        return switch state {
        case .summaryineligible, .summaryinstalled: .deviceNotEligible
        case .summaryoff: .turnedOff
        case .summarygetting: .notReady
        case .summarypersian, .summaryfa: .unsupportedLanguage("fa")
        case .summarylittle: .tooLittleSpeech
        case .summarymissing, .summarysetup: .needsSetup
        default: .ready
        }
    }
    func start(_ id: RecordingID, _ request: SummaryRequest) { set(.running(piece: 1, of: 4), id) }
    func request(for id: RecordingID) -> SummaryRequest? { nil }
    func cancel(_ id: RecordingID) { set(nil, id) }
    func jobState(for id: RecordingID) -> SummaryJobState? { job }
    func jobStates() -> [RecordingID: SummaryJobState] { job.map { [RecordingID("job"): $0] } ?? [:] }
    func jobUpdates() -> AsyncStream<SummaryJobUpdate> {
        let (stream, continuation) = AsyncStream.makeStream(of: SummaryJobUpdate.self)
        listeners.append(continuation)
        return stream
    }
    private func set(_ state: SummaryJobState?, _ id: RecordingID) {
        job = state
        listeners.forEach { $0.yield(SummaryJobUpdate(recordingID: id, state: state)) }
    }

    private static let garden = SummaryText(
        overview: "A conversation about the garden’s first years. The pears were planted in March and covered the wall by May. The quince took nine years to fruit, and the hedge was gone by the second winter.",
        sections: [
            SummarySection(key: SummarySection.keyPoints, items: [
                SummaryItem(title: "Pears along the wall", text: "The pears were planted in March and in flower by May.", times: [9]),
                SummaryItem(title: "The quince", text: "It took nine years to fruit, and it is what they would plant again.", times: [33]),
                SummaryItem(title: "A mistake", text: "The hedge kept the wind from passing through.", times: [52]),
            ]),
            SummarySection(key: SummarySection.outcomes, items: [SummaryItem(text: "Leave the wind a way through.", times: [52])]),
            SummarySection(key: SummarySection.nextSteps, items: [
                SummaryItem(text: "Bring photos of the wall in flower.", owner: "Sara", due: "Wednesday", times: [18]),
                SummaryItem(text: "Order a second quince.", owner: "Robin", times: [41]),
            ]),
            SummarySection(key: SummarySection.openQuestions, items: [SummaryItem(text: "What will stand where the hedge was?", times: [41])]),
        ]
    )

    /// With the desktop's lists for a meeting.
    private static let meeting = SummaryText(
        overview: "The group settled the date of the open garden and who brings what.",
        sections: [
            SummarySection(key: "topics", items: [SummaryItem(title: "Open garden", text: "It is on the first Sunday in June.", times: [9, 33])]),
            SummarySection(key: "decisions", items: [SummaryItem(text: "No entrance fee.", note: "The box for donations stays.", times: [26])]),
            SummarySection(key: "action_items", items: [SummaryItem(text: "Print the signs.", owner: "Robin", due: "Friday")]),
        ]
    )

    private static let fullMeeting = SummaryText(
        overview: meeting.overview,
        sections: meeting.sections + [
            SummarySection(key: "risks", items: [SummaryItem(text: "Rain would move it indoors.")]),
            SummarySection(key: SummarySection.openQuestions, items: [SummaryItem(text: "Who brings the chairs?", times: [41])]),
        ]
    )

    private static let persianMeeting = SummaryText(
        overview: "درباره‌ی زمان جلسه‌ی بعد و نسخه‌ی iPhone صحبت شد.",
        sections: [
            SummarySection(key: "topics", items: [SummaryItem(title: "زمان‌بندی", text: "جلسه‌ی بعد ساعت ۱۰ است.", times: [0])]),
            SummarySection(key: "decisions", items: [SummaryItem(text: "نسخه‌ی iPhone اول منتشر می‌شود.", times: [7])]),
            SummarySection(key: "action_items", items: [SummaryItem(text: "بودجه را بفرستید.", owner: "سارا", due: "دوشنبه", times: [22])]),
        ]
    )

    private static let persian = SummaryText(
        overview: "درباره‌ی زمان جلسه‌ی بعد و نسخه‌ی iPhone صحبت شد. بودجه هنوز روشن نیست.",
        sections: [
            SummarySection(key: SummarySection.keyPoints, items: [
                SummaryItem(title: "زمان‌بندی", text: "جلسه‌ی بعد ساعت ۱۰ است.", times: [0]), SummaryItem(title: "Notes", text: "فایل Notes در پوشه‌ی مشترک است.", times: [7]),
            ]),
            SummarySection(key: SummarySection.nextSteps, items: [SummaryItem(text: "بودجه را بفرستید.", owner: "سارا", due: "دوشنبه", times: [22])]),
        ]
    )
}
#endif
