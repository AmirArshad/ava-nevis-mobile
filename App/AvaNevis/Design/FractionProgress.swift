import SwiftUI

struct FractionProgress: View {
    let title: String
    let fraction: Double

    var body: some View {
        ProgressView(value: fraction) {
            Text("\(title) · \(fraction, format: .percent.precision(.fractionLength(0)))")
                .foregroundStyle(AvaTheme.secondary)
        }
        .tint(AvaTheme.accent)
        .accessibilityLabel(title)
        .accessibilityValue(fraction.formatted(.percent))
    }
}
