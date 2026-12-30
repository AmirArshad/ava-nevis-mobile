#if BACKGROUND_TRIAL
import AVCore
import Foundation

/// The speaker engines of the background trial. See `TrialEngine`. Each round loads its model, as the app does.
public enum SpeakerTrial {
    public static func engines(models: any ModelSetupService, decoder: any AudioFileDecoding, audio: URL) -> [TrialEngine] {
        [("Speakers: Community-1", DownloadedEngine.communityOne(setup: models, decoder: decoder) as any SpeakerEngine),
         ("Speakers: Nemotron", DownloadedEngine.nemotron(setup: models, decoder: decoder))].map { name, engine in
            TrialEngine(
                name: name,
                missing: { await engine.readiness() == .ready ? nil : "not set up" },
                round: {
                    let turns = try await engine.turns(in: audio, speakers: nil, phrases: []) { _ in }
                    let voices = Set(turns.map(\.voice)).count
                    return "\(voices) voices, \(turns.count) turns"
                }
            )
        }
    }
}
#endif
