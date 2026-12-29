import AVCore
import AVEncoding
import AVSummaries
import AVTranscription
import SwiftUI

struct LicenceEntry: Hashable, Identifiable {
    var name: String
    var license: String
    var credit: String?
    /// The full text, where the licence asks for it to travel with the app.
    var text: String?
    var id: String { name }

    /// Everything compiled into the app or downloaded by it. Throws when a text
    /// is missing from the build, because leaving one out silently is not allowed.
    static func all(models: [ModelDescriptor]) throws -> [LicenceEntry] {
        var entries = [
            LicenceEntry(name: "AvaNevis", license: "MIT", text: try bundled("licence-avanevis")),
            LicenceEntry(
                name: "FluidAudio", license: "Apache-2.0",
                credit: "https://github.com/FluidInference/FluidAudio", text: try bundled("licence-fluidaudio")
            ),
            LicenceEntry(
                name: "fastcluster", license: "BSD-2-Clause",
                credit: String(localized: "Part of FluidAudio"), text: try bundled("licence-fastcluster")
            ),
            LicenceEntry(
                name: "VBx", license: "Apache-2.0",
                credit: String(localized: "Part of FluidAudio") + ". Copyright 2021-2024 BUT Speech@FIT, https://github.com/BUTSpeechFIT/VBx",
                text: try bundled("licence-vbx")
            ),
        ]
        entries += models.filter { $0.kind == .pinnedDownload && $0.languages == nil }.map {
            LicenceEntry(name: $0.name, license: $0.license ?? String(localized: "Unknown"), credit: $0.attribution, text: nil)
        }
        // One model for each language, all with the same authors and licence.
        if let model = models.first(where: { $0.languages != nil }) {
            entries.append(LicenceEntry(name: "TinyASR models", license: model.license ?? String(localized: "Unknown"), credit: model.attribution, text: nil))
        }
        entries += try VendoredLibraryNotice.all().map {
            LicenceEntry(name: "\($0.name) \($0.version)", license: "BSD", credit: $0.sourceURL, text: $0.text)
        }
        entries += try SpeechLibraryNotice.all().map {
            LicenceEntry(name: $0.name, license: $0.license, credit: $0.sourceURL, text: $0.text)
        }
        entries += try SummaryLibraryNotice.all().map {
            LicenceEntry(name: $0.name, license: $0.license, credit: $0.sourceURL, text: $0.text)
        }
        entries.append(LicenceEntry(
            name: "Cascadia Mono", license: "SIL Open Font License 1.1",
            credit: "Copyright (c) 2019 - Present, Microsoft Corporation, with Reserved Font Name Cascadia Code.",
            text: try bundled("licence-cascadiamono")
        ))
        entries.append(LicenceEntry(
            name: "Vazirmatn", license: "SIL Open Font License 1.1",
            credit: "Copyright 2015 The Vazirmatn Project Authors (https://github.com/rastikerdar/vazirmatn)",
            text: try bundled("licence-vazirmatn")
        ))
        return entries
    }

    private static func bundled(_ name: String) throws -> String {
        guard let url = Bundle.main.url(forResource: name, withExtension: "txt") else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: "\(name).txt"])
        }
        return try String(contentsOf: url, encoding: .utf8)
    }
}

struct LicencesScreen: View {
    @Environment(AppServices.self) private var services
    @State private var entries: [LicenceEntry]?
    @State private var isMissing = false

    var body: some View {
        List {
            Group {
                if isMissing {
                    StatusLine(text: String(localized: "A licence text is missing from this build."), tone: .error)
                }
                ForEach(entries ?? []) { entry in
                    NavigationLink { LicenceDetail(entry: entry) } label: {
                        VStack(alignment: .leading, spacing: AvaTheme.small) {
                            Text(entry.name)
                            Text(entry.license).font(.footnote).foregroundStyle(AvaTheme.secondary)
                        }
                    }
                }
            }
            .listRowBackground(AvaTheme.surface)
        }
        .settingsForm()
        .navigationTitle("Licences and credits")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            do { entries = try LicenceEntry.all(models: await services.models.models()) } catch { isMissing = true }
        }
    }
}

private struct LicenceDetail: View {
    let entry: LicenceEntry

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AvaTheme.inset) {
                Text(entry.license).font(.headline)
                if let credit = entry.credit { Text(credit).foregroundStyle(AvaTheme.secondary) }
                if let text = entry.text { Text(verbatim: text).font(.footnote) }
            }
            .textSelection(.enabled)
            .frame(maxWidth: AvaTheme.readingWidth, alignment: .leading)
            .padding()
            .frame(maxWidth: .infinity)
        }
        .foregroundStyle(AvaTheme.ink)
        .background(AvaTheme.background)
        .navigationTitle(entry.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}
