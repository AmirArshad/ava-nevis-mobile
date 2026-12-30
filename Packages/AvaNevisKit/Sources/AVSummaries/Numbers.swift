import Foundation

/// The numbers of a text, in digits and in words: "Q2" is "the second quarter", "2,400" is "two
/// thousand four hundred", ۱۲۰ is صد و بیست.
///
/// Many small number words mean something else as well: "one of them", "a second look", the French
/// "neuf". They bear out a digit, but claim nothing themselves. Neither does a bare "hundred".
struct Numbers {
    /// One number, or several ways to read it.
    struct Entry: Hashable {
        /// "2.400" is 2400 to a German and 2.4 to others. One of them is meant.
        var readings: Set<Decimal>
        /// Said one after the other, and one number only perhaps: "twenty twenty-seven", "1.50". Hour
        /// and minutes of a time, and only the hour of "9:00".
        var parts: [Decimal] = []
        /// What a single number can come from, besides the readings: the day of "15.05.", the 3 of "3.5".
        var pieces: Set<Decimal> = []
        /// The "thousand" of "two thousand". Then the readings have it in them.
        var scales: Set<Decimal> = []
        /// The 62 of "62" in digits, and that of "62,000".
        var plain: Decimal?
        var thousands: Decimal?
        /// Has to be in the transcript.
        var isClaim: Bool
    }

    /// Written words up to this are everyday words, and counts that a summary makes itself.
    static let greatestEverydayWord: Decimal = 12

    let entries: [Entry]
    private let language: String
    private let values: Set<Decimal>
    private let pieces: Set<Decimal>
    private let parts: Set<[Decimal]>
    /// The "thousand" and "million" that were said.
    private let scales: Set<Decimal>
    /// The single numbers in digits, when there is one such as "68,000" as well.
    private let plain: Set<Decimal>

    /// Without words for a language only digits count.
    init(in text: String, language: String) {
        self.language = language
        entries = NumberReader(words: NumberWords.of(language)).entries(NumberToken.all(in: text))
        values = entries.reduce(into: []) { $0.formUnion($1.readings) }
        pieces = entries.reduce(into: []) { $0.formUnion($1.pieces); $0.formUnion($1.parts) }
        parts = Set(entries.map(\.parts))
        scales = entries.reduce(into: []) { $0.formUnion($1.scales) }
        plain = entries.contains { $0.thousands != nil } ? Set(entries.compactMap(\.plain)) : []
    }

    /// Whether every number that `line` claims is among these.
    /// - Parameter whole: the 5 of "3.5" is none of them.
    func cover(_ line: String, whole: Bool = false) -> Bool {
        Numbers(in: line, language: language).entries.allSatisfy { claim in
            guard claim.isClaim, values.isDisjoint(with: claim.readings) else { return true }
            if !claim.scales.isEmpty { return isShortened(claim) }
            // "Neuf heures quinze" is 9:15, but "9:45" is not 9:00.
            // The day and month of a whole date are "15.05." too.
            if !claim.parts.isEmpty { return parts.contains { $0 == claim.parts || $0.count > 2 && $0.starts(with: claim.parts) } || values.isSuperset(of: claim.parts) }
            // "68,000. We planned 62."
            if let thousands = claim.thousands, plain.contains(thousands) { return true }
            return !whole && claim.pieces.isEmpty && !pieces.isDisjoint(with: claim.readings)
        }
    }

    /// People say "nineteen thousand four hundred, and the limit was seventeen". Only when the line
    /// has the word "thousand": with "17,000" this let a wrong one through that was found before.
    private func isShortened(_ claim: Entry) -> Bool {
        claim.scales.count == 1 && claim.scales.isSubset(of: scales) && claim.readings.contains { values.contains($0 / claim.scales.first!) }
    }
}

/// A text cut up for `NumberReader`.
enum NumberToken: Hashable {
    /// Lower case, without accents.
    case word(String)
    /// `minutes` of "9:30".
    case digits(groups: [String], separator: Character?, minutes: String?)
    /// The letter of "412k".
    case scale(Decimal)
    /// A mark that ends a number.
    case stop

    static func folded(_ text: String) -> String {
        var folded = String.UnicodeScalarView()
        for scalar in text.lowercased().folding(options: .diacriticInsensitive, locale: nil).unicodeScalars {
            switch scalar {
            case "ß": folded.append(contentsOf: "ss".unicodeScalars)
            case "ي", "ى": folded.append("ی")
            case "ك": folded.append("ک")
            // Joins the parts of a Persian word. To Swift it is a part of the letter before it.
            case "\u{200C}": folded.append("-")
            default: folded.append(scalar)
            }
        }
        return String(folded)
    }

    private static let separators: Set<Character> = [".", ",", "'", "’", "٬", "٫", " ", "\u{A0}", "\u{202F}"]
    private static let shortScales: [String: Decimal] = ["k": 1000, "m": 1_000_000, "mn": 1_000_000, "bn": 1_000_000_000]

    static func all(in text: String) -> [NumberToken] {
        let characters = Array(folded(text))
        var tokens: [NumberToken] = []
        var index = 0
        func isDigit(_ index: Int) -> Bool { index < characters.count && characters[index].wholeNumberValue.map { $0 < 10 } == true }
        /// "٤" and "4" are one number.
        func run() -> String {
            var run = ""
            while isDigit(index) {
                run += String(characters[index].wholeNumberValue!)
                index += 1
            }
            return run
        }
        while index < characters.count {
            let character = characters[index]
            if isDigit(index) {
                var groups = [run()]
                var separator: Character?
                while index < characters.count, separators.contains(characters[index]), separator == nil || characters[index] == separator || groups.last!.count == 3,
                      isDigit(index + 1) {
                    // "2 400" is one number, "12 30" is not.
                    if characters[index].isWhitespace {
                        guard groups[0].count <= 3, isDigit(index + 2), isDigit(index + 3), !isDigit(index + 4) else { break }
                    }
                    separator = characters[index]
                    index += 1
                    groups.append(run())
                }
                var minutes: String?
                if groups.count == 1, groups[0].count <= 2, index < characters.count, characters[index] == ":", isDigit(index + 1), isDigit(index + 2), !isDigit(index + 3) {
                    index += 1
                    minutes = run()
                }
                tokens.append(.digits(groups: groups, separator: separator, minutes: minutes))
                var letters = ""
                var end = index
                while end < characters.count, characters[end].isLetter {
                    letters.append(characters[end])
                    end += 1
                }
                if let scale = shortScales[letters] {
                    tokens.append(.scale(scale))
                    index = end
                }
            } else if character.isLetter {
                var word = ""
                while index < characters.count, characters[index].isLetter {
                    word.append(characters[index])
                    index += 1
                }
                tokens.append(.word(word))
            } else {
                // "twenty-one" and "l’onze" go on.
                if !character.isWhitespace, !"-'’\u{2011}".contains(character), tokens.last != .stop { tokens.append(.stop) }
                index += 1
            }
        }
        return tokens
    }
}

/// Puts number words and digits together.
struct NumberReader {
    let words: NumberWords?

    func entries(_ tokens: [NumberToken]) -> [Numbers.Entry] {
        var entries: [Numbers.Entry] = []
        /// Where the last entry ended, and its value when it was a plain number word.
        var last: (end: Int, value: Decimal)?
        var index = 0
        while index < tokens.count {
            if case .digits(let groups, let separator, let minutes) = tokens[index] {
                index += 1
                var scale: Decimal?
                // "17m" can be metres.
                let isPerhapsMetres = index < tokens.count && tokens[index] == .scale(1_000_000)
                // It belongs to this number and is none of its own. "5 mil millones" has two.
                while index < tokens.count, let found = self.scale(tokens, index), found > scale ?? 0 {
                    scale = (scale ?? 1) * found
                    index += 1
                }
                var entry = Self.entry(groups, separator, minutes, scale)
                if isPerhapsMetres { entry.pieces = Self.entry(groups, separator, nil, nil).readings }
                entries.append(entry)
                continue
            }
            if let (minute, hour, end) = clock(tokens, index) {
                entries.append(hour.isEmpty ? Numbers.Entry(readings: [minute], isClaim: false) : Numbers.Entry(readings: [], parts: hour + [minute], isClaim: false))
                index = end
                continue
            }
            guard let found = number(tokens, index) else {
                index += 1
                continue
            }
            var entry = Numbers.Entry(readings: found.shortened.map { [found.value, $0] } ?? [found.value], scales: found.scales, isClaim: !found.isBare && found.value > Numbers.greatestEverydayWord)
            if let last, last.end == index, words?.readsPairs == true, last.value >= 1, last.value < 100, found.value >= 10, found.value < 100 {
                // "twenty twenty-seven", "one fifty", "eight forty".
                let pair = last.value * 100 + found.value
                entry = Numbers.Entry(readings: [pair, last.value + found.value / 100], parts: [last.value, found.value], isClaim: true)
                entries.removeLast()
            }
            entries.append(entry)
            // "Nine and a half" can be a time.
            if found.value != found.value.whole { entries.append(Numbers.Entry(readings: [found.value.whole], isClaim: false)) }
            last = entry.parts.isEmpty && !found.isBare ? (found.end, found.value) : nil
            index = found.end
        }
        return entries
    }

    // MARK: Digits

    private func scale(_ tokens: [NumberToken], _ index: Int) -> Decimal? {
        if case .scale(let scale) = tokens[index] { return scale }
        if case .scale(let scale)? = meaning(tokens, index) { return scale }
        return nil
    }

    private static func entry(_ groups: [String], _ separator: Character?, _ minutes: String?, _ scale: Decimal?) -> Numbers.Entry {
        func value(_ text: String) -> Decimal? { Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")) }
        /// "10:00" says no more than "ten o'clock".
        func parts(_ groups: [String]) -> [Decimal] { (groups.last == "00" ? groups.dropLast() : groups).compactMap(value) }
        if let minutes { return Numbers.Entry(readings: [], parts: parts([groups[0], minutes]), isClaim: true) }
        var readings: Set<Decimal> = []
        if groups.count == 1 || groups.dropFirst().allSatisfy({ $0.count == 3 }), let whole = value(groups.joined()) { readings.insert(whole) }
        let isDate = groups.count > 2 && readings.isEmpty
        // Nobody writes 340 as "340.000".
        if groups.count > 1, !isDate || groups.last!.count != 4, separator?.isWhitespace == false, groups.last != "000",
           let broken = value(groups.dropLast().joined() + "." + groups.last!) { readings.insert(broken) }
        if let scale { return Numbers.Entry(readings: Set(readings.map { $0 * scale }), scales: [scale], isClaim: true) }
        // "1.50" is also "one euro fifty", and "8.40" a time.
        if isDate || groups.count == 2 && groups[1].count == 2 { return Numbers.Entry(readings: readings, parts: parts(groups), isClaim: true) }
        // "3.5" can be "three and a half".
        let isBroken = groups.count == 2 && groups[1].count == 1
        return Numbers.Entry(
            readings: readings, pieces: isBroken ? Set(groups.prefix(1).compactMap(value)) : [],
            plain: groups.count == 1 ? value(groups[0]) : nil, thousands: groups.count == 2 && groups[1] == "000" ? value(groups[0]) : nil, isClaim: true
        )
    }

    // MARK: Words

    private func meaning(_ tokens: [NumberToken], _ index: Int) -> NumberWords.Meaning? {
        guard index >= 0, index < tokens.count, case .word(let word) = tokens[index] else { return nil }
        func neighbour(_ index: Int) -> String? {
            if index >= 0, index < tokens.count, case .word(let word) = tokens[index] { word } else { nil }
        }
        return words?.meaning(of: word, after: neighbour(index - 1), before: neighbour(index + 1))
    }

    /// "Half past nine" is 9 and 30, "halb zehn" and "half tien" as well, and so is "neuf heures et demie".
    private func clock(_ tokens: [NumberToken], _ index: Int) -> (minute: Decimal, hour: [Decimal], end: Int)? {
        guard let words, case .half? = meaning(tokens, index) else { return nil }
        if meaning(tokens, index - 1) == .and || meaning(tokens, index - 2) == .and && half(tokens, index - 1) != nil { return (30, [], index + 1) }
        guard let style = words.halfHour else { return nil }
        var next = index + 1
        if style == .past {
            guard next < tokens.count, tokens[next] == .word("past") else { return nil }
            next += 1
        }
        let hour: Decimal
        if case .digits(let groups, _, nil)? = next < tokens.count ? tokens[next] : nil, groups.count == 1, let value = Decimal(string: groups[0]) {
            hour = value
            next += 1
        } else if let found = number(tokens, next) {
            hour = found.value
            next = found.end
        } else { return nil }
        guard hour >= 1, hour <= 12 else { return nil }
        return (30, style == .past ? [hour] : [hour == 1 ? 12 : hour - 1], next)
    }

    private struct Found {
        var value: Decimal
        var end: Int
        /// Only "hundred" or "thousand", which is often just "many".
        var isBare: Bool
        var scales: Set<Decimal> = []
        /// "Two million and a hundred", when that is 2,100,000.
        var shortened: Decimal?
    }

    /// The number that begins at `start`.
    private func number(_ tokens: [NumberToken], _ start: Int) -> Found? {
        guard let words else { return nil }
        /// What is above the last "thousand" or "million", and below it.
        var total: Decimal = 0, current: Decimal?
        var lastScale: Decimal?
        var scales: Set<Decimal> = []
        /// The next number has to be smaller: 100 after "two hundred", 10 after "twenty".
        var room: Decimal = 0
        var isBare = true
        var index = start
        /// Where the number would end if what came after `lastScale` belongs to another one.
        var endBeforeCurrent = start
        var isAfterAnd = false
        /// The number word before this one.
        var previous: Decimal?

        scan: while index < tokens.count, let meaning = meaning(tokens, index) {
            switch meaning {
            case .number(let value):
                if let before = current {
                    if words.isFourTwenties, previous == 4, value == 20, !isAfterAnd {
                        // Also behind a hundred.
                        current = before - 4 + 80
                        room = 20
                    } else if words.saysUnitsFirst, isAfterAnd, before >= 1, before < 10, value >= 20, value < 100 {
                        current = value + before
                        room = 0
                    } else {
                        guard value > 0, value < room else { break scan }
                        current = before + value
                        room = words.room(after: value)
                    }
                } else {
                    guard lastScale.map({ value < $0 && value > 0 }) ?? true else { break scan }
                    current = value
                    room = words.room(after: value)
                }
                isBare = false
                previous = value
            case .hundred:
                if let before = current {
                    guard before >= 1, before < 100, room != 100 else { break scan }
                    current = before * 100
                } else {
                    current = 100
                }
                room = 100
            case .scale(let scale):
                if let last = lastScale, scale >= last {
                    // "Mil millones" is one number, "two thousand five thousand" are two.
                    guard scale > last else {
                        current = nil
                        index = endBeforeCurrent
                        break scan
                    }
                    total = (total + (current ?? 0)) * scale
                } else {
                    total += (current ?? 1) * scale
                }
                current = nil
                lastScale = scale
                scales.insert(scale)
                endBeforeCurrent = index + 1
            case .and:
                guard index > start, !isAfterAnd else { break scan }
                if half(tokens, index + 1) != nil { break scan }
                switch self.meaning(tokens, index + 1) {
                case .number(let next)?: guard words.joins(next, after: current, room: room) else { break scan }
                case .hundred?: guard current == nil else { break scan }
                default: break scan
                }
                isAfterAnd = true
                index += 1
                continue scan
            case .point, .half: break scan
            }
            if case .number = meaning {} else { previous = nil }
            isAfterAnd = false
            index += 1
        }
        guard index > start, current != nil || lastScale != nil else { return nil }
        var value = total + (current ?? 0)

        // What stands behind the point, and then perhaps "million".
        var hasFraction = false
        if meaning(tokens, index) == .point {
            var digits = "", next = index + 1
            while case .number(let digit)? = meaning(tokens, next), digit < 100 {
                digits += "\(digit)"
                next += 1
            }
            if let fraction = Decimal(string: "0." + digits), !digits.isEmpty {
                value += fraction
                index = next
                hasFraction = true
            }
        } else if meaning(tokens, index) == .and, let end = half(tokens, index + 1) {
            value += 0.5
            // The half is left for `clock`: "nine and a half" can be a time.
            if case .scale(let scale)? = meaning(tokens, end) {
                return Found(value: value * scale, end: end + 1, isBare: false, scales: [scale])
            }
            return Found(value: value, end: end - 1, isBare: false)
        }
        if hasFraction || value != value.whole, case .scale(let scale)? = meaning(tokens, index) {
            value *= scale
            scales.insert(scale)
            index += 1
        }
        return Found(
            value: value, end: index, isBare: isBare, scales: scales,
            shortened: words.leavesOutThousands && lastScale == 1_000_000 && value == total + (current ?? 0) ? current.map { total + $0 * 1000 } : nil
        )
    }

    /// Behind the half of "and a half".
    private func half(_ tokens: [NumberToken], _ index: Int) -> Int? {
        if meaning(tokens, index) == .half { return index + 1 }
        guard index < tokens.count, case .word(let article) = tokens[index], ["a", "een", "ein", "un", "une"].contains(article) else { return nil }
        return meaning(tokens, index + 1) == .half ? index + 2 : nil
    }
}

private extension Decimal {
    var whole: Decimal {
        var result = Decimal(), value = self
        NSDecimalRound(&result, &value, 0, .down)
        return result
    }
}
