import SwiftUI
import Testing
import UIKit
@testable import AvaNevis

/// The system draws the buttons, so their real size is measured.
@MainActor @Suite(.oneAtATimeOnScreen) struct ContentButtonTests {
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
        let hosted = try Hosted(Probe(measured: measured), takesFocus: false)
        let expected = Probe.roles.count * 2 + 2
        #expect(await eventually { measured.sizes.count == expected })
        for (name, size) in measured.sizes {
            #expect(size.height >= AvaTheme.target, "\(name): \(size)")
            #expect(size.width >= AvaTheme.target, "\(name): \(size)")
        }
        let record = try #require(measured.sizes["Record"])
        #expect(record.width >= 160 && record.height >= AvaTheme.controlHeight)
        _ = hosted
    }

    /// Stop is in the middle of a row that is as wide in every state, so nothing moves
    /// when a recording is paused.
    @Test(arguments: [DynamicTypeSize.xSmall, .large, .accessibility5])
    func theRecordingControlsKeepTheirPlaceInEveryState(_ textSize: DynamicTypeSize) async throws {
        let states: [LiveWaveform.State] = [.live, .paused, .noAudio, .interrupted]
        let measured = Measured()
        let hosted = try Hosted(VStack {
            ForEach(states, id: \.self) { state in
                RecordControls(state: state, togglePause: {}, stop: {}, mark: {})
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { measured.sizes["\(state)"] = $0 }
            }
        }
        .dynamicTypeSize(textSize), takesFocus: false)
        #expect(await eventually { measured.sizes.count == states.count })
        let live = try #require(measured.sizes["live"])
        for state in states {
            let size = try #require(measured.sizes["\(state)"])
            #expect(abs(size.height - AvaTheme.controlHeight) < 1, "\(state): \(size)")
            if state != .interrupted { #expect(abs(size.width - live.width) < 0.5, "\(state): \(size)") }
        }
        // The system's style adds a little at the accessibility sizes.
        if !textSize.isAccessibilitySize {
            let stop = try #require(measured.sizes["interrupted"])
            #expect(abs(live.width - 224) < 1 && abs(stop.width - 88) < 1, "\(live), \(stop)")
        }
        _ = hosted
    }

    @Test func theRecordingControlsKeepTheirKeyboardShortcuts() async throws {
        let hosted = try Hosted(VStack {
            RecordButton {}
            RecordControls(state: .live, togglePause: {}, stop: {}, mark: {})
        }, takesFocus: false)
        func inputs() -> Set<String> {
            func all(_ view: UIView) -> [UIKeyCommand] { (view.keyCommands ?? []) + view.subviews.flatMap(all) }
            let controller = hosted.window.rootViewController
            return Set(((controller?.keyCommands ?? []) + all(hosted.window)).compactMap(\.input))
        }
        _ = await eventually { inputs().isSuperset(of: ["r", "p", ".", "m"]) }
        #expect(inputs().isSuperset(of: ["r", "p", ".", "m"]), "\(inputs())")
    }
}
