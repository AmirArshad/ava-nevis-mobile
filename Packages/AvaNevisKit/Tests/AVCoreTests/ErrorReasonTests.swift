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

    @Test func theDetailsNameTheErrorAndWhatIsBehindIt() {
        let disk = NSError(domain: NSPOSIXErrorDomain, code: 28)
        #expect(ErrorReason.technical(CocoaError(.fileWriteUnknown, userInfo: [NSUnderlyingErrorKey: disk])) == "NSCocoaErrorDomain 512\nNSPOSIXErrorDomain 28")
        #expect(ErrorReason.technical(Unknown.broken(7)) == "Unknown.broken(7)")
        let place = LibraryError.writeFailed("No room at \(NSHomeDirectory())/Library/a.json, /private\(NSHomeDirectory())/b")
        #expect(ErrorReason.technical(place).contains("~/Library/a.json, ~/b"))
        #expect(!ErrorReason.technical(place).contains(NSHomeDirectory()))
    }

    /// Such an error comes from hashing a folder, for example. Its number has no name.
    @Test func anErrorWithoutANameIsRead() {
        #expect(underlyingErrno(NSError(domain: NSPOSIXErrorDomain, code: 0) as? POSIXError ?? POSIXError(.EIO)) == 0)
        #expect(underlyingErrno(POSIXError(.ENOSPC)) == ENOSPC)
    }

    @Test func aFullDiskIsSaidAsSuch() {
        #expect(ErrorReason.text(POSIXError(.ENOSPC)) == "There is not enough free storage.")
    }

    @Test func aDiskThatFillsUpDuringTheWriteIsSaidAsSuch() {
        for code in [ENOSPC, EDQUOT] {
            let error = #expect(throws: (any Error).self) {
                try DurableFile.writeAll(Data([1]), path: "/nowhere/.meetings.json.tmp-1") { _ in errno = code; return -1 }
            }
            #expect(error.map(ErrorReason.text) == "There is not enough free storage.")
        }
        let behind = NSError(domain: "com.example.disk", code: 5)
        #expect(ErrorReason.text(CocoaError(.fileWriteOutOfSpace)) == "There is not enough free storage.")
        #expect(ErrorReason.text(CocoaError(.fileWriteOutOfSpace, userInfo: [NSUnderlyingErrorKey: behind])) == "There is not enough free storage.")
    }

    /// The names of the app's own files say nothing to people.
    @Test func aReasonNamesNoFile() {
        let error = #expect(throws: (any Error).self) {
            try DurableFile.writeAll(Data([1]), path: "/nowhere/.meetings.json.tmp-1") { _ in errno = EIO; return -1 }
        }
        let text = error.map(ErrorReason.text) ?? ""
        #expect(!text.contains("meetings") && !text.contains("tmp"), "\(text)")
        #expect(text.hasSuffix("."))
    }

    @Test func theLibrarysOwnReasonIsPassedOn() {
        #expect(ErrorReason.text(LibraryError.writeFailed("The library could not be saved.")) == "The library could not be saved.")
    }
}
