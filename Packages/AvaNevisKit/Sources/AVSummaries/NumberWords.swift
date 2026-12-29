import Foundation

/// The number words of a language, and how it puts them together. All words as
/// `NumberToken.folded` leaves them.
struct NumberWords: Sendable {
    enum Meaning: Hashable, Sendable {
        case number(Decimal)
        case hundred
        case scale(Decimal)
        case and
        /// "Two point four", "zwei Komma vier".
        case point
        case half
    }

    enum HalfHour: Sendable {
        /// "Half past nine".
        case past
        /// "Halb zehn" is half past nine.
        case before
    }

    private enum Kind: String { case en, de, fr, es, nl, fa }

    private let kind: Kind
    private let words: [String: Meaning]

    static func of(_ language: String) -> NumberWords? {
        Locale(identifier: language).language.languageCode.flatMap { Kind(rawValue: $0.identifier) }.flatMap { all[$0] }
    }

    // MARK: How a number is put together

    /// "Twenty twenty-seven", "one fifty".
    var readsPairs: Bool { kind == .en }
    /// "Quatre-vingt".
    var isFourTwenties: Bool { kind == .fr }
    /// "Five million and two hundred" is 5,200,000 in spoken Persian.
    var leavesOutThousands: Bool { kind == .fa }
    /// "Ein und zwanzig", in one word or in three.
    var saysUnitsFirst: Bool { kind == .de || kind == .nl }
    var halfHour: HalfHour? {
        switch kind {
        case .en: .past
        case .de, .nl: .before
        case .fr, .es, .fa: nil
        }
    }

    /// What can follow has to be smaller than this. 0 when nothing can.
    func room(after value: Decimal) -> Decimal {
        func isMultiple(_ of: Int) -> Bool { value > 0 && NSDecimalNumber(decimal: value).intValue % of == 0 && value == Decimal(NSDecimalNumber(decimal: value).intValue) }
        if isMultiple(1000) { return 1000 }
        if isMultiple(100) { return 100 }
        guard !saysUnitsFirst, isMultiple(10) else { return 0 }
        // "Dix-sept".
        if value == 10 { return kind == .fr ? 10 : 0 }
        // "Soixante-dix".
        return kind == .fr && value == 60 ? 20 : 10
    }

    /// Whether an "and" between them makes one number of them.
    func joins(_ next: Decimal, after current: Decimal?, room: Decimal) -> Bool {
        guard next > 0 else { return false }
        // "A thousand and five".
        guard let current else { return true }
        switch kind {
        case .en: return room >= 100 && next < room
        case .de, .nl: return room >= 100 && next < room || current < 10 && next >= 20 && next < 100
        case .fr: return room < 100 && (next == 1 || next == 11)
        case .es: return room == 10 && next < 10
        case .fa: return next < room
        }
    }

    // MARK: One word

    func meaning(of word: String, after previous: String?, before next: String?) -> Meaning? {
        switch (kind, word) {
        // "Pour cent" and "por ciento" are no hundred.
        case (.fr, "cent") where previous == "pour", (.es, "ciento") where previous == "por", (.es, "cien") where previous == "por": return nil
        // The usual meaning of this word is "no".
        case (.fa, "نه"):
            let isNine = previous == "ساعت" || previous == "و" || next.map(Self.persianMeasures.contains) == true
            return isNine ? .number(9) : nil
        default: break
        }
        if let known = words[word] { return known }
        switch kind {
        case .en, .es: return nil
        case .de: return Self.germanic(word, words: words, hundred: "hundert", thousand: "tausend", and: "und", half: "einhalb", endings: Self.germanEndings).map(Meaning.number)
        case .nl: return Self.germanic(word, words: words, hundred: "honderd", thousand: "duizend", and: "en", half: "eneenhalf", endings: ["ste", "de"]).map(Meaning.number)
        case .fr:
            guard word.hasSuffix("ieme") || word.hasSuffix("iemes"), let end = word.range(of: "ieme", options: .backwards)?.lowerBound else { return nil }
            let stem = String(word[..<end])
            for word in [stem, stem + "e"] { if case .number? = words[word] { return words[word] } }
            return nil
        case .fa:
            // "The seventeenth", "it is sixty", "twenty of them".
            for ending in ["مین", "م", "ه", "تا"] where word.count > ending.count + 1 && word.hasSuffix(ending) {
                let stem = String(word.dropLast(ending.count))
                if words[stem] == .hundred { return .hundred }
                if case .number(let value)? = words[stem], ending != "ه" || value > 12 { return .number(value) }
            }
            return nil
        }
    }

    private static let persianMeasures: Set<String> = [
        "صبح", "شب", "نفر", "روز", "ماه", "سال", "هفته", "ساعت", "دقیقه", "درصد", "هزار", "میلیون", "میلیارد", "تا", "تومان", "تومن",
    ]
    private static let germanEndings = ["st", "t"].flatMap { stem in ["e", "en", "er", "es", "em"].map { stem + $0 } }

    /// "Zweitausendsiebenundzwanzig", "drieëntwintigste": German and Dutch write a number in one word.
    private static func germanic(
        _ word: String, words: [String: Meaning], hundred: String, thousand: String, and: String, half: String, endings: [String]
    ) -> Decimal? {
        func small(_ text: Substring) -> Decimal? {
            if case .number(let value)? = words[String(text)] { return value }
            // "Siebenundzwanzig".
            for length in 2..<min(7, max(2, text.count)) {
                let unit = text.prefix(length), rest = text.dropFirst(length)
                guard rest.hasPrefix(and), case .number(let one)? = words[String(unit)], one < 10,
                      case .number(let ten)? = words[String(rest.dropFirst(and.count))], ten >= 20 else { continue }
                return ten + one
            }
            return nil
        }
        func whole(_ text: Substring, _ marks: ArraySlice<(String, Decimal)>) -> Decimal? {
            guard let (mark, factor) = marks.first else { return small(text) }
            guard let place = text.range(of: mark) else { return whole(text, marks.dropFirst()) }
            let before = text[..<place.lowerBound], after = text[place.upperBound...]
            guard let many = before.isEmpty ? 1 : whole(before, marks.dropFirst()) else { return nil }
            guard !after.isEmpty else { return many * factor }
            let rest = after.hasPrefix(and) ? whole(after.dropFirst(and.count), marks.dropFirst()) : nil
            return (rest ?? whole(after, marks.dropFirst())).map { many * factor + $0 }
        }
        let marks = [(thousand, Decimal(1000)), (hundred, Decimal(100))][...]
        if let value = whole(Substring(word), marks) { return value }
        if word.hasSuffix(half), let value = whole(word.dropLast(half.count), marks) { return value + 0.5 }
        for ending in endings where word.hasSuffix(ending) {
            if let value = whole(word.dropLast(ending.count), marks) { return value }
        }
        return nil
    }

    // MARK: The words

    /// The numbers from `first` on, one word or several with a slash each.
    private static func count(_ list: String, from first: Int, by step: Int = 1) -> [String: Meaning] {
        var result: [String: Meaning] = [:]
        for (offset, group) in list.split(separator: " ").enumerated() {
            for word in group.split(separator: "/") { result[NumberToken.folded(String(word))] = .number(Decimal(first + offset * step)) }
        }
        return result
    }

    private static func names(_ list: [String: Meaning]) -> [String: Meaning] {
        Dictionary(list.flatMap { key, value in key.split(separator: "/").map { (NumberToken.folded(String($0)), value) } }) { first, _ in first }
    }

    private static let million: Decimal = 1_000_000, billion: Decimal = 1_000_000_000

    private static let all: [Kind: NumberWords] = {
        let lists: [Kind: [[String: Meaning]]] = [
            .en: [
                count("zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen", from: 0),
                count("first second third fourth fifth sixth seventh eighth ninth tenth eleventh twelfth thirteenth fourteenth fifteenth sixteenth seventeenth eighteenth nineteenth", from: 1),
                count("twenty/twentieth thirty/thirtieth forty/fourty/fortieth fifty/fiftieth sixty/sixtieth seventy/seventieth eighty/eightieth ninety/ninetieth", from: 20, by: 10),
                names(["hundred/hundredth": .hundred, "thousand": .scale(1000), "million": .scale(million), "billion": .scale(billion), "and": .and, "point": .point, "half": .half]),
            ],
            .de: [
                count("null eins/ein/eine/einen/einem/einer/erste/ersten/erster/erstes zwei/zwo drei/dritte/dritten/dritter/drittes vier fünf sechs sieben/siebte/siebten/siebter acht/achte/achten/achter neun zehn elf zwölf dreizehn vierzehn fünfzehn sechzehn siebzehn achtzehn neunzehn", from: 0),
                count("zwanzig dreißig vierzig fünfzig sechzig siebzig achtzig neunzig", from: 20, by: 10),
                names([
                    "hundert": .hundred, "tausend": .scale(1000), "million/millionen": .scale(million), "milliarde/milliarden": .scale(billion),
                    "und": .and, "komma": .point, "halb": .half, "anderthalb/eineinhalb": .number(1.5),
                ]),
            ],
            .fr: [
                count("zéro un/une/premier/première deux/second/seconde trois quatre/quatrième cinq/cinquième six sept huit neuf/neuvième dix onze douze treize quatorze quinze seize", from: 0),
                count("vingt/vingts trente quarante cinquante soixante septante huitante/octante nonante", from: 20, by: 10),
                names([
                    "cent/cents": .hundred, "mille": .scale(1000), "million/millions": .scale(million), "milliard/milliards": .scale(billion),
                    "et": .and, "virgule": .point, "demi/demie": .half,
                ]),
            ],
            .es: [
                count("cero uno/un/una/primero/primer/primera dos/segundo/segunda tres/tercero/tercer/tercera cuatro/cuarto/cuarta cinco/quinto/quinta seis/sexto/sexta siete/séptimo/séptima ocho/octavo/octava nueve/noveno/novena diez/décimo/décima once doce trece catorce quince dieciséis diecisiete dieciocho diecinueve veinte veintiuno/veintiún/veintiuna veintidós veintitrés veinticuatro veinticinco veintiséis veintisiete veintiocho veintinueve", from: 0),
                count("treinta cuarenta cincuenta sesenta setenta ochenta noventa", from: 30, by: 10),
                count("doscientos/doscientas trescientos/trescientas cuatrocientos/cuatrocientas quinientos/quinientas seiscientos/seiscientas setecientos/setecientas ochocientos/ochocientas novecientos/novecientas", from: 200, by: 100),
                names([
                    "cien/ciento": .hundred, "mil": .scale(1000), "millón/millones": .scale(million),
                    "y": .and, "coma": .point, "medio/media": .half,
                ]),
            ],
            .nl: [
                count("nul een/één/eerste twee drie/derde vier vijf zes zeven acht/achtste negen tien elf twaalf dertien veertien vijftien zestien zeventien achttien negentien", from: 0),
                count("twintig dertig veertig vijftig zestig zeventig tachtig negentig", from: 20, by: 10),
                names([
                    "honderd": .hundred, "duizend": .scale(1000), "miljoen": .scale(million), "miljard": .scale(billion),
                    "en": .and, "komma": .point, "half": .half, "anderhalf/anderhalve": .number(1.5),
                ]),
            ],
            .fa: [
                count("صفر یک/یه/اول دو/دوم سه/سوم چهار/چار پنج شش/شیش هفت هشت - ده یازده دوازده سیزده چهارده پانزده/پونزده شانزده/شونزده هفده/هیفده هجده/هیجده/هژده نوزده", from: 0),
                count("بیست سی چهل پنجاه شصت هفتاد هشتاد نود", from: 20, by: 10),
                count("دویست سیصد چهارصد/چارصد پانصد/پونصد ششصد/شیشصد هفتصد هشتصد نهصد", from: 200, by: 100),
                names([
                    "نهم": .number(9), "صد": .hundred, "هزار": .scale(1000), "میلیون": .scale(million), "میلیارد": .scale(billion),
                    "و": .and, "ممیز": .point, "نیم": .half,
                ]),
            ],
        ]
        return Dictionary(uniqueKeysWithValues: lists.map { kind, lists in
            (kind, NumberWords(kind: kind, words: lists.reduce(into: [:]) { $0.merge($1) { first, _ in first } }))
        })
    }()
}
