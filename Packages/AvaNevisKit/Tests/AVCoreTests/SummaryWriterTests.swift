import AVCore
import Testing

@Suite struct SummaryWriterTests {
    @Test func theChoiceIsKept() {
        for writer in [SummaryWriter.apple, .downloaded(ModelID(rawValue: "gemma"))] {
            #expect(SummaryWriter(stored: writer.stored) == writer)
        }
        #expect(SummaryWriter(stored: nil) == .apple && SummaryWriter(stored: "") == .apple)
    }

    /// "Not known" never reads as yes.
    @Test(arguments: [
        (nil, .unknown), (0, .unknown), (7_900_000_000, .tooLittleMemory), (11_500_000_000, .fits),
    ] as [(UInt64?, SummaryModelFit)])
    func onlyEnoughMemoryFits(_ memory: UInt64?, _ fit: SummaryModelFit) {
        #expect(SummaryModelFit(memory: memory) == fit)
    }
}
