import AVCore
@testable import AVSummaries
import Foundation
import Testing

/// A number is the same in digits and in words, and a wrong one is still found.
@Suite struct NumbersTests {
    private func holds(_ line: String, _ said: String, _ language: String) -> Bool { Numbers(in: said, language: language).cover(line) }

    @Test(arguments: [
        ("en", "We do not hire in the second quarter.", "No hiring in Q2."),
        ("en", "It costs nineteen thousand four hundred, without the floor.", "The quote is $19,400."),
        ("en", "That saves two thousand one hundred.", "It saves 2,100 euros."),
        ("en", "It costs a hundred and forty euros for each child.", "140 euros a child."),
        ("en", "The fund pays for one and a half places.", "The fund covers 1.5 places."),
        ("en", "From the fifth to the twenty-first of May.", "From May 5th to May 21st."),
        ("en", "A hundred and sixty five over ninety five.", "The reading was 165/95."),
        ("en", "Revenue was four hundred and twelve thousand.", "Revenue was 412k, so 412,000."),
        ("en", "There is a hole of two point four million.", "2.4 million are missing."),
        ("en", "One fifty an hour, starting at eight forty.", "It costs 1.50 from 8:40."),
        ("en", "We begin at nine.", "It begins at 9:00."),
        ("en", "Half past nine is fine.", "They meet at 9:30."),
        ("en", "It opens in twenty twenty-seven.", "The opening is in 2027."),
        ("en", "It opened in 1998 with 2,400 guests.", "It opened in nineteen ninety-eight with two thousand four hundred guests."),
        ("en", "Two to three thousand came.", "3,000 came."),
        ("en", "It costs nineteen thousand four hundred. We said seventeen.", "The limit was seventeen thousand."),
        ("en", "The budget is seventeen million euros.", "The budget is 17 million euros."),
        ("en", "It was twenty million, and we agreed on 18.", "They agreed on 18 million."),
        ("en", "I ask for 68,000. We planned 62.", "They planned 62,000."),
        ("en", "Meet at 9:45.", "They meet at 9.45."),
        ("en", "Meet at nine forty-five.", "They meet at 9:45."),
        ("en", "Meet at 9:00.", "They meet at 9."),
        ("en", "It is due on 15.05.2027.", "Due on 15.05."),
        ("en", "The cable is 17m long.", "The cable is 17 metres long."),
        ("en", "It is due on 15.05.2027.", "Due on the fifteenth, 15.05.2027."),
        ("en", "Three and a half hours.", "It took 3.5 hours."),
        ("en", "It costs three euros five.", "It costs 3.05 euros."),
        ("de", "Der Elektriker will dreihundertachtzig Euro.", "Die Lampen kosten 380 Euro."),
        ("de", "Am Freitag, den sechsten.", "Der Aufbau ist am 6."),
        ("de", "Am einundzwanzigsten März zweitausendsiebenundzwanzig.", "Am 21. März 2027."),
        ("de", "Zwölf Prozent mehr, um halb zehn.", "12 % mehr, um 9:30 Uhr."),
        ("de", "Zweieinhalb Millionen fehlen, das sind drei Komma fünf Prozent.", "2,5 Millionen fehlen, also 3,5 %."),
        ("de", "Es kostet 2.400 Euro.", "Es kostet zweitausendvierhundert Euro."),
        ("fr", "Le loyer augmente de douze pour cent.", "Le loyer augmente de 12 %."),
        ("fr", "On paie deux mille cent euros avant le quinze mai.", "2 100 euros avant le 15 mai."),
        ("fr", "Quatre-vingt-dix-sept personnes et soixante et onze chaises.", "97 personnes, 71 chaises."),
        ("fr", "C'est la vingt-deuxième fois, à neuf heures et demie.", "La 22e fois, à 9:30."),
        ("fr", "Deux cent quatre-vingts euros.", "280 euros."),
        ("fr", "Mille deux cent quatre-vingt-dix-sept euros.", "1 297 euros."),
        ("fr", "Neuf heures quinze.", "Rendez-vous à 9:15."),
        ("es", "Son cinco mil millones.", "Son 5 mil millones."),
        ("es", "Hemos vendido trescientas cuarenta entradas.", "Se vendieron 340 entradas."),
        ("es", "Treinta y cinco por ciento, dos mil veintisiete, dos millones.", "35 %, 2027, 2.000.000."),
        ("es", "El veintidós a las nueve y media.", "El 22 a las 9:30."),
        ("nl", "We verliezen vierentwintig plaatsen.", "Er gaan 24 plaatsen verloren."),
        ("nl", "Driehonderdtachtig euro op de tweeëntwintigste.", "380 euro op de 22e."),
        ("nl", "Om half tien, tweeduizend zesentwintig.", "Om 9:30 in 2026."),
        ("fa", "صد و بیست نفر. ولی منصور می‌گه هشتاد نفر بسه.", "۱۲۰ نفر، منصور ۸۰ نفر می‌خواهد."),
        ("fa", "قند ناشتاتون صد و شصته، روزی بیست دقیقه.", "قند ۱۶۰ بود و ۲۰ دقیقه پیاده‌روی."),
        ("fa", "باشه، هفدهم می‌رم. تا بیستم آذر.", "۱۷ آذر می‌رود، تا ۲۰ آذر."),
        ("fa", "هفتصد و پنجاه هزار تومان.", "۷۵۰,۰۰۰ تومان."),
        ("fa", "بیست و هشت میلیون، ساعت نه و نیم.", "۲۸ میلیون، ساعت ۹:۳۰."),
        ("fa", "سرویسش دو میلیون و صده.", "هزینه دو میلیون و صد هزار تومان است، ۲,۱۰۰,۰۰۰."),
        ("fa", "۱۲۰ نفر می‌آیند.", "صد و بیست نفر می‌آیند."),
        ("fa", "سه‌ماههٔ دوم.", "سه‌ماههٔ ۲."),
        ("fa", "سی و پنج درصد.", "٣٥ درصد."),
    ]) func theSameNumber(_ language: String, _ said: String, _ line: String) { #expect(holds(line, said, language)) }

    @Test(arguments: [
        ("en", "They charged a hundred and nineteen euros twice.", "They charged 199 euros."),
        ("en", "They charged a hundred and nineteen euros twice.", "They charged 100 euros."),
        ("en", "It costs nineteen thousand four hundred.", "It costs 14,900."),
        ("en", "It costs nineteen thousand four hundred.", "It costs 19 euros."),
        ("en", "There is a hole of two point four million.", "2.4 billion are missing."),
        ("en", "On the fifteenth of May.", "On May 16th."),
        ("en", "We pay 2,400 euros.", "They pay two thousand five hundred euros."),
        ("en", "Fifty guests.", "Fifteen guests."),
        ("en", "Seventeen guests.", "Seventeen thousand guests."),
        ("en", "Seventeen guests for nineteen thousand euros.", "17,000 guests."),
        ("en", "The budget is seventeen euros.", "The budget is 17 million euros."),
        ("en", "The budget is 17 euros.", "The budget is 17 million euros."),
        ("en", "The budget is 17 million euros.", "The budget is 1,000,000 euros."),
        ("en", "The budget is 17 million euros.", "The budget is 17 euros."),
        ("en", "Seventeen guests for 19,000 euros.", "17,000 guests."),
        ("en", "It costs 3.5 euros.", "It costs 3.05 euros."),
        ("en", "It costs 3.05 euros.", "It costs 3.5 euros."),
        ("en", "Meet at 9:45.", "They meet at 9:00."),
        ("en", "It is due on 15.05.2027.", "Due on 15.06."),
        ("en", "It costs 17 euros.", "It costs 17m euros."),
        ("en", "Meet at nine forty-five.", "They meet at 9:00."),
        ("en", "Meet at 9:30 or 10:45.", "They meet at 9:45."),
        ("fr", "Deux cent quatre-vingts euros.", "204 euros."),
        // Only the words themselves count, and "once" is eleven in Spanish.
        ("en", "Once upon a time.", "At 11."),
        ("de", "Dreihundertachtzig Euro am sechsten.", "Es kostet 830 Euro."),
        ("de", "Um halb zehn.", "Um 10:30 Uhr."),
        ("fr", "Le loyer augmente de douze pour cent.", "Il augmente de 100 euros."),
        ("fr", "Quatre-vingt-dix-sept personnes.", "87 personnes."),
        ("es", "Trescientas cuarenta entradas.", "340.000 entradas."),
        ("nl", "Vierentwintig plaatsen.", "42 plaatsen."),
        ("fa", "صد و بیست نفر.", "۱۰۰ نفر."),
        ("fa", "صد و بیست نفر.", "صد و هشتاد نفر."),
        ("fa", "نه، من نمی‌رم.", "ساعت ۹ می‌رود."),
        // No words of this language are known: digits only, as before.
        ("it", "Costa dodici euro.", "Costa 12 euro."),
    ]) func aWrongNumber(_ language: String, _ said: String, _ line: String) { #expect(!holds(line, said, language)) }

    /// Words of ordinary speech, and what a summary counts by itself.
    @Test(arguments: [
        ("en", "One of them took a second look at all three points."), ("en", "There are hundreds of reasons, a thousand even."),
        ("de", "Eine der beiden nennt drei Punkte und acht Gründe."), ("fr", "Un nouveau plan, neuf idées, cent fois mieux."),
        ("es", "Una segunda opinión de los tres."), ("nl", "Een van de twee noemt drie punten."), ("fa", "یک نفر سه بار گفت نه، صد بار."),
    ]) func ordinaryWordsClaimNothing(_ language: String, _ line: String) { #expect(holds(line, "Nothing with a number.", language)) }

    /// Whatever held before, digits against digits, still holds.
    @Test(arguments: [("2,400 euros", "It is 2,400."), ("On the 12th", "from the 12th to the 19th"), ("٤ people", "4 people"), ("3.5", "3.5 or 4")])
    func digits(_ line: String, _ said: String) {
        for language in ["en", "fa", "sv"] { #expect(holds(line, said, language)) }
    }

    @Test func theCheckUsesThem() throws {
        let piece = Piece(passages: [Passage(start: 0, end: 4, speaker: "Frank", text: "We do not hire anybody in the second quarter, and the limit is seventeen thousand.")])
        let draft = PieceDraft(
            overview: "No hiring in Q2. The limit is 17,000. The limit is 70,000.",
            keyPoints: [.init(quote: "the limit is seventeen thousand", title: "Limit", text: "The limit is 17,000 euros.")]
        )
        let checked = try #require(DraftCheck(quoteMatch: 0.6, passages: piece.passages, language: "en").check(draft, of: piece))
        #expect(checked.overview == "No hiring in Q2. The limit is 17,000.")
        #expect(checked.keyPoints.count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func aLongTextIsReadQuickly() {
        let text = String(repeating: "zweitausendsiebenundzwanzig und dreihundert Leute ", count: 20_000)
        #expect(Numbers(in: text, language: "de").cover("2027"))
    }
}
