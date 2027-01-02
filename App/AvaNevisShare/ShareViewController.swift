import AVCore
import AVSharedFiles
import SwiftUI
import Synchronization
import UIKit
import UniformTypeIdentifiers
import os

/// Domains and codes only, never a name.
private let log = Logger(subsystem: "AvaNevis", category: "share")

@MainActor
@Observable
final class ShareReceiveModel {
    private(set) var status: ShareStatus = .copying(fraction: nil)
    private var receiveTask: Task<Void, Never>?

    func start(items: [NSExtensionItem]) {
        guard receiveTask == nil else { return }
        guard let provider = Self.singleProvider(from: items),
              let typeIdentifier = Self.preferredTypeIdentifier(from: provider)
        else {
            status = .failed(.unsupported)
            return
        }
        guard let groupID = Bundle.main.object(forInfoDictionaryKey: "AvaNevisAppGroup") as? String,
              let shelf = SharedFileFolder(appGroup: groupID)
        else {
            status = .failed(.notCopied)
            return
        }

        let suggestedName = provider.suggestedName
        let boxedProvider = UncheckedProvider(value: provider)

        let steps = CopyPercent()
        receiveTask = Task { [weak self] in
            let outcome = await Self.receiveWithExpiringActivity(
                provider: boxedProvider,
                typeIdentifier: typeIdentifier,
                suggestedName: suggestedName,
                shelf: shelf
            ) { [weak self] fraction in
                guard let percent = steps.new(fraction) else { return }
                Task { @MainActor in
                    self?.reportProgress(percent)
                }
            }
            guard let self, !Task.isCancelled else { return }
            switch outcome {
            case .success(let sharedFile):
                // Said once, when it is known what the person has to do next.
                let hasBanner = await ReadyBanner.post(
                    title: String(localized: "Ready to import"),
                    body: String(localized: "Tap to import the shared file."),
                    for: sharedFile.id
                )
                // Cancelled meanwhile: nothing more is shown or said.
                guard !Task.isCancelled else { return }
                self.status = .waiting(title: sharedFile.title, hasBanner: hasBanner)
            case .failure(let failure):
                self.status = .failed(failure)
            }
        }
    }

    func cancel() {
        receiveTask?.cancel()
        receiveTask = nil
    }

    private func reportProgress(_ percent: Int) {
        // The tasks need not arrive in the order in which they were made.
        let fraction = Double(percent) / 100
        guard case .copying(let shown) = status, fraction > shown ?? -1 else { return }
        status = .copying(fraction: fraction)
    }

    // MARK: - Receiving with expiring activity

    private static func receiveWithExpiringActivity(
        provider: UncheckedProvider,
        typeIdentifier: String,
        suggestedName: String?,
        shelf: SharedFileFolder,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async -> Result<SharedFile, ShareFailure> {
        let activeTask = Mutex<Task<Result<SharedFile, ShareFailure>, Never>?>(nil)
        let isCancelled = Mutex(false)

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let finished = Mutex(false)
                let finish: @Sendable (Result<SharedFile, ShareFailure>) -> Void = { result in
                    let shouldResume = finished.withLock { done in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if shouldResume { continuation.resume(returning: result) }
                }

                // Ask the system for extra time so leaving the host app does not needlessly cut a
                // copy off. If time expires, cancel the work so incoming remains are cleaned up.
                ProcessInfo.processInfo.performExpiringActivity(withReason: "Copy shared file to AvaNevis") { expired in
                    if expired {
                        // A copy that goes on answers itself: it may be finished already.
                        isCancelled.withLock { $0 = true }
                        if let work = activeTask.withLock({ $0 }) { work.cancel() } else { finish(.failure(.notCopied)) }
                        return
                    }
                    let doneSemaphore = DispatchSemaphore(value: 0)
                    let work = Task {
                        let result = await receiveFromProvider(
                            provider: provider,
                            typeIdentifier: typeIdentifier,
                            suggestedName: suggestedName,
                            shelf: shelf,
                            onProgress: onProgress
                        )
                        finish(result)
                        doneSemaphore.signal()
                        return result
                    }
                    activeTask.withLock { $0 = work }
                    // Cancelled before there was anything to cancel.
                    if isCancelled.withLock({ $0 }) { work.cancel() }
                    doneSemaphore.wait()
                }
            }
        } onCancel: {
            isCancelled.withLock { $0 = true }
            activeTask.withLock { $0?.cancel() }
        }
    }

    private static func receiveFromProvider(
        provider: UncheckedProvider,
        typeIdentifier: String,
        suggestedName: String?,
        shelf: SharedFileFolder,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async -> Result<SharedFile, ShareFailure> {
        // Prefer loadInPlaceFileRepresentation: for Files it hands over the original address
        // without making a second full copy; for Photos it hands over a local copy that is
        // deleted when coordinated reading ends.
        let inPlaceResult = await loadAndCopy(
            provider: provider,
            typeIdentifier: typeIdentifier,
            suggestedName: suggestedName,
            shelf: shelf,
            inPlace: true,
            onProgress: onProgress
        )
        switch inPlaceResult {
        case .success(let file):
            return .success(file)
        case .failure(.notHandedOver) where !Task.isCancelled:
            // Fall back to loadFileRepresentation for providers that do not support in-place.
            return await loadAndCopy(
                provider: provider,
                typeIdentifier: typeIdentifier,
                suggestedName: suggestedName,
                shelf: shelf,
                inPlace: false,
                onProgress: onProgress
            )
        case .failure(let error):
            return .failure(error)
        }
    }

    private static func loadAndCopy(
        provider: UncheckedProvider,
        typeIdentifier: String,
        suggestedName: String?,
        shelf: SharedFileFolder,
        inPlace: Bool,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async -> Result<SharedFile, ShareFailure> {
        let cancelHooks = Mutex<[@Sendable () -> Void]>([])
        let cancelled = Mutex(false)

        let addCancelHook: @Sendable (@escaping @Sendable () -> Void) -> Void = { hook in
            let alreadyCancelled = cancelled.withLock { isCancelled -> Bool in
                if !isCancelled { cancelHooks.withLock { $0.append(hook) } }
                return isCancelled
            }
            if alreadyCancelled { hook() }
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let resumed = Mutex(false)
                let resumeOnce: @Sendable (Result<SharedFile, ShareFailure>) -> Void = { result in
                    let shouldResume = resumed.withLock { done in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if shouldResume { continuation.resume(returning: result) }
                }

                let handleURL: @Sendable (URL?, Bool, (any Error)?) -> Void = { url, needsCoordination, error in
                    guard let url, error == nil else {
                        log.error("Not handed over: \(error.map(FailureCodes.text) ?? "no file", privacy: .public)")
                        resumeOnce(.failure(error.map(isOutOfSpace) == true ? .notEnoughSpace(needed: nil) : .notHandedOver))
                        return
                    }
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }

                    let copyAt: @Sendable (URL) -> Result<SharedFile, ShareFailure> = { readableURL in
                        let name = SafeFileName.name(
                            suggested: suggestedName, source: readableURL,
                            usualEnding: UTType(typeIdentifier)?.preferredFilenameExtension
                        )
                        let semaphore = DispatchSemaphore(value: 0)
                        let box = Mutex<Result<SharedFile, ShareFailure>>(.failure(.notCopied))
                        let copyTask = Task {
                            let res: Result<SharedFile, ShareFailure>
                            do {
                                let shared = try await shelf.receive(from: readableURL, suggestedName: name) { fraction in
                                    onProgress(0.5 + fraction * 0.5)
                                }
                                res = .success(shared)
                            } catch let err as SharedFileReceiveError {
                                res = .failure(Self.mapReceiveError(err))
                            } catch {
                                res = .failure(.notCopied)
                            }
                            box.withLock { $0 = res }
                            semaphore.signal()
                        }
                        addCancelHook { copyTask.cancel() }
                        semaphore.wait()
                        return box.withLock { $0 }
                    }

                    if needsCoordination {
                        nonisolated(unsafe) let coordinator = NSFileCoordinator()
                        addCancelHook { coordinator.cancel() }
                        var coordError: NSError?
                        var result: Result<SharedFile, ShareFailure> = .failure(.notHandedOver)
                        coordinator.coordinate(readingItemAt: url, options: .withoutChanges, error: &coordError) { coordinatedURL in
                            result = copyAt(coordinatedURL)
                        }
                        if let coordError {
                            log.error("Not coordinated: \(FailureCodes.text(coordError), privacy: .public)")
                            resumeOnce(.failure(isOutOfSpace(coordError) ? .notEnoughSpace(needed: nil) : .notHandedOver))
                        } else {
                            resumeOnce(result)
                        }
                    } else {
                        resumeOnce(copyAt(url))
                    }
                }

                let providerProgress: Progress
                if inPlace {
                    providerProgress = provider.value.loadInPlaceFileRepresentation(forTypeIdentifier: typeIdentifier) { url, _, error in
                        handleURL(url, true, error)
                    }
                } else {
                    providerProgress = provider.value.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, error in
                        handleURL(url, false, error)
                    }
                }

                let observation = providerProgress.observe(\.fractionCompleted, options: [.new]) { prog, _ in
                    onProgress(prog.fractionCompleted * 0.5)
                }
                addCancelHook {
                    observation.invalidate()
                    providerProgress.cancel()
                }
            }
        } onCancel: {
            let hooks = cancelled.withLock { isCancelled -> [@Sendable () -> Void] in
                isCancelled = true
                return cancelHooks.withLock { list in
                    let copy = list
                    list.removeAll()
                    return copy
                }
            }
            for hook in hooks { hook() }
        }
    }

    // MARK: - Provider & naming helpers

    private static func singleProvider(from items: [NSExtensionItem]) -> NSItemProvider? {
        guard items.count == 1, let attachments = items[0].attachments, attachments.count == 1 else { return nil }
        return attachments[0]
    }

    private static func preferredTypeIdentifier(from provider: NSItemProvider) -> String? {
        let ids = provider.registeredTypeIdentifiers
        // Prefer a concrete audio/movie/audiovisual type over generic file-url.
        for id in ids {
            if let type = UTType(id),
               type.conforms(to: .audio) || type.conforms(to: .movie) || type.conforms(to: .audiovisualContent)
            {
                return id
            }
        }
        // Fallback for imported/unrecognized media types passed through our activation rule.
        for id in ids where id != UTType.fileURL.identifier {
            return id
        }
        return ids.first
    }

    private nonisolated static func mapReceiveError(_ error: SharedFileReceiveError) -> ShareFailure {
        switch error {
        case .notEnoughSpace(let needed): .notEnoughSpace(needed: needed)
        case .unsupported: .unsupported
        case .notReadable, .changed: .notHandedOver
        case .notCopied, .cancelled: .notCopied
        }
    }
}

/// Principal view controller for the Share Extension. Drives `ShareStatus` through
/// `ShareReceiveModel` and hosts `ShareView`.
@objc(ShareViewController)
final class ShareViewController: UIViewController, UIAdaptivePresentationControllerDelegate {
    private let model = ShareReceiveModel()
    private var hasCompleted = false

    override func viewDidLoad() {
        super.viewDidLoad()

        let host = UIHostingController(rootView: ShareRootView(
            model: model,
            cancel: { [weak self] in self?.cancelAndClose() },
            done: { [weak self] in self?.finishAndClose() }
        ))
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)

        let items = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
        model.start(items: items)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        presentationController?.delegate = self
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        cancelAndClose()
    }

    /// Not before: a swipe that is let go brings the sheet back, and the copy goes on.
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed && !hasCompleted {
            model.cancel()
        }
    }

    private func cancelAndClose() {
        guard !hasCompleted else { return }
        hasCompleted = true
        model.cancel()
        extensionContext?.cancelRequest(withError: NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
    }

    private func finishAndClose() {
        guard !hasCompleted else { return }
        hasCompleted = true
        extensionContext?.completeRequest(returningItems: nil)
    }
}

private struct UncheckedProvider: @unchecked Sendable {
    let value: NSItemProvider
}

private struct ShareRootView: View {
    let model: ShareReceiveModel
    let cancel: () -> Void
    let done: () -> Void

    var body: some View {
        ShareView(status: model.status, cancel: cancel, done: done)
            .task(id: model.status) {
                // VoiceOver needs its own time to read it.
                guard case .waiting(_, hasBanner: true) = model.status, !UIAccessibility.isVoiceOverRunning else { return }
                do { try await Task.sleep(for: .seconds(2.5)) } catch { return }
                done()
            }
    }
}
