import SwiftUI

/// The way from Library to the queue: there only while something is unfinished.
struct QueueRow: View {
    let line: QueueRowLine

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: AvaTheme.gap) {
            RowSymbol(name: "list.bullet").foregroundStyle(AvaTheme.accent)
            VStack(alignment: .leading, spacing: AvaTheme.small) {
                Text(QueueWording.title).font(.headline).foregroundStyle(AvaTheme.ink)
                HStack(alignment: .firstTextBaseline, spacing: AvaTheme.small) {
                    if line.hasFailure {
                        Image(systemName: StatusLine.Tone.warning.symbol)
                            .foregroundStyle(AvaTheme.warning)
                            .accessibilityHidden(true)
                    }
                    Text(line.text).foregroundStyle(AvaTheme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(AvaTheme.metadata)
                if let bar = line.bar {
                    // The words above say the number; the place stays while there is none.
                    ProgressView(value: bar.fraction ?? 0)
                        .tint(AvaTheme.accent)
                        .opacity(bar.fraction == nil ? 0 : 1)
                        .accessibilityHidden(true)
                }
            }
        }
        .padding(.vertical, AvaTheme.small)
        .accessibilityElement(children: .combine)
    }
}
