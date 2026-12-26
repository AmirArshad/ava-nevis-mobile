import AVCore
import Testing
import UIKit
@testable import AvaNevis

/// A clipboard that is not the system's.
@MainActor final class Clipboard {
    var texts: [String] = []
    var spoken: [String] = []
    var isLocked = false
    var copier: TextCopier {
        TextCopier(isLocked: { self.isLocked }, write: { self.texts.append($0) }, speak: { self.spoken.append($0) })
    }
}

@MainActor @Suite struct CopyingTests {
    private let clipboard = Clipboard()
    private let library = LibraryDouble([sample("a")])

    private func actions() -> RecordingActions {
        let actions = RecordingActions(library: library, transcription: TranscriptionDouble())
        actions.copier = clipboard.copier
        return actions
    }

    @Test func theTranscriptGoesToTheClipboard() async {
        let actions = actions()
        await actions.copyTranscript(sample("a"))
        #expect(clipboard.texts == ["Words of a current"] && clipboard.spoken == ["Transcript copied"])
        #expect(actions.copies == 1 && actions.question == nil)
    }

    @Test func nothingIsCopiedOnceTheAppIsLocked() async {
        let actions = actions()
        // The lock comes after the tap, while the text is read.
        await library.set(whileReading: { [clipboard] in await MainActor.run { clipboard.isLocked = true } })
        await actions.copyTranscript(sample("a"))
        #expect(clipboard.texts.isEmpty && clipboard.spoken.isEmpty && actions.copies == 0)
        #expect(actions.question == .problem(title: "The transcript was not copied", message: "AvaNevis was locked or not on screen. Try again."))
    }

    @Test func nothingIsCopiedBeforeTheScreenSaysItIsOpen() async {
        var written = 0
        let copier = TextCopier(write: { _ in written += 1 }, speak: { _ in })
        await #expect(throws: TextCopier.Refused.self) { try await copier.copy(saying: "x") { "words" } }
        #expect(written == 0)
    }

    @Test func aTextThatCannotBeReadIsSaid() async {
        let actions = actions()
        await library.set(failure: .writeFailed("Full."))
        await actions.copyTranscript(sample("a"))
        #expect(clipboard.texts.isEmpty)
        #expect(actions.question == .problem(title: "The transcript was not copied", message: "Full."))
    }

    @Test func anOlderTranscriptIsCopiedAsThatOne() async {
        let model = OlderTranscriptsModel(id: RecordingID("a"), library: library)
        model.copier = clipboard.copier
        let run = EngineRun(engine: .parakeetV3, engineLabel: "P", model: "m", requestedCompute: "all", deviceModel: "",
                            osVersion: "", appVersion: "", completedAt: .now)
        let version = TranscriptVersion(
            id: TranscriptVersionID("v1"), engineRun: run, keptAt: .now,
            speakerNames: [], textEdited: false, isReadable: true
        )
        await model.copy(version)
        #expect(clipboard.texts == ["Words of a v1"])
        clipboard.isLocked = true
        await model.copy(version)
        #expect(clipboard.texts.count == 1)
    }
}
