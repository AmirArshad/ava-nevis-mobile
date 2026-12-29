import AVCore
import AVLibrary
import SwiftUI

/// The words of a tag: the desktop's. A slug is stored, its label is shown.
enum TagWording {
    /// `nil` for no tag, and for one that this app does not know.
    static func label(_ slug: String?) -> String? {
        RecordingTag.all.first { $0.slug == slug }?.label
    }
}

/// Which recordings Library shows.
enum TagFilter: Hashable {
    case all, untagged
    case tagged(String)

    static let choices: [TagFilter] = [.all, .untagged] + RecordingTag.all.map { .tagged($0.slug) }

    var label: String {
        switch self {
        case .all: String(localized: "All tags")
        case .untagged: String(localized: "No tag")
        case .tagged(let slug): TagWording.label(slug) ?? slug
        }
    }

    func matches(_ recording: Recording) -> Bool {
        switch self {
        case .all: true
        case .untagged: recording.tag == nil
        case .tagged(let slug): recording.tag == slug
        }
    }
}

/// The one choice of a tag, inside a menu: on Record and on a recording's page.
struct RecordingTagPicker: View {
    let selection: Binding<String?>

    var body: some View {
        Picker("Tag", selection: selection) {
            Text("No tag").tag(String?.none)
            ForEach(RecordingTag.all, id: \.slug) { Text(verbatim: $0.label).tag(String?.some($0.slug)) }
        }
        .pickerStyle(.inline)
    }
}
