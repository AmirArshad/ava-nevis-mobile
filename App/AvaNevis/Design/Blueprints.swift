#if DEBUG
import AVCore
import SwiftUI

/// Compact windows use tabs. A regular window keeps navigation and the
/// recording list in one sidebar beside the reader or recording workspace.
struct Blueprint: View {
    let page: DesignGallery.Page
    @Environment(\.horizontalSizeClass) private var width

    var body: some View {
        switch page {
        case .backup, .models, .reminder:
            NavigationStack { FirstLaunchPreview(page: page) }
        case .controls, .statuses, .downloads, .typography:
            NavigationStack { ComponentsPreview(page: page) }
        default:
            if width == .regular {
                NavigationSplitView(columnVisibility: .constant(.all)) {
                    List {
                        Label("Record", systemImage: "mic")
                        Label("Import", systemImage: "tray.and.arrow.down")
                        Label("Settings", systemImage: "gearshape")
                        Section("Library") {
                            if page != .empty { HistoryRows() }
                        }
                    }
                    .navigationTitle("AvaNevis")
                    .navigationSplitViewColumnWidth(min: 280, ideal: 330, max: 420)
                } detail: {
                    switch page {
                    case .settings: SettingsPreview()
                    case .history, .transcript: ReaderPreview()
                    case .empty: HistoryPreview(empty: true)
                    default: CapturePreview(page: page)
                    }
                }.navigationSplitViewStyle(.balanced)
            } else {
                TabView(selection: .constant(tab)) {
                    Tab("Record", systemImage: "mic", value: 0) {
                        NavigationStack { CapturePreview(page: page) }
                    }
                    Tab("Import", systemImage: "tray.and.arrow.down", value: 3) { AvaTheme.background }
                    Tab("Library", systemImage: AppTab.librarySymbol, value: 1) {
                        NavigationStack {
                            if page == .transcript { ReaderPreview() }
                            else { HistoryPreview(empty: page == .empty) }
                        }
                    }
                    Tab("Settings", systemImage: "gearshape", value: 2) {
                        NavigationStack { SettingsPreview() }
                    }
                }
            }
        }
    }

    private var tab: Int {
        switch page {
        case .history, .empty, .transcript: 1
        case .settings: 2
        default: 0
        }
    }
}

/// Toolbar opens the input sheet. Keep signal, captured time and status
/// inline. The bottom controls stay within thumb reach above the tab bar.
private struct CapturePreview: View {
    let page: DesignGallery.Page
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var confirming = false

    private var state: LiveWaveform.State {
        switch page {
        case .recording: .live
        case .paused: .paused
        case .interrupted: .interrupted
        case .noAudio: .noAudio
        default: .idle
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: typeSize.isAccessibilitySize ? 12 : AvaTheme.section) {
                status.font(.headline)
                RecordingTimer(seconds: state == .idle ? 0 : 754)
                LiveWaveform(buffer: DesignSamples.levels, state: state)
                    .frame(height: typeSize.isAccessibilitySize ? 72 : 144)
                VStack(spacing: AvaTheme.gap) {
                    Label("\(DesignSamples.device) microphone", systemImage: "mic")
                    Label("About 6 hours left", systemImage: "internaldrive")
                        .foregroundStyle(AvaTheme.secondary)
                }.font(AvaTheme.metadata)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: AvaTheme.columnWidth)
            .padding(.horizontal, AvaTheme.inset)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .bottom) {
            Group {
                if state == .idle {
                    RecordButton {}
                } else {
                    RecordControls(state: state, togglePause: {}, stop: {}, mark: {})
                }
            }
            .padding(.vertical, typeSize.isAccessibilitySize ? AvaTheme.gap : AvaTheme.inset)
            .frame(maxWidth: .infinity)
            .background(AvaTheme.background)
        }
        .background(AvaTheme.background)
        .navigationTitle("Record")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Microphone input", systemImage: "slider.horizontal.3") {}
            }
            if state != .idle {
                ToolbarItem(placement: .primaryAction) {
                    Menu("More recording actions", systemImage: "ellipsis") {
                        Button("Discard recording…", systemImage: "trash", role: .destructive) { confirming = true }
                    }
                    .confirmationDialog("Discard this recording permanently?", isPresented: $confirming, titleVisibility: .visible) {
                        Button("Discard recording", role: .destructive) {}
                    } message: { Text("You can’t recover the audio after discarding it.") }
                }
            }
        }
    }

    @ViewBuilder private var status: some View {
        switch state {
        case .idle: StatusLine(text: "Ready to record", symbol: "mic")
        case .live: StatusLine(text: "Recording", tone: .recording)
        case .paused: StatusLine(text: "Paused", symbol: "pause.circle")
        case .interrupted: StatusLine(text: "Interrupted · Microphone unavailable", tone: .warning)
        case .noAudio: StatusLine(text: "No audio arriving", tone: .warning)
        }
    }
}

/// Library pushes detail on phone. Keep progress on the affected row.
private struct HistoryRows: View {
    var body: some View {
        ForEach(DesignSamples.rows, id: \.0.id) { recording, job in
            NavigationLink {
                if recording.engineRun != nil { ReaderPreview() }
                else { RecordingRow(recording: recording, job: job).padding() }
            } label: {
                RecordingRow(recording: recording, job: job)
            }.listRowBackground(AvaTheme.surface)
        }
    }
}

private struct HistoryPreview: View {
    let empty: Bool
    var body: some View {
        List {
            if !empty { HistoryRows() }
        }
        .scrollContentBackground(.hidden).background(AvaTheme.background)
        .overlay {
            if empty {
                EmptyState(title: "No recordings yet", symbol: "waveform",
                           message: "Start in Record. Audio and transcripts appear here.")
            }
        }
        .navigationTitle("Library")
    }
}

/// Share from the toolbar. Pin transport below scrolling, selectable text.
/// Timestamps seek to saved audio time, excluding gaps.
private struct ReaderPreview: View {
    @State private var position = 14.0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AvaTheme.inset) {
                EngineBadge(name: "Parakeet v3 on this \(DesignSamples.device)").padding(.horizontal, AvaTheme.gap)
                ForEach(DesignSamples.lines, id: \.start) { line in
                    if line.start == 18 {
                        GapMarker(gap: .init(position: 18, duration: 42, reason: .interruption))
                    }
                    TranscriptLine(segment: line, isRightToLeft: line.text.isRightToLeft,
                                   state: position < line.start ? .upcoming : position < line.end ? .active : .played,
                                   speakerColor: line.speaker == "Maya" ? AvaTheme.speakers[0] : AvaTheme.speakers[1]) {
                        position = line.start
                    }
                }
            }.frame(maxWidth: AvaTheme.readingWidth).padding(.horizontal, AvaTheme.gap)
        }
        .frame(maxWidth: .infinity)
        .safeAreaInset(edge: .bottom) {
            VStack {
                Hairline()
                HStack {
                    Button("Play", systemImage: "play.fill") {}.labelStyle(.iconOnly)
                        .controlSize(.large).buttonStyle(.glass)
                    Slider(value: $position, in: 0...1234) { Text("Playback position") }
                        .accessibilityValue(DurationText.spoken(position))
                    DurationText(seconds: position).font(AvaTheme.playerTime)
                }.padding(.horizontal)
            }.frame(maxWidth: AvaTheme.readingWidth).frame(maxWidth: .infinity).background(AvaTheme.surface)
        }
        .background(AvaTheme.background)
        .navigationTitle("Garden interview")
        .toolbar { Button("Share transcript", systemImage: "square.and.arrow.up") {} }
    }
}

/// Settings uses native sections. Model details push to consent and progress.
private struct SettingsPreview: View {
    var body: some View {
        Form {
            Section("Transcription") {
                NavigationLink { FirstLaunchPreview(page: .models) } label: {
                    LabeledContent("Engine", value: "Parakeet v3")
                }
                ProgressRow(name: "Parakeet v3", state: .ready)
                Toggle("Record audio only", isOn: .constant(false))
            }
            Section("Privacy") {
                Toggle("Include recordings in device backup", isOn: .constant(false))
                Text("Audio is transcribed on this \(DesignSamples.device).")
                    .foregroundStyle(AvaTheme.secondary)
            }
            Section("About") {
                NavigationLink("Licences") { Text("Licences") }
            }
        }
        .scrollContentBackground(.hidden).background(AvaTheme.background)
        .navigationTitle("Settings")
    }
}

/// Backup and model choice are sequential setup sheets. The one-time
/// reminder is a separate sheet on first Record. No download on dismissal.
private struct FirstLaunchPreview: View {
    let page: DesignGallery.Page
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AvaTheme.section) {
                switch page {
                case .backup:
                    InfoCard(title: "Include recordings in device backups?",
                             purpose: "Backups can restore your recordings if you replace this \(DesignSamples.device). If you use iCloud Backup, your audio and transcripts may be stored in iCloud.") {
                        Button("Include recordings") {}.contentButton(.secondary, maxWidth: .infinity)
                        Button("Keep out of backups") {}.contentButton(.secondary, maxWidth: .infinity)
                    }
                    Text("You can change this in Settings.").foregroundStyle(AvaTheme.secondary)
                case .models:
                    Button("Record audio only · No download") {}.contentButton(.secondary)
                    ConsentCard(model: DesignSamples.model(system: true)) {}
                    ConsentCard(model: DesignSamples.model(system: false)) {}
                default:
                    InfoCard(title: "Before you record",
                             purpose: "Make sure everyone agrees to be recorded. AvaNevis records what the microphone hears.") {
                        RecordButton {}
                        Button("Cancel") {}.contentButton(.quietest)
                    }
                }
            }.frame(maxWidth: AvaTheme.columnWidth).padding()
        }
        .frame(maxWidth: .infinity)
        .background(AvaTheme.background)
        .navigationTitle(page == .models ? "Transcription" : page == .backup ? "Device backup" : "Record")
    }
}

#Preview("Idle") { Blueprint(page: .idle) }
#Preview("Recording") { Blueprint(page: .recording) }
#Preview("Paused") { Blueprint(page: .paused) }
#Preview("Interrupted") { Blueprint(page: .interrupted) }
#Preview("No audio") { Blueprint(page: .noAudio) }
#Preview("History") { Blueprint(page: .history) }
#Preview("Empty") { Blueprint(page: .empty) }
#Preview("Transcript") { Blueprint(page: .transcript) }
#Preview("Settings") { Blueprint(page: .settings) }
#Preview("Backup") { Blueprint(page: .backup) }
#Preview("Models") { Blueprint(page: .models) }
#Preview("Reminder") { Blueprint(page: .reminder) }
#endif
