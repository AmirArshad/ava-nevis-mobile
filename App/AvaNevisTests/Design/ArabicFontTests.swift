import Testing
import UIKit
@testable import AvaNevis

@MainActor @Suite struct ArabicFontTests {
    @Test func theBundledFaceIsFoundByName() throws {
        #expect(ArabicFont.isAvailable)
        for bold in [false, true] {
            #expect(try #require(UIFont(name: ArabicFont.name(bold: bold), size: 17)).familyName == "Vazirmatn")
        }
    }

    @Test(arguments: [
        ("جلسه ساعت ۱۰ شروع شد. فایل Notes را دیدید؟", true), ("هل نبدأ الآن؟", true), ("Yes, I saw یادداشت‌ها", false),
        ("שלום לכולם", false), ("Привет", false), ("10:30", false), ("", false),
    ])
    func onlyLinesInArabicScriptAreSetInIt(text: String, expected: Bool) {
        #expect(text.isInArabicScript == expected)
    }

    @Test func arabicWordsInAnotherLineAreFoundWhole() {
        let text = "Yes, I saw یادداشت‌ها و فایل in the folder, بله."
        #expect(text.arabicRanges.map { String(text[$0]) } == ["یادداشت‌ها و فایل", "بله"])
        #expect("Plain é words".arabicRanges.isEmpty)
    }
}
