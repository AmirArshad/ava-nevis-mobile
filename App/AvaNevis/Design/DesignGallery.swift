#if DEBUG
import AVCore
import SwiftUI

/// Launch with -DesignGallery or -DesignGallery <page raw value>.
struct DesignGallery: View {
    enum Page: String, CaseIterable, Identifiable {
        case idle, recording, paused, interrupted, noAudio, history, empty, transcript, settings
        case backup, models, reminder, controls, statuses, downloads, typography
        var id: String { rawValue }
        var title: String {
            switch self {
            case .noAudio: "No audio arriving"
            case .history: "Library"
            case .empty: "Empty library"
            case .reminder: "Recording reminder"
            case .models: "Model choices"
            default: rawValue.capitalized
            }
        }
    }

    @State private var selection: Page?

    var body: some View {
        if let page = UserDefaults.standard.string(forKey: "DesignGallery").flatMap(Page.init) {
            Blueprint(page: page)
        } else {
            NavigationStack {
                List {
                    Section("Screens") { links(Page.allCases.prefix(9)) }
                    Section("First launch") { links(Page.allCases[9...11]) }
                    Section("Components") { links(Page.allCases.suffix(4)) }
                }
                .navigationTitle("Design gallery")
                .fullScreenCover(item: $selection) { page in
                    Blueprint(page: page)
                        .overlay(alignment: .bottomTrailing) {
                            Button("Close", systemImage: "xmark") { selection = nil }
                                .labelStyle(.iconOnly).buttonStyle(.glass).padding()
                        }
                }
            }
        }
    }

    private func links(_ pages: ArraySlice<Page>) -> some View {
        ForEach(pages) { page in
            Button(page.title) { selection = page }
        }
    }
}

@MainActor enum DesignSamples {
    static var device: String { UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }
    static let levels: WaveformBuffer = {
        var buffer = WaveformBuffer()
        for i in 0..<200 {
            let t = Double(i)
            let envelope = pow(sin(t * 0.12 + sin(t * 0.14)), 4) * (0.7 + 0.3 * cos(t * 0.21))
            let peak = Float(envelope * (0.45 + 0.4 * sin(t * 2.3)) + 0.002)
            buffer.append(AudioLevel(peak: peak, rms: peak / 2))
        }
        return buffer
    }()
    static let run = EngineRun(engine: .parakeetV3, engineLabel: "Parakeet v3", model: "Parakeet v3",
                               modelRevision: nil, requestedCompute: nil, actualCompute: nil,
                               deviceModel: device, osVersion: "", appVersion: "", completedAt: .now)
    static let rows: [(Recording, TranscriptionJobState?)] = {
        let titles = ["Garden interview", "Workshop notes", "Research planning", "Site visit",
                      "Voice memo", "Reading group", "Morning walk", "Studio review"]
        let states: [TranscriptionJobState?] = [.completed, .running(fraction: 0.38), .waiting(.queued),
            .waiting(.appNotActive), nil, .preparing, .failed(code: "failed", message: nil), .waiting(.needsModelSetup)]
        return titles.indices.map { i in
            (Recording(id: RecordingID(String(i)), title: titles[i],
                       date: .now.addingTimeInterval(-Double(i + 1) * 8600),
                       duration: Double([1234, 4401, 946, 68, 143, 2240, 365, 450][i]),
                       audioOnly: i == 4, endReason: i == 3 ? .inputLost : nil,
                       transcription: i == 0 ? .completed : .pending, engineRun: i == 0 ? run : nil), states[i])
        }
    }()
    static let lines = [
        TranscriptSegment(start: 0, end: 9, text: "Can you take me back to the first spring you spent here?", speaker: "Maya"),
        TranscriptSegment(start: 9, end: 18, text: "We planted the pears in March. By May the whole wall was covered in white flowers.", speaker: "Robin"),
        TranscriptSegment(start: 18, end: 26, text: "I remember the bees more than anything. You could hear them from the kitchen.", speaker: "Robin"),
        TranscriptSegment(start: 26, end: 33, text: "What would you plant again?", speaker: "Maya")
    ]

    static func model(system: Bool) -> ModelDescriptor {
        ModelDescriptor(id: .init(rawValue: system ? "en" : "parakeet"),
                        name: system ? "Apple Speech · English" : "Parakeet v3",
                        purpose: system ? "Transcribe English on this \(device)." : "Detect the language and transcribe audio on this \(device).",
                        kind: system ? .systemAsset : .pinnedDownload,
                        downloadSize: system ? nil : 632_169_729, source: system ? "Apple" : "Hugging Face",
                        revision: nil, license: nil, attribution: nil)
    }
}

struct ComponentsPreview: View {
    let page: DesignGallery.Page
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AvaTheme.section) {
                switch page {
                case .controls:
                    VStack(spacing: AvaTheme.inset) {
                        RecordingTimer(seconds: 3737)
                        LiveWaveform(buffer: DesignSamples.levels, state: .live).frame(height: 120)
                        RecordButton {}
                        RecordControls(state: .live, togglePause: {}, stop: {}, mark: {})
                    }.frame(maxWidth: .infinity)
                case .statuses:
                    StatusLine(text: "Ready", symbol: "mic")
                    StatusLine(text: "Recording", tone: .recording)
                    StatusLine(text: "No audio arriving", tone: .warning)
                    StatusLine(text: "Recording saved", tone: .success)
                    StatusLine(text: "Recording not saved", tone: .error)
                    Hairline()
                    ForEach([ChoiceStatus.chosen, .ready, .notSetUp, .partly, .chosenNeedsSetup], id: \.self) {
                        ChoiceStatusLine(status: $0)
                    }
                    Hairline()
                    RecordingRow(recording: DesignSamples.rows[0].0)
                    EmptyState(title: "No recordings", symbol: "waveform", message: "Your recordings will appear here.")
                case .downloads:
                    ForEach(Array(downloadStates.enumerated()), id: \.offset) { _, state in
                        ProgressRow(name: "Parakeet v3", state: state)
                    }
                    ConsentCard(model: DesignSamples.model(system: false)) {}
                    InfoCard(title: "Device backup", purpose: "Include recordings in your device backup?") {
                        Button("Include recordings") {}
                    }
                default:
                    EngineBadge(name: "Apple Speech")
                    TranscriptLine(segment: .init(start: 5, end: 12, text: "جلسه ساعت ۱۰ شروع شد. فایل Notes را دیدید؟", speaker: "سارا"), isRightToLeft: true, state: .played) {}
                    TranscriptLine(segment: .init(start: 12, end: 20, text: "Yes, I saw یادداشت‌ها in the shared folder."), isRightToLeft: false, state: .active) {}
                    GapMarker(gap: .init(position: 20, duration: 62, reason: .interruption))
                    TranscriptLine(segment: .init(start: 20, end: 28, text: "هل نبدأ الآن؟"), isRightToLeft: true, state: .upcoming) {}
                }
            }
            .frame(maxWidth: AvaTheme.readingWidth, alignment: .leading).padding()
        }
        .frame(maxWidth: .infinity)
        .background(AvaTheme.background)
        .navigationTitle(page.title)
    }

    private var downloadStates: [ModelSetupState] {
        [.waiting(.waitingForWiFi), .downloading(receivedBytes: 120, totalBytes: 400, fraction: 0.3),
         .verifying, .preparing, .ready, .updateRequired, .failed(code: "verification", message: "Download verification failed")]
    }
}

private struct GallerySamples: View {
    var body: some View {
        TabView {
            ForEach(DesignGallery.Page.allCases.suffix(4)) { page in
                ComponentsPreview(page: page)
            }
        }.tabViewStyle(.page)
    }
}

#Preview("Components · dark") { GallerySamples().preferredColorScheme(.dark) }
#Preview("Components · light") { GallerySamples().preferredColorScheme(.light) }
#Preview("Components · AX") { GallerySamples().dynamicTypeSize(.accessibility3) }
#Preview("Components · RTL") { GallerySamples().environment(\.layoutDirection, .rightToLeft) }
#endif
