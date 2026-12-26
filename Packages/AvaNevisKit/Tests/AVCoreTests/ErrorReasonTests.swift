import Foundation
import Testing
@testable import AVCore

@Suite struct ErrorReasonTests {
    private enum Unknown: Error { case broken(Int) }

    @Test func aReasonNeverHasACodeOrATypeName() {
        let errors: [any Error] = [
            Unknown.broken(7), NSError(domain: "com.example.audio", code: -50),
            CocoaError(.fileWriteUnknown), POSIXError(.EACCES), LibraryError.invalidTitle,
        ]
        for error in errors {
            let text = ErrorReason.text(error)
            #expect(text.hasSuffix("."), "\(text)")
            for technical in ["Domain", "Code", "error 7", "-50", "Unknown", "invalidTitle"] {
                #expect(!text.contains(technical), "\(text)")
            }
        }
    }

    @Test func aFullDiskIsSaidAsSuch() {
        #expect(ErrorReason.text(POSIXError(.ENOSPC)) == "There is not enough free storage.")
    }

    @Test func theLibrarysOwnReasonIsPassedOn() {
        #expect(ErrorReason.text(LibraryError.writeFailed("The library could not be saved.")) == "The library could not be saved.")
    }
}
