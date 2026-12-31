import AVCore
import SwiftUI

/// The one line before the first ordinary save, for somebody who has not been asked about
/// backups yet. It asks nothing: the question comes once, in Library.
struct BackupNote: View {
    /// Both: the question is open, and the library is known to hold nothing yet.
    static func isShown(questionSettled: Bool, hasNoRecordings: Bool) -> Bool {
        !questionSettled && hasNoRecordings
    }

    /// `false` also when the recordings cannot be read.
    static func isEmpty(_ library: any RecordingLibrary) async -> Bool {
        (try? await library.recordings())?.isEmpty == true
    }

    static var text: String { String(localized: "Device backups include recordings. With iCloud Backup on, they upload to iCloud.") }

    var body: some View {
        Text(verbatim: Self.text)
            .font(.footnote)
            .foregroundStyle(AvaTheme.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }
}
