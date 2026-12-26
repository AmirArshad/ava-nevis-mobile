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

    /// Kept by the screen, which can place the errors elsewhere.
    let focus: AccessibilityFocusState<FocusTarget?>.Binding
    /// The errors stand above the buttons then.
    let showsErrors: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if display.showsWaitingHeading {
                heading(display.heading).accessibilityFocused(focus, equals: .heading)
                Hairline()
            }
            if showsErrors, display.hasError {
                WaitingFilesErrors(waiting: waiting, display: display, focus: focus)
                    .padding(.top, AvaTheme.groupGap)
            }
            if display.showsLastKnownLabel {
                Text(ImportWording.lastKnownFiles)
                    .font(AvaTheme.metadata)
                    .foregroundStyle(AvaTheme.secondary)
                    .padding(.top, AvaTheme.groupGap)
            }
            rows(display.waitingFiles, isImported: false)
            if !display.importedFiles.isEmpty {
                Group {
                    if display.showsWaitingHeading {
                        heading(ImportWording.alreadyImported)
                    } else {
                        heading(ImportWording.alreadyImported).accessibilityFocused(focus, equals: .heading)
                    }
                }
                .padding(.top, AvaTheme.section)
                Text(ImportWording.alreadyImportedDetail)
                    .font(.subheadline)
                    .foregroundStyle(AvaTheme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, AvaTheme.gap)
                Hairline()
                rows(display.importedFiles, isImported: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func heading(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(AvaTheme.secondary)
            .accessibilityAddTraits(.isHeader)
            .padding(.bottom, AvaTheme.gap)
    }

    private func rows(_ files: [SharedFile], isImported: Bool) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(files.enumerated()), id: \.element.id) { index, file in
                if index > 0 { Hairline() }
                WaitingFileRow(
                    file: file,
                    isImported: isImported,
                    canImport: display.canImport(file),
                    canRemove: display.canRemove(file),
                    focus: focus,
                    onImport: { onImport(file) },
                    onRemove: { remove(file.id) }
                )
            }
        }
    }

    private func remove(_ id: ImportID) {
        let before = waiting.files
        Task {
            await waiting.remove(id)
            guard waiting.notRemoved == nil,
                  !waiting.files.contains(where: { $0.id == id }) else { return }
            if let nextID = WaitingFilesDisplay.nextFocusRow(afterRemoving: id, from: before, remaining: waiting.files) {
                focus.wrappedValue = .row(nextID)
            } else {
                focus.wrappedValue = .heading
            }
        }
    }
}

/// What went wrong with the waiting files, and what to do about it.
struct WaitingFilesErrors: View {
    let waiting: WaitingFilesModel
    let display: WaitingFilesDisplay
    let focus: AccessibilityFocusState<WaitingFilesSection.FocusTarget?>.Binding

    var body: some View {
        VStack(alignment: .leading, spacing: AvaTheme.groupGap) {
            if display.isUnreadable {
                InfoCard(
                    title: ImportWording.waitingUnreadableTitle,
                    purpose: ImportWording.waitingUnreadableDetail(hasLastKnown: display.showsLastKnownLabel),
                    tone: .error
                ) { retry }
            }
            if let title = display.notRemoved {
                InfoCard(title: ImportWording.notRemovedTitle(title), purpose: ImportWording.notRemovedDetail, tone: .error) {
                    Button("Dismiss") { waiting.dismissNotRemoved() }
                        .contentButton(.secondary)
                }
                .accessibilityFocused(focus, equals: .notRemoved)
            }
            if display.isLibraryUnknown {
                InfoCard(title: ImportWording.libraryUnknownTitle, purpose: ImportWording.libraryUnknownDetail, tone: .error) { retry }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var retry: some View {
        Button("Retry") { Task { await waiting.refreshAndAct() } }
            .contentButton(.quiet)
    }
}

private struct WaitingFileRow: View {
    let file: SharedFile
    /// Only the copy is left, so there is nothing to import.
    let isImported: Bool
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
                if !isImported { importButton }
                removeButton
            }
        } else {
            HStack(spacing: AvaTheme.groupGap) {
                if !isImported { importButton }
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
                Text(isImported ? ImportWording.removeImportedMessage : ImportWording.removeConfirmMessage)
            }
    }
}
