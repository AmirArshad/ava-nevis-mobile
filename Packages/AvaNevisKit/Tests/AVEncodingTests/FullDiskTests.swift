import AVCore
import AVEncoding
import Foundation
import Testing

/// An error of the encoder that has the system's number in it says so to everybody.
@Suite struct FullDiskTests {
    @Test(arguments: [ENOSPC, EDQUOT]) func aFullDiskIsNamed(_ code: Int32) {
        let error = AudioFileError.writeFailed(name: "final.opus", errno: code)
        #expect(isOutOfSpace(error))
        #expect(ErrorReason.text(error) == "There is not enough free storage.")
    }

    @Test func otherReasonsStay() {
        #expect(underlyingErrno(AudioFileError.cannotOpen(name: "a", errno: EACCES)) == EACCES)
        #expect(ErrorReason.text(AudioFileError.readFailed(name: "a", errno: EIO)) == "Input/output error.")
        #expect(!isOutOfSpace(AudioFileError.closed) && ErrorReason.text(AudioFileError.closed) == "Something unexpected went wrong.")
    }
}
