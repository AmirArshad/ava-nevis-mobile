import SwiftUI

/// Plain placeholder until the real share sheet screen is put in place.
struct ShareView: View {
    let status: ShareStatus
    let cancel: () -> Void
    let done: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            switch status {
            case .copying(let fraction):
                if let fraction {
                    ProgressView(value: fraction)
                } else {
                    ProgressView()
                }
                Text("Copying to AvaNevis…")
                Button("Cancel", action: cancel)
            case .waiting(let title):
                Text(title)
                    .font(.headline)
                Text("Waiting in AvaNevis")
                Button("Done", action: done)
            case .failed:
                Text("Could not copy to AvaNevis")
                Button("Done", action: done)
            }
        }
        .padding(24)
    }
}
