import SwiftUI
import Testing
import UIKit
@testable import AvaNevis

/// The bundled face is there, has its weights, and grows with the text size.
@MainActor @Suite struct MonoFontTests {
    @Test func theBundledFaceIsFoundByName() throws {
        #expect(MonoFont.isAvailable)
        for weight in MonoFont.Weight.allCases {
            let font = try #require(UIFont(name: MonoFont.name(weight), size: 17))
            #expect(font.familyName == "Cascadia Mono")
            let widths = Set("0123456789:".map { ("\($0)" as NSString).size(withAttributes: [.font: font]).width })
            #expect(widths.count == 1, "\(widths)")
        }
    }

    @Test func aRoleIsDrawnInItAndNotInTheSystemsFace() {
        #expect(size("00:00", MonoFont.font(.body)) != size("00:00", .body.monospaced()))
    }

    @Test func aHeavierWeightIsReallyDrawn() throws {
        let ink = try MonoFont.Weight.allCases.map { try ink(in: MonoFont.font(.largeTitle, weight: $0)) }
        #expect(ink[0] < ink[1] && ink[1] < ink[2], "\(ink)")
    }

    @Test func everyRoleGrowsWithTheTextSize() {
        for font in [AvaTheme.timer, AvaTheme.expandedTimer, AvaTheme.timestamp, AvaTheme.playerTime, AvaTheme.instrumentLabel] {
            let heights = DynamicTypeSize.allCases.map { size("1:23:45", font, $0).height }
            #expect(heights == heights.sorted(), "\(heights)")
            #expect((heights.last ?? 0) > size("1:23:45", font, .large).height * 1.3, "\(heights)")
        }
    }

    private func text(_ words: String, _ font: Font, _ typeSize: DynamicTypeSize) -> some View {
        Text(verbatim: words).font(font).fixedSize().dynamicTypeSize(typeSize)
    }

    private func size(_ words: String, _ font: Font, _ typeSize: DynamicTypeSize = .large) -> CGSize {
        UIHostingController(rootView: text(words, font, typeSize)).sizeThatFits(in: CGSize(width: 5000, height: 5000))
    }

    private func ink(in font: Font) throws -> Int {
        let renderer = ImageRenderer(content: text("88:88", font, .large).foregroundStyle(.black).background(.white))
        renderer.scale = 4
        let image = try #require(renderer.cgImage)
        var pixels = [UInt8](repeating: 0, count: image.width * image.height)
        let context = try #require(CGContext(
            data: &pixels, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return pixels.reduce(0) { $0 + 255 - Int($1) }
    }
}
