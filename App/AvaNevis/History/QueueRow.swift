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
                    // Below each other where they do not fit, so that no line begins with a dot.
                    ViewThatFits(in: .horizontal) {
                        Text(line.text).lineLimit(1)
                        VStack(alignment: .leading) {
                            ForEach(QueueWording.parts(of: line.text), id: \.self) { Text($0) }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    .foregroundStyle(AvaTheme.secondary)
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
