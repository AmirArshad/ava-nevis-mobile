#if BACKGROUND_TRIAL
import AVCore
import AVEncoding
import AVFAudio
import AVModels
import AVSpeakers
import AVSummaries
import AVTranscription
import BackgroundTasks
import SwiftUI
import UIKit

/// The background trial: which engines go on when the phone is locked. Only in a build made with
/// `scripts/device.sh --trial`; everything here is meant for the person who runs it, and is not
/// translated.
///
/// It runs before the app proper has started: no queue, no recorder and no download is at work,
/// and nothing of the library is read or changed. Every engine does the same small piece of work
/// on screen first, so what it does off screen can be compared.
@MainActor
@Observable
final class BackgroundTrial {
    enum Stage: Equatable { case ready, preparing(String), lockNow, running(String), finished(String) }

    private(set) var stage = Stage.ready
    private(set) var summary: [String] = []

    private let live: LiveServices
    private let log = TrialLog()
    private let sound = TrialSound()
    private var task: BGContinuedProcessingTask?
    private var hasExpired = false
    /// What each engine did on screen.
    private var onScreen: [String: (text: String, seconds: Double)] = [:]
    private var tally: [String: (same: Int, other: Int, failed: Int)] = [:]
    private var work: Task<Void, Never>?

    /// Seconds off screen for each engine in the long pass; before it each gets one round.
    private static let long: Double = isPretended ? 8 : 5 * 60
    /// The simulator never allows it. With this the rest can be seen there for the half minute
    /// that any app gets.
    private static let isPretended: Bool = {
        #if targetEnvironment(simulator)
        ProcessInfo.processInfo.arguments.contains("-TrialPretend")
        #else
        false
        #endif
    }()
    static let isDone = "trial.isDone"
    private static let title = "Trying work in the background"

    init(live: LiveServices) {
        self.live = live
        if let left = log.unfinished { summary = ["The last run ended without notice. Its last line: \(left)"] }
        UIDevice.current.isBatteryMonitoringEnabled = true
    }

    func start() {
        guard work == nil else { return }
        UIApplication.shared.isIdleTimerDisabled = true
        work = Task {
            await run()
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    /// How long the first load takes, and which way of downloading is faster. The phone stays open.
    func startSpeed() {
        guard work == nil else { return }
        UIApplication.shared.isIdleTimerDisabled = true
        work = Task {
            summary = []
            log.begin()
            log.add("speed", ["model": live.trialDevice, "system": ProcessInfo.processInfo.operatingSystemVersionString])
            @Sendable func number(_ value: Double) -> String { value.formatted(.number.precision(.fractionLength(2))) }
            stage = .preparing("Loading the English model")
            do {
                try await TranscriptionTrial.loads(models: live.models, encoder: live.trialEncoder) { name, seconds in await self.note(name, number(seconds) + " s") }
            } catch { note("Load", "\(error)") }
            stage = .preparing("Downloading \(DownloadTrial.megabytes) MB over Wi-Fi, in four rounds")
            do {
                try await DownloadTrial.rounds { round in
                    await self.note("Download, \(round.name)", round.error ?? "\(number(round.seconds)) s, \(number(round.megabytesPerSecond)) MB/s, first bytes after \(number(round.firstBytes)) s")
                }
            } catch { note("Download", "\(error)") }
            log.add("finished")
            log.end()
            stage = .finished("Take a picture of this page.")
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    private func note(_ name: String, _ text: String) {
        summary.append("\(name): \(text)")
        log.add(name, ["result": text])
    }

    private func run() async {
        summary = []
        let resources = BGTaskScheduler.supportedResources
        let hasGraphics = resources.contains(.gpu)
        log.begin()
        log.add("device", ["model": live.trialDevice, "system": ProcessInfo.processInfo.operatingSystemVersionString,
                           "supportedResources": "\(resources.rawValue)", "graphics": "\(hasGraphics)"])
        summary.append("Graphics chip in the background: \(hasGraphics ? "yes" : "no")")

        // First of all, while the tap is fresh: only a person's action may ask for it.
        stage = .preparing("Asking iOS")
        var isGranted = await submit(graphics: hasGraphics)
        if !isGranted, hasGraphics { isGranted = await submit(graphics: false) }

        stage = .preparing("Making the test sound")
        do { try await sound.make() } catch {
            log.add("sound failed", ["error": "\(error)"])
            return finish("The test sound could not be made.")
        }
        var engines: [TrialEngine] = []
        for engine in await all(hasGraphics: hasGraphics) {
            if let missing = await engine.missing() {
                log.add("missing", ["engine": engine.name, "why": missing])
                summary.append("\(engine.name): \(missing)")
            } else { engines.append(engine) }
        }
        for (index, engine) in engines.enumerated() {
            stage = .preparing("\(engine.name), \(index + 1) of \(engines.count)")
            await turn(engine, for: 0, isBaseline: true)
            report(Double(index + 1) / Double(engines.count) * 0.05)
        }
        let pretended = Self.isPretended ? BackgroundTime("Trial") : nil
        defer { pretended?.end() }
        guard isGranted || Self.isPretended else { return finish("iOS did not allow it. The reason is in the results.") }
        guard !hasExpired else { return finish("iOS ended the task before the phone was locked.") }

        stage = .lockNow
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        log.add("lock now")
        UIApplication.shared.isIdleTimerDisabled = false
        while UIApplication.shared.applicationState != .background, !hasExpired { try? await Task.sleep(for: .milliseconds(500)) }
        // A lock shows only a little later.
        try? await Task.sleep(for: .seconds(Self.isPretended ? 1 : 12))

        let steps = engines.map { ($0, 0.0) } + engines.map { ($0, Self.long) }
        for (index, (engine, seconds)) in steps.enumerated() where !hasExpired {
            stage = .running(engine.name)
            task?.updateTitle(Self.title, subtitle: engine.name)
            await turn(engine, for: seconds, isBaseline: false) { [self] part in
                let done = index < engines.count ? Double(index) / Double(engines.count) * 0.1
                    : 0.1 + (Double(index - engines.count) + part) / Double(engines.count) * 0.85
                report(0.05 + done)
            }
        }
        UserDefaults.standard.set(true, forKey: Self.isDone)
        finish(hasExpired ? "iOS ended the task early. That is a result too." : "All done.")
    }

    private func all(hasGraphics: Bool) async -> [TrialEngine] {
        let text = TrialSound.text
        let speech = await TranscriptionTrial.engines(
            models: live.models, assets: live.speechAssets, encoder: live.trialEncoder, samples: { [sound] in await sound.window }
        )
        let speakers = SpeakerTrial.engines(models: live.models, decoder: AudioFileDecoder(), audio: sound.file)
        // The most important first: iOS may end the task at any time.
        var engines = [speech[0]] + speakers + [speech[1], SummaryTrial.apple(text: text), speech[2]]
        if hasGraphics { engines += SummaryTrial.downloaded(models: live.models, text: text) }
        else { log.add("missing", ["engine": "downloaded summary models", "why": "no graphics chip in the background"]) }
        return engines
    }

    /// One engine: load, rounds until the time is over, at least one, close.
    private func turn(_ engine: TrialEngine, for seconds: Double, isBaseline: Bool, progress: (Double) -> Void = { _ in }) async {
        let clock = ContinuousClock(), began = clock.now
        func passed(since start: ContinuousClock.Instant) -> Double { (clock.now - start) / .seconds(1) }
        log.add("loading", ["engine": engine.name])
        do {
            try await engine.load()
            log.add("loaded", ["engine": engine.name, "seconds": passed(since: began).formatted(.number.precision(.fractionLength(2)))])
        } catch {
            failed(engine, "load", error, isBaseline)
            await engine.close()
            return
        }
        var failures = 0
        repeat {
            let start = clock.now
            let wasAway = isAway
            log.add("round begins", ["engine": engine.name])
            do {
                let text = try await engine.round()
                let took = passed(since: start)
                if isBaseline { onScreen[engine.name] = (text, took) }
                // Counts only when the app was off screen all the time.
                let isSame = onScreen[engine.name]?.text == text
                if wasAway, isAway, !text.isEmpty { count(engine.name) { if isSame { $0.same += 1 } else { $0.other += 1 } } }
                log.add("round", [
                    "engine": engine.name, "seconds": took.formatted(.number.precision(.fractionLength(2))),
                    "onScreenSeconds": onScreen[engine.name].map { $0.seconds.formatted(.number.precision(.fractionLength(2))) } ?? "",
                    "same": "\(isSame)", "result": isSame && !isBaseline ? "" : String(text.prefix(200)),
                ])
            } catch {
                failures += 1
                failed(engine, "round", error, isBaseline)
                // Not three hundred times the same error, and time for one that passes.
                try? await Task.sleep(for: .seconds(5))
            }
            progress(min(1, passed(since: began) / max(1, seconds)))
        } while passed(since: began) < seconds && !hasExpired && failures < 5
        let closing = clock.now
        await engine.close()
        log.add("closed", ["engine": engine.name, "seconds": passed(since: closing).formatted(.number.precision(.fractionLength(2)))])
    }

    private var isAway: Bool { UIApplication.shared.applicationState == .background }

    private func failed(_ engine: TrialEngine, _ what: String, _ error: any Error, _ isBaseline: Bool) {
        let system = error as NSError
        log.add("failed", ["engine": engine.name, "what": what, "error": "\(error)", "code": "\(system.domain) \(system.code)"])
        if !isBaseline { count(engine.name) { $0.failed += 1 } }
    }

    private func count(_ engine: String, _ change: (inout (same: Int, other: Int, failed: Int)) -> Void) {
        change(&tally[engine, default: (0, 0, 0)])
    }

    private func report(_ fraction: Double) {
        guard let task else { return }
        task.progress.totalUnitCount = 1000
        task.progress.completedUnitCount = max(task.progress.completedUnitCount, Int64(fraction * 1000))
    }

    private func finish(_ text: String) {
        for (name, result) in tally.sorted(by: { $0.key < $1.key }) {
            summary.append("\(name), off screen: \(result.same) as on screen, \(result.other) different, \(result.failed) failed")
        }
        log.add("finished", ["how": text, "summary": summary.joined(separator: " | ")])
        log.end()
        task?.progress.completedUnitCount = task?.progress.totalUnitCount ?? 0
        task?.setTaskCompleted(success: !hasExpired)
        task = nil
        stage = .finished(text)
    }

    /// Whether iOS has really begun the task: that it was taken in is not enough.
    private func submit(graphics: Bool) async -> Bool {
        let id = "\(Bundle.main.bundleIdentifier ?? "").work.\(UUID().uuidString)"
        let isRegistered = BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: .main) { [weak self] task in
            // On the main queue, as asked for in the line above.
            nonisolated(unsafe) let task = task
            MainActor.assumeIsolated { self?.began(task) }
        }
        log.add("registered", ["ok": "\(isRegistered)", "graphics": "\(graphics)"])
        guard isRegistered else { return false }
        let request = BGContinuedProcessingTaskRequest(identifier: id, title: Self.title, subtitle: "Keep this until it is finished")
        request.strategy = .fail
        if graphics { request.requiredResources = .gpu }
        do {
            if #available(iOS 27, *) { try await BGTaskScheduler.shared.submitTaskRequest(request) } else { try BGTaskScheduler.shared.submit(request) }
            log.add("submitted", ["graphics": "\(graphics)"])
        } catch {
            let system = error as NSError
            log.add("refused", ["graphics": "\(graphics)", "error": "\(error)", "code": "\(system.domain) \(system.code)"])
            summary.append("Refused by iOS\(graphics ? " with the graphics chip" : ""): code \(system.code)")
            return false
        }
        for _ in 0..<40 where task == nil { try? await Task.sleep(for: .milliseconds(250)) }
        if task == nil {
            log.add("never began")
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: id)
        }
        return task != nil
    }

    private func began(_ task: BGTask) {
        guard let task = task as? BGContinuedProcessingTask else { return task.setTaskCompleted(success: false) }
        // Too late: nobody waits for it any more.
        guard work != nil, self.task == nil else { return task.setTaskCompleted(success: false) }
        self.task = task
        task.expirationHandler = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.log.add("ended by iOS or by the person")
                self.hasExpired = true
                self.task?.setTaskCompleted(success: false)
                self.task = nil
            }
        }
        log.add("granted")
        report(0.01)
    }
}

/// One line of JSON for each event, on disk before anything else happens: the last line tells
/// where a run that was ended without notice stood. In the app's Documents folder, so a cable
/// is enough to read it: `scripts/device.sh --trial-results`.
@MainActor
final class TrialLog {
    static let folder = URL.documentsDirectory.appending(path: "Background trial", directoryHint: .isDirectory)
    private static let openRun = "trial.openRun"
    private(set) var file = folder.appending(path: "none.jsonl")
    private var handle: FileHandle?
    /// The last line of a run that never said that it was finished.
    let unfinished: String?

    init() {
        let name = UserDefaults.standard.string(forKey: Self.openRun)
        unfinished = name.flatMap { try? String(contentsOf: Self.folder.appending(path: $0), encoding: .utf8) }?
            .split(separator: "\n").last.map(String.init)
    }

    func begin() {
        let name = "trial-\(Date.now.formatted(.iso8601.dateSeparator(.dash).timeSeparator(.omitted))).jsonl"
        file = Self.folder.appending(path: name)
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        // Written while the phone is locked.
        FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        handle = try? FileHandle(forWritingTo: file)
        UserDefaults.standard.set(name, forKey: Self.openRun)
    }

    func end() { UserDefaults.standard.removeObject(forKey: Self.openRun) }

    func add(_ event: String, _ facts: [String: String] = [:]) {
        let app = UIApplication.shared, process = ProcessInfo.processInfo
        var line = facts
        line["event"] = event
        line["at"] = Date.now.formatted(.iso8601.time(includingFractionalSeconds: true))
        line["app"] = switch app.applicationState { case .active: "active"; case .inactive: "inactive"; case .background: "background"; @unknown default: "?" }
        line["locked"] = "\(!app.isProtectedDataAvailable)"
        line["heat"] = ["nominal", "fair", "serious", "critical"][min(3, process.thermalState.rawValue)]
        line["battery"] = "\(Int((UIDevice.current.batteryLevel * 100).rounded()))"
        line["lowPower"] = "\(process.isLowPowerModeEnabled)"
        guard let data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys, .withoutEscapingSlashes]) else { return }
        try? handle?.write(contentsOf: data + Data("\n".utf8))
        try? handle?.synchronize()
    }
}

/// Two made-up voices, spoken by the Mac while `scripts/device.sh --trial` builds. Nobody's
/// recording is used. The phone's own voices are not: they can keep silent for ever.
actor TrialSound {
    /// What is said, as the script has it.
    nonisolated static let text = TrialSoundData.text
    nonisolated let file = URL.cachesDirectory.appending(path: "background-trial.wav")
    /// One window for transcription.
    private(set) var window: [Float] = []

    enum Failure: Error { case noSound }

    func make() throws {
        let packed = URL.cachesDirectory.appending(path: "background-trial.m4a")
        try (Data(base64Encoded: TrialSoundData.sound) ?? Data()).write(to: packed)
        let source = try AVAudioFile(forReading: packed)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: AVAudioFrameCount(source.length)) else { throw Failure.noSound }
        try source.read(into: buffer)
        guard buffer.format.sampleRate == 16_000, buffer.frameLength > 16_000, let floats = buffer.floatChannelData?[0] else { throw Failure.noSound }
        let samples = Array(UnsafeBufferPointer(start: floats, count: Int(buffer.frameLength)))
        window = Array(samples.prefix(28 * 16_000))
        // Five minutes, so that a round of the speaker search is more than a moment.
        try Self.write(samples, times: max(1, 5 * 60 * 16_000 / samples.count), to: file)
    }

    private static func write(_ samples: [Float], times: Int, to url: URL) throws {
        let one = samples.map { Int16(max(-1, min(1, $0)) * 32_767).littleEndian }.withUnsafeBytes { Data($0) }
        var file = Data("RIFF".utf8)
        func number<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { file.append(contentsOf: $0) } }
        number(UInt32(36 + one.count * times))
        file.append(Data("WAVEfmt ".utf8))
        number(UInt32(16)); number(UInt16(1)); number(UInt16(1)); number(UInt32(16_000)); number(UInt32(32_000)); number(UInt16(2)); number(UInt16(16))
        file.append(Data("data".utf8))
        number(UInt32(one.count * times))
        for _ in 0..<times { file.append(one) }
        try file.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

/// Stands before the app until the person opens it.
struct BackgroundTrialGate<Content: View>: View {
    let live: LiveServices
    @ViewBuilder var content: () -> Content
    @State private var trial: BackgroundTrial?
    /// After a run in which the phone was locked the app opens as always. `-TrialAgain` brings the page back.
    @State private var isOver = UserDefaults.standard.bool(forKey: BackgroundTrial.isDone)
        && !ProcessInfo.processInfo.arguments.contains("-TrialAgain")

    var body: some View {
        if isOver {
            content()
        } else {
            VStack(spacing: 20) {
                if let trial { page(trial) }
            }
            .padding(24)
            .frame(maxWidth: 560, maxHeight: .infinity)
            .task {
                guard trial == nil else { return }
                #if targetEnvironment(simulator)
                // The smallest model, to see a real round without a phone.
                if ProcessInfo.processInfo.arguments.contains("-TrialGetSpeakers") { try? await live.models.install(ModelCatalogue.speakers) }
                #endif
                trial = BackgroundTrial(live: live)
                #if targetEnvironment(simulator)
                if ProcessInfo.processInfo.arguments.contains("-TrialStart") { trial?.start() }
                if ProcessInfo.processInfo.arguments.contains("-TrialSpeed") { trial?.startSpeed() }
                #endif
            }
        }
    }

    @ViewBuilder
    private func page(_ trial: BackgroundTrial) -> some View {
        Spacer()
        switch trial.stage {
        case .ready:
            Text(verbatim: "Background trial").font(.largeTitle.bold())
            Text(verbatim: "Tap Start and keep this page open until it says “Lock now”.")
            Button { trial.start() } label: { Text(verbatim: "Start").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent).controlSize(.large)
            Button { trial.startSpeed() } label: { Text(verbatim: "Speed: loads and \(DownloadTrial.megabytes) MB of downloads").frame(maxWidth: .infinity) }
                .buttonStyle(.bordered).controlSize(.large)
            Button { isOver = true } label: { Text(verbatim: "Open AvaNevis instead") }.padding(.top, 24)
        case .preparing(let what):
            ProgressView()
            Text(verbatim: "Keep this page open").font(.title.bold())
            Text(verbatim: what)
        case .lockNow:
            Image(systemName: "lock.fill").font(.system(size: 80))
            Text(verbatim: "Lock now").font(.largeTitle.bold())
            Text(verbatim: "Leave the phone locked for 40 minutes. Do not close AvaNevis and do not stop the activity on the lock screen.")
        case .running(let what):
            Text(verbatim: "Not finished yet").font(.title.bold())
            Text(verbatim: "Working on \(what). Please lock the phone again.")
        case .finished(let how):
            Text(verbatim: "Finished").font(.largeTitle.bold())
            Text(verbatim: how)
            Button { isOver = true } label: { Text(verbatim: "Open AvaNevis").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent).controlSize(.large)
        }
        if !trial.summary.isEmpty {
            ScrollView { VStack(alignment: .leading, spacing: 6) { ForEach(trial.summary, id: \.self) { Text(verbatim: $0) } } }
                .font(.footnote).frame(maxHeight: 260)
        }
        Spacer()
    }
}

extension LiveServices {
    var trialDevice: String { RunEnvironment.current().deviceModel }
    var trialEncoder: ParakeetEncoder {
        (try? ModelCatalogue.bundled()).flatMap { try? Self.parakeetEncoder(forVariant: $0[ModelCatalogue.parakeetV3]?.variant) } ?? .corrected
    }
}
#endif
