import SwiftUI
import Testing
import UIKit
@testable import AvaNevis

/// The system draws the buttons, so their real size is measured.
@MainActor @Suite(.serialized) struct ContentButtonTests {
    @Observable final class Measured { var sizes: [String: CGSize] = [:] }

    private struct Probe: View {
        let measured: Measured
        static let roles: [(String, ContentButtonStyle.Role)] = [
            ("primary", .primary), ("record", .record), ("stop", .recordingStop), ("secondary", .secondary),
            ("destructive", .destructive), ("quiet", .quiet), ("quietest", .quietest),
        ]

        var body: some View {
            VStack {
                ForEach(Self.roles, id: \.0) { name, role in
                    measure(name, Button("OK") {}.contentButton(role))
                    measure("\(name) symbol", Button("Close", systemImage: "xmark") {}.labelStyle(.iconOnly).contentButton(role))
                }
                measure("menu", Menu { Button("One") {} } label: { Text("OK").contentLinkLabel() }.contentLink())
                measure("Record", RecordButton {})
            }
            .dynamicTypeSize(.xSmall)
        }

        private func measure(_ name: String, _ view: some View) -> some View {
            view.onGeometryChange(for: CGSize.self) { $0.size } action: { measured.sizes[name] = $0 }
        }
    }

    @Test func noButtonIsSmallerThanAFingerNeedsAlsoWithTheSmallestText() async throws {
        let measured = Measured()
        let hosted = try Hosted(Probe(measured: measured))
        let expected = Probe.roles.count * 2 + 2
        #expect(await eventually { measured.sizes.count == expected })
        for (name, size) in measured.sizes {
            #expect(size.height >= AvaTheme.target, "\(name): \(size)")
            #expect(size.width >= AvaTheme.target, "\(name): \(size)")
        }
        let record = try #require(measured.sizes["Record"])
        #expect(record.width >= 160 && record.height >= RecordControls.height)
        _ = hosted
    }

    @Test func theRecordingControlsKeepTheirKeyboardShortcuts() async throws {
        let hosted = try Hosted(VStack {
            RecordButton {}
            RecordControls(state: .live, togglePause: {}, stop: {}, mark: {}, requestDiscard: {})
        })
        func inputs() -> Set<String> {
            func all(_ view: UIView) -> [UIKeyCommand] { (view.keyCommands ?? []) + view.subviews.flatMap(all) }
            let controller = hosted.window.rootViewController
            return Set(((controller?.keyCommands ?? []) + all(hosted.window)).compactMap(\.input))
        }
        _ = await eventually { inputs().isSuperset(of: ["r", "p", ".", "m"]) }
        #expect(inputs().isSuperset(of: ["r", "p", ".", "m"]), "\(inputs())")
    }
}
