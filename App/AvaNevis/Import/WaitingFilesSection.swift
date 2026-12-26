import AVCore
import SwiftUI

/// The list of files shared from other apps that wait on the Import tab.
struct WaitingFilesSection: View {
    let waiting: WaitingFilesModel
    let display: WaitingFilesDisplay
    let onImport: (SharedFile) -> Void

    enum FocusTarget: Hashable {
        case heading
        case notRemoved
        case row(ImportID)
    }

    @AccessibilityFocusState private var focus: FocusTarget?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: display.heading)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AvaTheme.secondary)
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($focus, equals: .heading)
                .padding(.bottom, AvaTheme.gap)
            Hairline()
            if display.isUnreadable {
                InfoCard(
                    title: ImportWording.waitingUnreadableTitle,
                    purpose: ImportWording.waitingUnreadableDetail(hasLastKnown: display.showsLastKnownLabel),
                    tone: .error
                ) {
                    Button("Retry") { Task { await waiting.refreshAndAct() } }
                        .contentButton(.quiet)
                }
                .padding(.top, AvaTheme.groupGap)
            }
            if let title = display.notRemoved {
                InfoCard(
                    title: ImportWording.notRemovedTitle(title),
                    purpose: ImportWording.notRemovedDetail,
                    tone: .error
                ) {
                    Button("Dismiss") { waiting.dismissNotRemoved() }
                        .contentButton(.secondary)
                }
                .accessibilityFocused($focus, equals: .notRemoved)
                .padding(.top, AvaTheme.groupGap)
            }
            if display.isLibraryUnknown {
                InfoCard(title: ImportWording.libraryUnknownTitle, purpose: ImportWording.libraryUnknownDetail, tone: .error) {
                    Button("Retry") { Task { await waiting.refreshAndAct() } }
                        .contentButton(.quiet)
                }
                .padding(.top, AvaTheme.groupGap)
            }
            if display.showsLastKnownLabel {
                Text(ImportWording.lastKnownFiles)
                    .font(AvaTheme.metadata)
                    .foregroundStyle(AvaTheme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, AvaTheme.groupGap)
            }
            if !display.files.isEmpty {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(display.files.enumerated()), id: \.element.id) { index, file in
                        if index > 0 { Hairline() }
                        WaitingFileRow(
                            file: file,
                            note: display.note(file),
                            canImport: display.canImport(file),
                            canRemove: display.canRemove(file),
                            focus: $focus,
                            onImport: { onImport(file) },
                            onRemove: { remove(file.id) }
                        )
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: display.notRemoved) { _, notRemoved in
            if notRemoved != nil { focus = .notRemoved }
        }
    }

    private func remove(_ id: ImportID) {
        let before = waiting.files
        Task {
            await waiting.remove(id)
            guard waiting.notRemoved == nil,
                  !waiting.files.contains(where: { $0.id == id }) else { return }
            if let nextID = WaitingFilesDisplay.nextFocusRow(afterRemoving: id, from: before, remaining: waiting.files) {
                focus = .row(nextID)
            } else {
                focus = .heading
            }
        }
    }
}

private struct WaitingFileRow: View {
    let file: SharedFile
    let note: String?
    let canImport: Bool
    let canRemove: Bool
    let focus: AccessibilityFocusState<WaitingFilesSection.FocusTarget?>.Binding
    let onImport: () -> Void
    let onRemove: () -> Void

    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var isConfirmingRemoval = false

    private var isLarge: Bool { typeSize.isAccessibilitySize }
    private var filename: String { file.file.lastPathComponent }

    var body: some View {
        let sizeText = ImportWording.size(file.byteCount)
        let dateText = ImportWording.receivedDate(file.receivedAt)
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: AvaTheme.small) {
                Text(verbatim: filename)
                    .font(AvaTheme.recordingName(filename))
                    .foregroundStyle(AvaTheme.ink)
                    .writingDirection(strategy: .contentBased)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                facts(sizeText: sizeText, dateText: dateText)
                if let note {
                    Text(verbatim: note)
                        .font(.subheadline)
                        .foregroundStyle(AvaTheme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityFocused(focus, equals: .row(file.id))
            actions
                .padding(.top, AvaTheme.gap)
        }
        .padding(.vertical, AvaTheme.groupGap)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func facts(sizeText: String, dateText: String) -> some View {
        Group {
            if isLarge {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: sizeText)
                    Text(verbatim: dateText)
                }
            } else {
                Text(verbatim: String(localized: "\(sizeText) · \(dateText)"))
            }
        }
        .font(AvaTheme.metadata)
        .foregroundStyle(AvaTheme.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var actions: some View {
        if isLarge {
            VStack(alignment: .leading, spacing: AvaTheme.gap) {
                importButton
                removeButton
            }
        } else {
            HStack(spacing: AvaTheme.groupGap) {
                importButton
                removeButton
            }
        }
    }

    private var importButton: some View {
        Button("Import", action: onImport)
            .contentButton(.secondary, maxWidth: isLarge ? .infinity : nil)
            .disabled(!canImport)
            .accessibilityLabel(Text("Import \(file.title)"))
    }

    private var removeButton: some View {
        Button("Remove") { isConfirmingRemoval = true }
            .contentButton(.quietest, maxWidth: isLarge ? .infinity : nil)
            .disabled(!canRemove)
            .accessibilityLabel(Text("Remove \(file.title)"))
            .confirmationDialog(
                ImportWording.removeConfirmTitle(filename),
                isPresented: $isConfirmingRemoval,
                titleVisibility: .visible
            ) {
                Button("Remove", role: .destructive, action: onRemove)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(ImportWording.removeConfirmMessage)
            }
    }
}
