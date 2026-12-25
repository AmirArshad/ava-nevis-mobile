import AVCore
@testable import AVLibrary
import Foundation
import Testing

@Suite struct JSONValueTests {
    @Test func aDesktopFileComesBackByteForByte() throws {
        let file = "[\n\(desktopRecord())\n]"
        #expect(String(decoding: try JSONValue.parse(Data(file.utf8)).value.serialized(), as: UTF8.self) == file)
    }

    @Test func escapesAndOddValues() throws {
        let parsed = try JSONValue.parse(Data(#"{"a":"\ud83c\udf99 \u0007\/","b":NaN,"a2":1,"a2":2}"#.utf8))
        #expect(parsed.textIsSound)
        let object = parsed.value.objectValue!
        #expect(object["a"] == .string("🎙 \u{7}/"))
        #expect(object["a2"] == .number("2"))
        #expect(String(decoding: parsed.value.serialized(), as: UTF8.self).contains(#""🎙 \u0007/""#))
        #expect(try !JSONValue.parse(Data(#"["\ud83c"]"#.utf8)).textIsSound)
    }

    @Test(arguments: ["", "[", "[1,]", "{\"a\"}", "[01]", "[1.]", "[\"\u{1}\"]", "[] []", "nul", "\"abc", String(repeating: "[", count: 100_000)])
    func brokenTextIsRefused(_ text: String) {
        #expect(throws: JSONSyntaxError.self) { try JSONValue.parse(Data(text.utf8)) }
    }
}

@Suite struct NamingTests {
    let naming = DesktopNaming(timeZone: { TestLibrary.zone })

    @Test func datesInTheDesktopForms() {
        let date = Date(timeIntervalSince1970: 1_798_209_000.25)
        #expect(naming.baseID(for: date) == "20261225_153000")
        #expect(naming.defaultTitle(for: date) == "Recording 2026-12-25 15:30")
        #expect(naming.isoLocal(date) == "2026-12-25T15:30:00.250000")
        #expect(naming.isoUTC(TestLibrary.clock) == "2026-12-25T14:30:00Z")
        #expect(naming.headerStamp(date) == "2026-12-25 15:30:00")
        #expect(naming.parse("2026-12-25T15:30:00.250000") == date)
        #expect(naming.parse("2026-12-25T14:30:00Z") == TestLibrary.clock)
        #expect(naming.parse("2026-12-25T09:30:00-05:00") == TestLibrary.clock)
        #expect(naming.parse("yesterday") == nil)
        #expect(naming.date(fromID: "20261225_153000_2") == TestLibrary.clock)
        #expect(naming.date(fromID: "20261399_153000") == nil)
    }

    @Test func durations() {
        #expect(DesktopNaming.durationLabel(3725.9) == "62:05")
        #expect(DesktopNaming.headerDuration(3725.9) == "1:02:05")
        #expect(DesktopNaming.headerDuration(90_000) == "1 day, 1:00:00")
        #expect(DesktopNaming.noteDuration(65) == "1:05")
        #expect(DesktopNaming.noteDuration(3725) == "1:02:05")
        for seconds in [Double.nan, .infinity, -.infinity, -5] {
            #expect(DesktopNaming.durationLabel(seconds) == "0:00")
            #expect(DesktopNaming.headerDuration(seconds) == "0:00:00")
            #expect(DesktopNaming.noteDuration(seconds) == "0:00")
        }
        for seconds in [1e18, 1e19, 1e300] {
            #expect(!DesktopNaming.durationLabel(seconds).hasPrefix("0:"))
            #expect(!DesktopNaming.headerDuration(seconds).hasPrefix("0:"))
            #expect(!DesktopNaming.noteDuration(seconds).hasPrefix("0:"))
        }
        #expect(TextRules.timestampSeconds("1:02:05") == 3725)
        #expect(TextRules.timestampSeconds("999999999999999999:00") == 999_999_999_999_999_999.0 * 60)
    }

    /// Cases of the desktop's `parse_scan_meeting_id_and_title`.
    @Test func scannedNames() {
        let suffixed = naming.scannedName(stem: "meeting_20260107_104555_1", now: TestLibrary.clock)
        #expect(suffixed.id == "20260107_104555_1")
        #expect(suffixed.title == "Recording 2026-01-07 10:45")
        let recorder = naming.scannedName(stem: "recording_2026-07-13T12-00-00-abc", now: TestLibrary.clock)
        #expect(recorder.id == "20260713_120000")
        #expect(recorder.title == "Recording 2026-07-13 14:00:00")
        let other = naming.scannedName(stem: "holiday", now: TestLibrary.clock)
        #expect(other.id == "20261225_153000")
        #expect(other.title == "Recording holiday")
    }

    @Test func tags() {
        #expect(RecordingTag.all.map(\.slug) == [
            "meeting", "appointment", "call", "interview", "lecture", "podcast", "video", "voice-note", "brainstorm", "music", "other",
        ])
        #expect(RecordingTag.normalized(" Voice  Memo ") == "voice-note")
        #expect(RecordingTag.normalized("Phone / Support Call") == "call")
        #expect(RecordingTag.normalized("voice_note") == "voice-note")
        #expect(RecordingTag.normalized("secret") == nil)
    }
}
