import AVCore
import AVEncoding
import Foundation

/// The models in memory. Tests put their own in their place.
protocol LoadedSpeakerModel: Sendable {
    /// Nothing of it runs any more when it returns, also after a cancellation.
    func turns(
        in audio: SpeechSamples, speakers: Int?, phrases: [Range<TimeInterval>], progress: @escaping @Sendable (Double) -> Void
    ) async throws -> [SpeakerTurn]
}

/// An engine that runs on models the user has downloaded.
struct DownloadedEngine: SpeakerEngine {
    let model: String
    let requestedCompute: String
    /// Everything it reads. The first is the one people choose, and gives the revision.
    let downloads: [ModelID]
    let setup: any ModelSetupService
    let decoder: any AudioFileDecoding
    /// Gets the folders of `downloads`, in their order. Can block for long.
    let open: @Sendable ([URL]) throws -> any LoadedSpeakerModel

    func revision() async -> String { await setup.models().first { $0.id == downloads[0] }?.revision ?? "" }

    func isReady() async -> Bool {
        for download in downloads { guard await setup.state(of: download).isUsable else { return false } }
        return true
    }

    func isReadyOnceChecked() async -> Bool {
        for download in downloads where await setup.state(of: download) == .verifying {
            for await state in await setup.stateStream(of: download) where state != .verifying { break }
        }
        return await isReady()
    }

    func turns(
        in audio: URL, speakers: Int?, phrases: [Range<TimeInterval>], progress: @escaping @Sendable (Double) -> Void
    ) async throws -> [SpeakerTurn] {
        let samples = try SpeechSamples(decoder.openReader(for: audio))
        defer { samples.close() }
        guard samples.sampleCount > 0 else { return [] }
        var files: [ModelReservation] = []
        let result: Result<[SpeakerTurn], any Error>
        do {
            for download in downloads {
                guard let reserved = await setup.reserve(download) else {
                    try Task.checkCancellation()
                    throw SpeakerEngineError.notInstalled
                }
                files.append(reserved)
            }
            result = .success(try await find(in: samples, with: files, speakers, phrases, progress))
        } catch { result = .failure(error) }
        // The models have left memory with `find`, however it ended.
        for held in files { await setup.release(held) }
        return try result.get()
    }

    private func find(
        in samples: SpeechSamples, with files: [ModelReservation], _ speakers: Int?, _ phrases: [Range<TimeInterval>],
        _ progress: @escaping @Sendable (Double) -> Void
    ) async throws -> [SpeakerTurn] {
        try Task.checkCancellation()
        let runtime = try await load(from: files.map(\.folder))
        for held in files { await setup.finishedLoading(held) }
        try Task.checkCancellation()
        do {
            return try await runtime.turns(in: samples, speakers: speakers, phrases: phrases, progress: progress)
        } catch {
            // Whatever it says once it was told to stop.
            try Task.checkCancellation()
            throw error
        }
    }

    private func load(from folders: [URL]) async throws -> any LoadedSpeakerModel {
        try await withCheckedThrowingContinuation { continuation in
            // Not on a thread that Swift concurrency shares.
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result { try open(folders) }) }
        }
    }
}
