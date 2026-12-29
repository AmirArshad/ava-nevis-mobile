import AVCore
@testable import AVSummaries
import Foundation
import Testing

/// Which language a recording is in: what was chosen or reported for it, against its words.
@Suite struct SpokenLanguageTests {
    private func language(_ texts: [String], transcript: String?) -> String? {
        SpokenLanguage.of(SummarySource(segments: texts.map { TranscriptSegment(start: 0, end: 5, text: $0) }, language: transcript, hash: "1"))
    }

    private static let wedding = [
        "برای عروسی باید کارها رو تقسیم کنیم. مرجان، تو کارت‌ها رو می‌گیری؟", "کارت با من. ولی لیست مهمون‌ها رو مهران باید بده.",
        "لیست دست من نیست، دست منصوره. من ازش می‌گیرم.", "چند نفر شدیم آخرش؟",
    ]
    private static let release = [
        "ریلیز رو چی کار کنیم؟ هنوز اون باگ لاگین رو داریم.",
        "من دیروز پیداش کردم. توکن بعد از یک ساعت expire می‌شه و refresh نمی‌شه.", "پس deploy رو بندازیم هفتهٔ بعد؟",
    ]
    private static let urdu = ["ہم کل دوبارہ ملیں گے اور باغ کے بارے میں بات کریں گے۔", "میں دکان کو فون کر کے قیمت پوچھوں گا۔"]
    private static let english = ["The release moves to May, because the login still fails.", "I write to the customers today and we meet again on Thursday."]
    private static let norwegian = ["Vi ses i morgen klokken ni og snakker om det.", "Jeg ringer til kunden og sender papirene."]

    /// The system knows no Persian. It took these for Urdu, and the summary came out in Urdu.
    @Test(arguments: [nil, "fa", "en", "ur"]) func persianIsNotUrdu(_ transcript: String?) {
        #expect(language(Self.wedding, transcript: transcript) == "fa")
        #expect(language(Self.release, transcript: transcript) == "fa")
    }

    @Test(arguments: [nil, "ur", "fa", "en"]) func urduIsStillUrdu(_ transcript: String?) { #expect(language(Self.urdu, transcript: transcript) == "ur") }

    /// The same with the letters of an Arabic keyboard.
    @Test(arguments: [nil, "fa", "en", "ur"]) func persianFromAnArabicKeyboard(_ transcript: String?) {
        let texts = Self.wedding.map { $0.replacingOccurrences(of: "ی", with: "ي").replacingOccurrences(of: "ک", with: "ك") }
        #expect(language(texts, transcript: transcript) == "fa")
    }

    /// None of these has a letter that only Persian has. What was chosen counts.
    @Test(arguments: ["سلام، من امروز نمي‌رسم. قرار رو بنداز براي فردا.", "باشه، من فردا مي‌رم. الان وقت ندارم.", "آقای نادری فردا می‌آید."])
    func shortPersianWithoutItsOwnLetters(_ text: String) { #expect(language([text], transcript: "fa") == "fa") }

    @Test(arguments: [nil, "ar", "fa", "ur", "en"]) func arabicIsStillArabic(_ transcript: String?) {
        #expect(language(["سنلتقي غدا في المكتب ونتحدث عن الميزانية الجديدة.", "سأتصل بالشركة وأسأل عن السعر."], transcript: transcript) == "ar")
    }

    @Test(arguments: [nil, "de", "nl", "fa", "en"]) func theWrongSettingDoesNotChangeEnglish(_ transcript: String?) {
        #expect(language(Self.english, transcript: transcript) == "en")
    }

    /// Of two close languages the chosen one counts, until much was said.
    @Test func closeLanguages() {
        #expect(language(Self.norwegian, transcript: "da") == "da")
        #expect(language(Self.norwegian, transcript: nil) == "nb")
        #expect(SpokenLanguage.isSame(language(Self.norwegian, transcript: "no") ?? "", "no"))
        #expect(SpokenLanguage.chosen("id", over: ("ms", 0.99), letters: 200) == "id")
        #expect(SpokenLanguage.chosen("id", over: ("ms", 0.99), letters: 2000) == "ms")
        #expect(SpokenLanguage.chosen("id", over: ("ms", 0.7), letters: 2000) == "id")
    }

    /// Little text says little about any language.
    @Test func littleText() {
        #expect(SpokenLanguage.chosen("en", over: ("nl", 0.8), letters: 90) == "en")
        #expect(SpokenLanguage.chosen("en", over: ("nl", 0.97), letters: 90) == "nl")
        #expect(SpokenLanguage.chosen("en", over: ("nl", 0.8), letters: 900) == "nl")
        #expect(SpokenLanguage.chosen(nil, over: ("nl", 0.3), letters: 90) == "nl")
        #expect(SpokenLanguage.chosen("en", over: nil, letters: 0) == "en")
    }

    @Test func aPersianSummaryIsNotDoubted() {
        #expect(!SpokenLanguage.isUnsure(SummaryText(overview: Self.release.joined(separator: " "), sections: []), language: "fa"))
        #expect(SpokenLanguage.isUnsure(SummaryText(overview: Self.urdu.joined(separator: " "), sections: []), language: "fa"))
    }
}
