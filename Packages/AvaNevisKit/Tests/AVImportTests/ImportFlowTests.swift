import AVCore
import AVEncoding
import AVFoundation
@testable import AVImport
@testable import AVLibrary
import Foundation
import Testing

private struct Nothing: Error {}

/// Stops a call where the test wants it to, until it is let go.
private actor Gate {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private(set) var isReached = false

    func pass() async {
        isReached = true
        if isOpen { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting = []
    }
}

/// Blocking work of a test, off the threads that tasks share.
private func offTheTasks(_ work: @escaping @Sendable () -> Void) async {
    await withCheckedContinuation { done in DispatchQueue.global().async { done.resume(returning: work()) } }
}

/// What happens around the converting: storage, time, recordings, ends of every kind.
@Suite struct ImportFlowTests {
    let app = try! TestApp()

    private func file(seconds: Double = 2) throws -> URL { try app.pick(Made.wav([Made.tone(seconds: seconds)]), as: "Talk.wav") }

    /// An importer whose file has `pieces` seconds of sound.
    private func importer(pieces: Int = 3, _ change: (inout ImportEnvironment) -> Void = { _ in }) -> FileImporter {
        app.importer {
            $0.open = { _ in .made(pieces: pieces) }
            change(&$0)
        }
    }

    // MARK: The way it goes

    @Test func anImportFromBeginningToEnd() async throws {
        let file = try file()
        let importer = importer { $0.now = { Date(timeIntervalSince1970: 1_800_000_000) } }
        let candidate = try await importer.inspect(file)
        #expect(candidate.title == "Talk")
        #expect(candidate.neededBytes == 27_000)
        #expect(candidate.freeBytes == 100_000_000_000 - ImportEnvironment.reserve)
        let options = RecordingOptions(audioOnly: true)
        let result = try await app.run(file, with: importer, options)
        #expect(result.title == "Talk")
        #expect(abs(result.duration - 3) < 0.05)
        #expect(app.progress.value.first == .converting(seconds: 0, total: 3))
        #expect(app.progress.value.last == .saving)
        let recording = try #require(await app.library().recording(result.recordingID))
        #expect(recording.audioOnly)
        #expect(recording.importedFrom == .audio)
        #expect(recording.date == Date(timeIntervalSince1970: 1_800_000_000))
        #expect(app.staged == [])
        #expect(app.audio.count == 1)
    }

    @Test func oneAtATime() async throws {
        let gate = Gate()
        let importer = importer { $0.reached = { if $0 == .encoderMade { await gate.pass() } } }
        let candidate = try await importer.inspect(file())
        let first = Task { try await importer.run(candidate, as: ImportID(), options: .init()) { _ in } }
        try await until { await gate.isReached }
        await #expect(throws: ImportError.busy) { try await importer.run(candidate, as: ImportID(), options: .init()) { _ in } }
        await gate.open()
        _ = try await first.value
        _ = try await importer.run(candidate, as: ImportID(), options: .init()) { _ in }
        #expect(app.audio.count == 2)
    }

    // MARK: Silence

    /// The limit is 33 of 32,768, about -60 dBFS.
    @Test(arguments: [(0, true), (20, true), (32, true), (33, false), (-32, true), (-33, false), (Int16.min, false)])
    func whatCountsAsSilent(loudest: Int16, isSilent: Bool) async throws {
        let importer = importer {
            $0.open = { _ in .made(pieces: 3) { piece in
                guard piece <= 3 else { return nil }
                var sound = [Int16](repeating: 0, count: 48_000)
                if piece == 2 { sound[100] = loudest }
                return sound
            } }
        }
        let result = try await app.run(file(), with: importer)
        #expect(result.isSilent == isSilent)
        #expect(app.audio.count == 1, "it is saved all the same")
    }

    @Test func oneShortWordInALongSilence() async throws {
        let word = Made.tone(seconds: 0.3, amplitude: 0.02)
        let sound = Made.silence(seconds: 20) + word + Made.silence(seconds: 20)
        #expect(try await !app.run(app.pick(Made.wav([sound, sound]), as: "a.wav")).isSilent)
    }

    @Test(arguments: [kAudioFormatMPEG4AAC, kAudioFormatLinearPCM]) func silenceAndFaintNoiseInAFile(as type: AudioFormatID) async throws {
        let noise = (0..<96_000).map { _ in Float.random(in: -0.0003...0.0003) }
        for sound in [Made.silence(seconds: 2), noise] {
            let file = app.picked("a.\(type == kAudioFormatLinearPCM ? "caf" : "m4a")")
            try? FileManager.default.removeItem(at: file)
            try Made.write([sound, sound], as: type, to: file)
            #expect(try await app.run(file).isSilent)
        }
    }

    // MARK: Storage

    @Test func tooLittleSpaceBeforeItStarts() async throws {
        app.storage.free.change { $0 = ImportEnvironment.reserve + 26_999 }
        let file = try file()
        #expect(try await importer().inspect(file).freeBytes == 26_999)
        #expect(await app.failure(file, with: importer()) == .notEnoughSpace(needed: ImportEnvironment.reserve + 27_000))
        app.storage.free.change { $0 = ImportEnvironment.reserve + 27_000 }
        _ = try await app.run(file, with: importer())
    }

    /// Something else fills it.
    @Test func theStorageFillsWhileConverting() async throws {
        let storage = app.storage
        let importer = importer(pieces: 70) {
            $0.reached = { if $0 == .pieceEncoded(40) { storage.free.change { $0 = ImportEnvironment.reserve - 1 } } }
        }
        #expect(await app.failure(try file(), with: importer) == .notEnoughSpace(needed: ImportEnvironment.reserve + 630_000))
    }

    @Test func aFullStorageThatOnlyAWriteNotices() async throws {
        for failure in [AudioFileError.writeFailed(name: "a", errno: ENOSPC) as any Error & Sendable, POSIXError(.ENOSPC), CocoaError(.fileWriteOutOfSpace)] {
            let importer = app.importer(encoders: CountingEncoders(failure: failure, failsAt: 2)) { $0.open = { _ in .made(pieces: 3) } }
            #expect(await app.failure(try file(), with: importer) == .notEnoughSpace(needed: nil))
        }
        let importer = app.importer(encoders: CountingEncoders(failure: POSIXError(.EIO), failsAt: 2)) { $0.open = { _ in .made(pieces: 3) } }
        guard case .saveFailed = await app.failure(try file(), with: importer) else { return #expect(Bool(false)) }
    }

    // MARK: Reading that stops

    private func impatient(_ environment: inout ImportEnvironment, limit: Int = 5) {
        environment.patience.tick = .milliseconds(20)
        environment.patience.limit = limit
    }

    @Test func readingThatNeverComesBack() async throws {
        let ticker = Ticker(), release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let importer = importer {
            ticker.use(in: &$0, limit: 5)
            $0.open = { _ in .made(pieces: 9) { piece in
                if piece == 2 {
                    ticker.ticks(5)
                    ticker.tick(isLast: true)
                    _ = release.wait(timeout: .now() + 60)
                }
                return piece > 9 ? nil : [Int16](repeating: 100, count: 48_000)
            } }
        }
        #expect(await app.failure(try file(), with: importer) == .stalled)
    }

    @Test func openingThatNeverComesBack() async throws {
        let importer = importer {
            impatient(&$0)
            $0.open = { _ in
                try await Task.sleep(for: .seconds(60))
                throw Nothing()
            }
        }
        await #expect(throws: ImportError.stalled) { try await importer.inspect(file()) }
    }

    /// The app may be suspended, or stand back for the recording.
    @Test func timeDuringARecordingDoesNotCount() async throws {
        let recorder = app.recorder
        let importer = importer {
            impatient(&$0)
            $0.open = { _ in
                await recorder.set(.recording)
                try await Task.sleep(for: .milliseconds(400))
                await recorder.set(.idle)
                return .made(pieces: 1)
            }
        }
        _ = try await importer.inspect(file())
    }

    /// The first tick of a read was partly over when it began, so it counts for nothing, and
    /// the read after it begins at zero.
    @Test func manyReadsThatAreEachShortEnoughDoNotStall() async throws {
        let ticker = Ticker()
        let importer = importer {
            ticker.use(in: &$0, limit: 3)
            $0.open = { _ in .watched(pieces: 10, reading: { _ in ticker.ticks(3) }) }
        }
        #expect(abs(try await app.run(file(), with: importer).duration - 10) < 0.05)
    }

    @Test func aReadThatTakesTooLongStallsAndItsSourceIsClosedAfterIt() async throws {
        let ticker = Ticker(), closes = Locked(0), release = DispatchSemaphore(value: 0)
        let importer = importer {
            ticker.use(in: &$0, limit: 3)
            $0.open = { _ in .watched(closes: closes, reading: { piece in
                guard piece == 2 else { return }
                ticker.ticks(3)
                ticker.tick(isLast: true)
                _ = release.wait(timeout: .now() + 60)
            }) }
        }
        #expect(await app.failure(try file(), with: importer) == .stalled)
        #expect(closes.value == 0, "not while it reads")
        release.signal()
        try await until { closes.value == 1 }
    }

    /// Waiting for a recording and saving a piece are no reading, however long they take.
    @Test func onlyTheTimeInARead() async throws {
        let ticker = Ticker(), recorder = app.recorder
        let importer = importer {
            ticker.use(in: &$0, limit: 3)
            $0.open = { _ in .watched(pieces: 4, reading: { piece in
                guard piece == 4 else { return }
                // Ticks during a recording, in the middle of a read.
                let set = DispatchSemaphore(value: 0)
                Task { await recorder.set(.recording); set.signal() }
                set.wait()
                ticker.ticks(10)
                Task { await recorder.set(.idle); set.signal() }
                set.wait()
            }) }
            $0.reached = { step in
                if step == .pieceEncoded(1) { await offTheTasks { ticker.ticks(10) } }
                if step == .pieceEncoded(2) { await recorder.set(.recording) }
            }
        }
        let file = try file()
        let importing = Task { try await app.run(file, with: importer) }
        try await until { app.progress.value.last == .waitingForRecording }
        await offTheTasks { ticker.ticks(10) }
        await recorder.set(.idle)
        #expect(abs(try await importing.value.duration - 4) < 0.05)
    }

    @Test func oneWatchdogForAllTheReads() async throws {
        let sleeps = Locked(0), closes = Locked(0)
        let importer = importer {
            $0.patience.sleep = { _ in
                sleeps.change { $0 += 1 }
                try await Task.sleep(for: .seconds(600))
            }
            $0.open = { _ in .watched(pieces: 200, closes: closes) }
        }
        _ = try await app.run(file(), with: importer)
        try await until { closes.value == 1 }
        // For the look at the file, for its opening, and for all of its reading.
        #expect(sleeps.value <= 3)
        #expect(closes.value == 1)
    }

    @Test func cancelledWhileTheSourceStarts() async throws {
        let closes = Locked(0), isStarting = Locked(false), release = DispatchSemaphore(value: 0)
        let importer = importer {
            $0.open = { _ in .watched(closes: closes, starting: {
                isStarting.change { $0 = true }
                _ = release.wait(timeout: .now() + 60)
            }) }
        }
        let file = try file()
        let importing = Task { await app.failure(file, with: importer) }
        try await until { isStarting.value }
        importing.cancel()
        #expect(await importing.value == .cancelled)
        #expect(closes.value == 0)
        release.signal()
        try await until { closes.value == 1 }
    }

    @Test func stalledWhileTheSourceStarts() async throws {
        let ticker = Ticker(), closes = Locked(0), release = DispatchSemaphore(value: 0)
        let importer = importer {
            ticker.use(in: &$0, limit: 3)
            $0.open = { _ in .watched(closes: closes, starting: {
                ticker.ticks(3)
                ticker.tick(isLast: true)
                _ = release.wait(timeout: .now() + 60)
            }) }
        }
        #expect(await app.failure(try file(), with: importer) == .stalled)
        release.signal()
        try await until { closes.value == 1 }
    }

    /// The source is there, and the cancel comes before anybody has taken it.
    @Test func cancelledAsTheSourceHasStarted() async throws {
        let closes = Locked(0), importing = Locked<Task<ImportError?, Never>?>(nil)
        let importer = importer {
            $0.open = { _ in .watched(closes: closes, starting: { importing.value?.cancel() }) }
        }
        let file = try file(), gate = Gate()
        importing.change {
            $0 = Task {
                await gate.pass()
                return await app.failure(file, with: importer)
            }
        }
        await gate.open()
        #expect(await importing.value?.value == .cancelled)
        try await until { closes.value == 1 }
    }

    /// Codes that the system gives when it takes the reading away.
    @Test(arguments: [-11_847, -11_819, -11_818, -11_839]) func anInterruptionStartsAgainFromTheBeginning(code: Int) async throws {
        let attempts = Locked(0)
        let importer = importer {
            $0.patience.sleep = { _ in try await Task.sleep(for: .seconds(30)) }
            let sleep = $0.patience.sleep
            $0.patience.sleep = { if $0 < .seconds(5) { try await Task.sleep(for: .milliseconds(1)) } else { try await sleep($0) } }
            $0.open = { _ in
                attempts.change { $0 += 1 }
                let attempt = attempts.value
                return .made(pieces: 3) { piece in
                    // The first is the look at the file.
                    if attempt < 4, piece == 3 { throw NSError(domain: AVFoundationErrorDomain, code: code) }
                    return piece <= 3 ? [Int16](repeating: Int16(attempt * 1_000), count: 48_000) : nil
                }
            }
        }
        let result = try await app.run(file(), with: importer)
        #expect(attempts.value == 4)
        #expect(abs(result.duration - 3) < 0.05, "nothing twice")
        #expect(app.audio.count == 1)
    }

    @Test func interruptionsDoNotGoOnForEver() async throws {
        let attempts = Locked(0)
        let importer = importer {
            $0.patience.sleep = { if $0 < .seconds(5) || attempts.value > ImportEnvironment.restarts { try await Task.sleep(for: .milliseconds(1)) } else { try await Task.sleep(for: .milliseconds(50)) } }
            $0.patience.limit = 1_000_000
            $0.open = { _ in .made(pieces: 3) { _ in
                attempts.change { $0 += 1 }
                throw NSError(domain: AVFoundationErrorDomain, code: -11_847)
            } }
        }
        #expect(await app.failure(try file(), with: importer) == .stalled)
        #expect(attempts.value == ImportEnvironment.restarts + 1)
    }

    @Test func aDamagedFileIsReadOnce() async throws {
        let attempts = Locked(0)
        let importer = importer {
            $0.open = { _ in .made(pieces: 3) { _ in
                attempts.change { $0 += 1 }
                throw AVError(.fileFailedToParse)
            } }
        }
        #expect(await app.failure(try file(), with: importer) == .damaged)
        #expect(attempts.value == 1)
    }

    // MARK: The file changes

    @Test func aFileThatChangedSinceTheLook() async throws {
        let file = try file(), importer = importer()
        let candidate = try await importer.inspect(file)
        try app.pick(Made.wav([Made.tone(seconds: 1)]), as: "Talk.wav")
        await #expect(throws: ImportError.changed) { try await importer.run(candidate, as: ImportID(), options: .init()) { _ in } }
        try FileManager.default.removeItem(at: file)
        await #expect(throws: ImportError.changed) { try await importer.run(candidate, as: ImportID(), options: .init()) { _ in } }
        #expect(app.staged == [])
        #expect(app.audio == [])
    }

    @Test(arguments: [ImportStep.folderMade, .pieceEncoded(2)]) func aFileThatChangesWhileItIsRead(at step: ImportStep) async throws {
        let file = try file()
        let importer = importer { $0.reached = { if $0 == step { try? Data("other".utf8).write(to: file) } } }
        #expect(await app.failure(file, with: importer) == .changed)
    }

    @Test func aFileThatMayNotBeRead() async throws {
        let file = try file()
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        await #expect(throws: ImportError.notReadable) { try await app.importer().inspect(file) }
    }

    // MARK: Damage that only the file's own words show

    /// The chunk says that it is too short to hold the size of the sound. Read all the same,
    /// its bytes would say that the sound is empty, and nothing would be missing.
    @Test func aChunkWithTheLongSizeThatIsTooShort() async throws {
        let sound = Made.wav([Made.silence(seconds: 1)], claiming: .max)
        // The chunk goes between the format and the audio.
        let start = Data("RIFF".utf8) + UInt32.max.little + sound[8..<36]
        let file = try app.pick(start + Data("ds64".utf8) + UInt32(0).little + sound[36...], as: "Long.wav")
        await #expect(throws: ImportError.damaged) { try await app.importer().inspect(file) }
    }

    /// The same chunk in a file that does not need it: its header gives the size of the sound.
    @Test func aChunkWithTheLongSizeThatIsNotNeeded() async throws {
        let sound = Made.wav([Made.tone(seconds: 1)])
        let start = Data("RIFF".utf8) + UInt32(sound.count).little + sound[8..<36]
        let file = try app.pick(start + Data("ds64".utf8) + UInt32(0).little + sound[36...], as: "Short.wav")
        #expect(abs(try await app.run(file).duration - 1) < 0.05)
    }

    // MARK: Recordings go first

    @Test func aRecordingInTheMiddle() async throws {
        let recorder = app.recorder
        let read = Locked(0)
        let importer = importer(pieces: 4) {
            $0.open = { _ in .made(pieces: 4) { piece in
                read.change { $0 += 1 }
                return piece <= 4 ? [Int16](repeating: 500, count: 48_000) : nil
            } }
            $0.reached = { if $0 == .pieceEncoded(2) { await recorder.set(.recording) } }
        }
        let file = try file()
        let importing = Task { try await app.run(file, with: importer) }
        try await until { app.progress.value.last == .waitingForRecording }
        for phase in [RecorderPhase.paused, .recording, .stopping] {
            await recorder.set(phase)
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(read.value == 2, "nothing is read")
        #expect(app.audio == [])
        await recorder.set(.idle)
        #expect(abs(try await importing.value.duration - 4) < 0.05)
        let steps = app.progress.value
        let pause = try #require(steps.firstIndex(of: .waitingForRecording))
        #expect(steps[pause + 1] == .converting(seconds: 3, total: 4))
    }

    @Test func aRecordingBeforeTheStartAndBeforeTheSaving() async throws {
        let recorder = app.recorder
        await recorder.set(.recording)
        let importer = importer { $0.reached = { if $0 == .encoded { await recorder.set(.recording) } } }
        let file = try file()
        let importing = Task { try await app.run(file, with: importer) }
        try await until { app.progress.value == [.waitingForRecording] }
        #expect(app.staged == [])
        await recorder.set(.idle)
        try await until { app.progress.value.last == .waitingForRecording && app.progress.value.count > 1 }
        try await Task.sleep(for: .milliseconds(30))
        #expect(app.audio == [])
        await recorder.set(.idle)
        _ = try await importing.value
        #expect(app.progress.value.last == .saving)
    }

    @Test func cancelledDuringARecording() async throws {
        await app.recorder.set(.recording)
        let file = try file(), importer = importer()
        let importing = Task { await app.failure(file, with: importer) }
        try await until { app.progress.value == [.waitingForRecording] }
        importing.cancel()
        #expect(await importing.value == .cancelled)
    }

    // MARK: Cancelled

    static let saving: [LibraryStep] = [.commitStarted, .audioCopied, .audioInPlace, .noteWritten, .metadataSaved]
    static let steps: [ImportStep] = [.folderMade, .encoderMade, .pieceEncoded(1), .pieceEncoded(3), .encoded]

    @Test(arguments: steps) func cancelledAtEveryStep(_ step: ImportStep) async throws {
        let importer = importer { $0.reached = { if $0 == step { withUnsafeCurrentTask { $0?.cancel() } } } }
        let file = try file()
        #expect(await Task { await app.failure(file, with: importer) }.value == .cancelled)
        #expect(await app.importer().removeLeftovers().map(\.title) == [])
    }

    /// Too late: it is all or nothing.
    @Test(arguments: saving) func cancelledWhileSaving(_ step: LibraryStep) async throws {
        let importing = Locked<Task<ImportedRecording, any Error>?>(nil)
        let library = app.library(hooks: LibraryHooks(cut: { reached in
            if reached == step { importing.value?.cancel() }
        }))
        let importer = app.importer(library: library) { $0.open = { _ in .made(pieces: 2) } }
        let file = try file()
        let gate = Gate()
        importing.change {
            $0 = Task {
                await gate.pass()
                return try await app.run(file, with: importer)
            }
        }
        await gate.open()
        _ = try await #require(importing.value).value
        #expect(app.staged == [])
        #expect(try await app.library().recordings().count == 1)
    }

    /// The first bytes of a large file, or a drive that does not answer. The answer to the
    /// cancel must not wait for them.
    @Test(arguments: [true, false]) func cancelledWhileNothingComesBack(isOpening: Bool) async throws {
        let isBlocked = Locked(false), isBack = Locked(false)
        let file = try file()
        @Sendable func block() {
            isBlocked.change { $0 = true }
            Thread.sleep(forTimeInterval: 8)
            isBack.change { $0 = true }
        }
        let importer = importer {
            $0.open = { _ in
                if isOpening, !isBlocked.value { await withCheckedContinuation { done in DispatchQueue(label: "drive").async { done.resume(returning: block()) } } }
                return .made(pieces: 3) { count in
                    if !isBlocked.value { block() }
                    return count > 3 ? nil : [Int16](repeating: 9_000, count: 48_000)
                }
            }
        }
        let importing = Task { await app.failure(file, with: importer) }
        try await until { isBlocked.value }
        importing.cancel()
        #expect(await importing.value == .cancelled)
        #expect(try await app.run(file, with: importer).duration == 3, "the next one does not wait for it either")
        #expect(app.staged == [])
        #expect(!isBack.value)
    }

    /// Nobody waits for the look at the file any more, and it is told so.
    @Test func theWorkHearsOfTheCancel() async throws {
        let hasBegun = Locked(false), hasHeard = Locked(false)
        let importer = importer {
            $0.open = { _ in
                hasBegun.change { $0 = true }
                try? await Task.sleep(for: .seconds(3_600))
                hasHeard.change { $0 = Task.isCancelled }
                throw Nothing()
            }
        }
        let file = try file()
        let looking = Task { try await importer.inspect(file) }
        try await until { hasBegun.value }
        looking.cancel()
        await #expect(throws: ImportError.cancelled) { try await looking.value }
        try await until { hasHeard.value }
    }

    /// Cancelled in the middle of the look at a CAF file with very many chunks, or with a long table of
    /// packets. The answer comes at once, and the look at the file ends too: with the next chunk or
    /// the next part of the table it would go on to the end of any file.
    @Test(arguments: [true, false]) func cancelledInTheMiddleOfACAF(isInTable: Bool) async throws {
        func chunk(_ name: String, _ body: Data) -> Data { Data(name.utf8) + Int64(body.count).big + body }
        let start = Data("caff".utf8) + UInt16(1).big + UInt16(0).big
            + chunk("desc", Data(count: 16) + UInt32(0).big + UInt32(1_024).big + Data(count: 8))
        let parts = 5, table = chunk("pakt", Int64.max.big + Data(count: 16 + 65_536 * parts))
        let others = (0..<100).reduce(into: Data()) { data, _ in data += chunk("free", Data(count: 16)) }
        let file = try app.pick(start + others + table + chunk("data", Data(count: 104)), as: "a.caf")
        // The first part of the table, after its header and three numbers, or the tenth of the chunks.
        let middle = Int64(start.count) + (isInTable ? Int64(others.count + 12 + 24) : 28 * 9)

        let importing = Locked<Task<ImportError?, Never>?>(nil)
        let looks = Locked(0), readsAfter = Locked(0), ending = Locked<Result<Bool?, any Error>?>(nil)
        let importer = importer {
            $0.open = { url in
                looks.change { $0 += 1 }
                // The import itself, after the look for the screen.
                guard looks.value == 2 else { return .made(pieces: 3) }
                let isCancelled = Locked(false)
                let result = Result {
                    try RecognizedFile(FileBytes(url) { offset in
                        if isCancelled.value { readsAfter.change { $0 += 1 } }
                        guard offset == middle, !isCancelled.value else { return }
                        importing.value?.cancel()
                        // The word comes to this task a moment later (`theWorkHearsOfTheCancel`), and
                        // waiting for it here would hold a thread that the word may need.
                        withUnsafeCurrentTask { $0?.cancel() }
                        isCancelled.change { $0 = true }
                    })?.isCutShort
                }
                ending.change { $0 = result }
                _ = try result.get()
                return .made(pieces: 3)
            }
        }
        let gate = Gate()
        importing.change { $0 = Task { await gate.pass(); return await app.failure(file, with: importer) } }
        await gate.open()
        #expect(await importing.value?.value == .cancelled)
        try await until { ending.value != nil }
        #expect(throws: CancellationError.self) { try ending.value?.get() }
        #expect(readsAfter.value == 0)
        #expect(app.staged == [])
    }

    // MARK: The app stops

    /// The disk as it is at each step, opened by a new start of the app.
    @Test(arguments: steps + [.saved]) func stoppedAtEveryStep(_ step: ImportStep) async throws {
        let app = app
        let after = Locked<TestApp?>(nil)
        let importer = importer {
            $0.reached = { if $0 == step { after.change { $0 = try? TestApp(copying: app) } } }
        }
        _ = try await app.run(file(), with: importer)
        let next = try #require(after.value)
        #expect(next.staged.count == 1)
        let relaunched = next.importer()
        #expect(await relaunched.removeLeftovers().map(\.title) == (step == .saved ? [] : ["Talk"]))
        #expect(await relaunched.removeLeftovers().map(\.title) == [], "told once")
        #expect(next.staged == [])
        #expect(try await next.library().recordings().count == (step == .saved ? 1 : 0))
        #expect(next.audio.count == (step == .saved ? 1 : 0))
    }

    @Test(arguments: saving, [true, false]) func stoppedWhileSaving(at step: LibraryStep, hasOthers: Bool) async throws {
        let app = app
        if hasOthers { _ = try await app.run(app.pick(Made.wav([Made.tone(seconds: 1)]), as: "Other.wav")) }
        let after = Locked<TestApp?>(nil)
        let library = app.library(hooks: LibraryHooks(cut: { reached in
            if reached == step { after.change { $0 = $0 ?? (try? TestApp(copying: app)) } }
        }))
        let importer = app.importer(library: library) { $0.open = { _ in .made(pieces: 2) } }
        _ = try await app.run(file(), with: importer)
        guard let next = after.value else { return }
        let others = hasOthers ? 1 : 0
        let titles = await next.importer().removeLeftovers().map(\.title)
        let recordings = try await next.library().recordings()
        #expect(recordings.count == others + (titles.isEmpty ? 1 : 0), "either saved or told")
        #expect(titles.isEmpty || titles == ["Talk"])
        #expect(next.audio.count == recordings.count, "\(next.audio)")
        #expect(next.staged == [])
    }

    // MARK: The staging folder

    @Test func otherThingsInTheStagingFolder() async throws {
        let outside = app.base.appendingPathComponent("precious"), manager = FileManager.default
        try manager.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: outside.appendingPathComponent("import.json"))
        let staging = app.directories.importStaging
        try manager.createDirectory(at: staging.appendingPathComponent("broken"), withIntermediateDirectories: true)
        try Data("{".utf8).write(to: staging.appendingPathComponent("broken/import.json"))
        try manager.createSymbolicLink(at: staging.appendingPathComponent("link"), withDestinationURL: outside)
        try manager.createSymbolicLink(at: staging.appendingPathComponent("broken/link"), withDestinationURL: outside)
        try Data().write(to: staging.appendingPathComponent("file"))
        #expect(await app.importer().removeLeftovers().map(\.title) == [])
        #expect(app.staged == [])
        #expect(manager.fileExists(atPath: outside.appendingPathComponent("import.json").path))
    }

    /// Somebody put a link in its place: what it points at is not the app's.
    @Test func aStagingFolderThatIsALink() async throws {
        let outside = app.base.appendingPathComponent("precious"), manager = FileManager.default
        try manager.createDirectory(at: outside.appendingPathComponent("keep"), withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: app.directories.importStaging, withDestinationURL: outside)
        #expect(await app.importer().removeLeftovers().map(\.title) == [])
        #expect(manager.fileExists(atPath: outside.appendingPathComponent("keep").path))
    }

    @Test func theInbox() async throws {
        let importer = app.importer()
        let inbox = try await importer.makeInbox()
        let copy = inbox.appendingPathComponent("Film.mov")
        try Data(contentsOf: app.pick(fixture: "video.mp4")).write(to: copy)
        #expect(try await app.run(copy, with: importer).title == "Film")
        #expect(FileManager.default.fileExists(atPath: copy.path), "the caller's to remove")
        await importer.removeInbox(app.picked(""))
        #expect(FileManager.default.fileExists(atPath: app.picked("").path), "only an inbox is removed")
        await importer.removeInbox(inbox)
        #expect(app.staged == [])
        _ = try await importer.makeInbox()
        #expect(await app.importer().removeLeftovers().map(\.title) == [])
        #expect(app.staged == [])
    }

    /// The library cannot be read now, so nobody knows which were saved.
    @Test func leftoversStayWhileTheLibraryCannotBeAsked() async throws {
        let id = ImportID()
        _ = try StagingFolder(url: app.directories.importStaging).make(.init(id: id, title: "Talk"))
        #expect(await app.importer(library: BrokenLibrary()).removeLeftovers().map(\.title) == [])
        #expect(app.staged.count == 1)
        #expect(await app.importer().removeLeftovers().map(\.title) == ["Talk"])
    }

    /// As before the first unlock after a restart.
    @Test func aNoteThatCannotBeReadNowIsKept() async throws {
        let id = ImportID(), staging = StagingFolder(url: app.directories.importStaging)
        let note = try staging.make(.init(id: id, title: "Talk")).appendingPathComponent(StagingFolder.noteName).path
        chmod(note, 0)
        #expect(await app.importer().removeLeftovers().map(\.title) == [])
        chmod(note, 0o600)
        #expect(await app.importer().removeLeftovers().map(\.title) == ["Talk"])
        #expect(app.staged == [])
    }

    @Test func aSaveThatFails() async throws {
        let importer = app.importer(library: BrokenLibrary()) { $0.open = { _ in .made(pieces: 2) } }
        guard case .saveFailed = await app.failure(try file(), with: importer) else { return #expect(Bool(false)) }
    }
}

private struct BrokenLibrary: FinishedImportSink {
    func commit(_ finished: FinishedImport) async throws -> Recording { throw Nothing() }
    func recording(importedAs id: ImportID) async throws -> Recording? { throw Nothing() }
    func forgetUnfinishedImport(_ id: ImportID) async throws { throw Nothing() }
}
