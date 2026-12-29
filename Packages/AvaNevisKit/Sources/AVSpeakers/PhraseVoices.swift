import AVCore
import Foundation

/// Puts right who said a phrase, by what its voice sounds like.
///
/// The engine looks for changes of speaker in windows of ten seconds. When two people take
/// short turns, such as one repeating what the other says, it often hears one voice there. The
/// transcript knows where each phrase begins and ends, and one phrase alone is easy to tell
/// apart. Pure: the sounds come in as numbers and only times and voices leave.
enum PhraseVoices {
    /// A shorter phrase says too little about a voice.
    static let shortest: TimeInterval = 0.5
    /// From this length on a phrase shapes what a speaker sounds like.
    static let telling: TimeInterval = 1
    /// How much closer a phrase must be to one speaker than to the next, as a difference of
    /// cosines. Below it the engine's own answer stands. Tried on one call-and-repeat recording
    /// and on 10 minutes of each of four public meetings (AMI), near and far microphone.
    static let margin = 0.1
    /// From this share on, a phrase in which two speak at once is left alone: it is not one
    /// voice, and words nobody can be sure about get no speaker.
    static let together = 0.5

    /// The phrases worth listening to, in order, none over another and all inside the audio.
    static func usable(_ phrases: [Range<TimeInterval>], duration: TimeInterval) -> [Range<TimeInterval>] {
        var end: TimeInterval = 0
        return phrases.compactMap { phrase in
            guard phrase.lowerBound.isFinite, phrase.upperBound.isFinite else { return nil }
            let from = max(end, phrase.lowerBound), to = min(duration, phrase.upperBound)
            guard to - from >= shortest else { return nil }
            end = to
            return from..<to
        }
    }

    /// - Parameter sounds: one for each phrase.
    /// - Parameter brief: turns of the engine that are shorter stay as they are.
    static func corrected(
        _ turns: [SpeakerTurn], phrases: [Range<TimeInterval>], sounds: [[Float]], keepingTurnsUnder brief: TimeInterval = 0
    ) -> [SpeakerTurn] {
        guard phrases.count == sounds.count, Set(turns.map(\.voice)).count > 1 else { return turns }
        let heard = zip(phrases, sounds).compactMap { phrase, sound in unit(sound.map(Double.init)).map { (phrase: phrase, sound: $0) } }
        guard let size = heard.first?.sound.count, heard.allSatisfy({ $0.sound.count == size }) else { return turns }

        let engine = answers(turns, heard.map(\.phrase))
        var choices: [(voice: Int, isClear: Bool)?] = engine.map { $0.main.map { ($0, true) } }
        let voices = Set(choices.compactMap { $0?.voice }).sorted()
        guard voices.count > 1 else { return turns }
        // Each round learns the speakers from the phrases that are clear, and then asks again.
        for _ in 0..<10 {
            var speakers: [(voice: Int, sound: [Double])] = []
            for voice in voices {
                let own = heard.indices.filter { choices[$0]?.voice == voice }
                let best = own.filter { choices[$0]?.isClear == true && length(heard[$0].phrase) >= telling }
                var sum = [Double](repeating: 0, count: size)
                for index in best.isEmpty ? own : best {
                    let weight = length(heard[index].phrase)
                    for place in 0..<size { sum[place] += weight * heard[index].sound[place] }
                }
                // Nothing is left of one of them: this is no ground to correct anything.
                guard let sound = unit(sum) else { return turns }
                speakers.append((voice, sound))
            }
            let next = heard.map { phrase in
                let ranked = speakers.map { (voice: $0.voice, likeness: zip($0.sound, phrase.sound).reduce(0) { $0 + $1.0 * $1.1 }) }
                    .sorted { ($0.likeness, $1.voice) > ($1.likeness, $0.voice) }
                return (voice: ranked[0].voice, isClear: ranked[0].likeness - ranked[1].likeness >= margin)
            }
            let isSettled = zip(choices, next).allSatisfy { $0?.voice == $1.voice }
            choices = next
            if isSettled { break }
        }
        let clear: [SpeakerTurn] = heard.indices.compactMap { index in
            guard let choice = choices[index], choice.isClear, engine[index].together < together else { return nil }
            return SpeakerTurn(start: heard[index].phrase.lowerBound, end: heard[index].phrase.upperBound, voice: choice.voice)
        }
        let kept = joined(turns.filter { $0.end - $0.start < brief })
        return replacing(turns, with: clear.flatMap { rest(of: $0, without: kept) })
    }

    private static func length(_ phrase: Range<TimeInterval>) -> TimeInterval { phrase.upperBound - phrase.lowerBound }

    private static func unit(_ sound: [Double]) -> [Double]? {
        let length = sound.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return length.isFinite && length > 0 ? sound.map { $0 / length } : nil
    }

    /// Who speaks longest in each phrase, as the engine has it, and in what share of it more than one does.
    private static func answers(_ turns: [SpeakerTurn], _ phrases: [Range<TimeInterval>]) -> [(main: Int?, together: Double)] {
        let turns = turns.sorted { $0.start < $1.start }
        var waiting = turns[...]
        var open: [SpeakerTurn] = []
        return phrases.map { phrase in
            open.removeAll { $0.end <= phrase.lowerBound }
            while let turn = waiting.first, turn.start < phrase.upperBound {
                waiting.removeFirst()
                if turn.end > phrase.lowerBound { open.append(turn) }
            }
            var times: [Int: TimeInterval] = [:]
            for turn in open { times[turn.voice, default: 0] += min(turn.end, phrase.upperBound) - max(turn.start, phrase.lowerBound) }
            let edges = ([phrase.lowerBound, phrase.upperBound] + open.flatMap { [$0.start, $0.end] }).filter { phrase.contains($0) || $0 == phrase.upperBound }.sorted()
            let shared = zip(edges, edges.dropFirst()).reduce(0) { sum, part in
                Set(open.filter { $0.start < part.1 && $0.end > part.0 }.map(\.voice)).count > 1 ? sum + part.1 - part.0 : sum
            }
            return (times.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key, shared / length(phrase))
        }
    }

    /// In the time of a clear phrase only its own voice speaks. `clear` is in order.
    private static func replacing(_ turns: [SpeakerTurn], with clear: [SpeakerTurn]) -> [SpeakerTurn] {
        let taken = clear.map { $0.start..<$0.end }
        let result = clear + turns.flatMap { rest(of: $0, without: taken) }
        // Pieces of one voice that touch are one turn again.
        var joined: [SpeakerTurn] = []
        var last: [Int: Int] = [:]
        for turn in result.sorted(by: { ($0.start, $0.end, $0.voice) < ($1.start, $1.end, $1.voice) }) {
            if let index = last[turn.voice], turn.start - joined[index].end < 0.001 {
                joined[index].end = max(joined[index].end, turn.end)
            } else {
                last[turn.voice] = joined.count
                joined.append(turn)
            }
        }
        return joined
    }

    /// What is left of a turn outside `times`, which are in order and not over each other.
    private static func rest(of turn: SpeakerTurn, without times: [Range<TimeInterval>]) -> [SpeakerTurn] {
        var result: [SpeakerTurn] = []
        var start = turn.start
        var low = 0, high = times.count
        while low < high {
            let middle = (low + high) / 2
            if times[middle].upperBound > start { high = middle } else { low = middle + 1 }
        }
        for time in times[low...] {
            guard time.lowerBound < turn.end else { break }
            if time.lowerBound > start { result.append(SpeakerTurn(start: start, end: time.lowerBound, voice: turn.voice)) }
            start = max(start, time.upperBound)
        }
        if start < turn.end { result.append(SpeakerTurn(start: start, end: turn.end, voice: turn.voice)) }
        return result
    }

    /// The times of these turns, in order and joined where they lie over each other.
    private static func joined(_ turns: [SpeakerTurn]) -> [Range<TimeInterval>] {
        turns.sorted { $0.start < $1.start }.reduce(into: []) { times, turn in
            if let last = times.last, turn.start <= last.upperBound {
                times[times.count - 1] = last.lowerBound..<max(last.upperBound, turn.end)
            } else {
                times.append(turn.start..<turn.end)
            }
        }
    }
}
