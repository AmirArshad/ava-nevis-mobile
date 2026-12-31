import AVCore
import SwiftUI

/// What stands on the Summary side where the chosen writer cannot make a summary: why, and the
/// way on, so that no sentence is a dead end. Pure.
struct SummaryWayOn: Equatable {
    var reason: String
    /// Where the switch is, when the app has no way there.
    var directions: String?
    var canCheckAgain = false
    /// Why no downloaded model is offered.
    var explanation: String?
    /// The one downloaded model for this device and language.
    var model: ModelID?
    var isInstalled = false
    var offersOtherOptions = false
    var offersTranscript = false

    /// `nil`: a summary can be made, or only the chosen model's files are missing.
    /// - Parameters:
    ///   - models: what each downloaded model says about this recording.
    ///   - installed: those that can write one now.
    ///   - language: the recording's, as far as it is known.
    @MainActor init?(
        _ availability: SummaryAvailability, writer: SummaryWriter, fit: SummaryModelFit,
        models: [ModelID: SummaryAvailability], installed: [ModelID], language: String?
    ) {
        switch availability {
        case .ready, .needsSetup: return nil
        case .deviceNotEligible, .turnedOff, .notReady:
            guard let notice = AppleModelNotice(availability) else { return nil }
            (reason, directions, canCheckAgain) = (notice.reason, notice.directions, notice.canCheckAgain)
        case .unsupportedLanguage, .tooLittleMemory, .tooLittleSpeech:
            guard let words = SummaryWording.unavailable(availability, writer: writer) else { return nil }
            reason = words
        }
        // Nothing to download would help.
        guard availability != .tooLittleSpeech else {
            offersTranscript = true
            return
        }
        var spoken = language
        if case .unsupportedLanguage(let code) = availability, !code.isEmpty { spoken = code }
        let ordered = SummaryModels.ordered(for: spoken)
        let fitting = fit == .fits ? ordered.filter { models[$0] == .ready || models[$0] == .needsSetup } : []
        // For Persian the one that writes it well comes before one that happens to be here.
        let isPersian = spoken.map(LanguageNames.base) == "fa"
        if let found = isPersian ? fitting.first : fitting.first(where: installed.contains) ?? fitting.first {
            model = found
            isInstalled = installed.contains(found)
            offersOtherOptions = true
        } else {
            explanation = SummaryModels.explanation(fit)
                ?? ordered.first.flatMap { first in models[first].flatMap { SummaryWording.unavailable($0, writer: .downloaded(first)) } }
            offersTranscript = true
        }
    }
}

struct SummaryWayOnView: View {
    let way: SummaryWayOn
    let model: RecordingSummaryModel
    let readTranscript: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: AvaTheme.groupGap) {
            VStack(alignment: .leading, spacing: AvaTheme.gap) {
                StatusLine(text: way.reason)
                ForEach([way.directions, way.explanation].compactMap(\.self), id: \.self) { words in
                    Text(verbatim: words).font(.subheadline).foregroundStyle(AvaTheme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if way.canCheckAgain {
                Button("Check again") { Task { await model.refreshAvailability() } }.contentButton(.secondary, maxWidth: .infinity)
            }
            if let id = way.model { offer(id) }
            if way.offersOtherOptions {
                Button("Other options") { model.isSettingUp = true }.contentButton(.quiet)
                    .accessibilityHint("Opens summary model choices in AvaNevis")
            }
            if way.offersTranscript {
                Button("Read transcript", action: readTranscript).contentButton(.secondary, maxWidth: .infinity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, AvaTheme.gap)
    }

    @ViewBuilder private func offer(_ id: ModelID) -> some View {
        let name = SummaryModels.name(.downloaded(id))
        if way.isInstalled {
            Button("Use \(name)") { model.use(id) }.contentButton(.primary, maxWidth: .infinity)
        } else {
            // Its row opens the download with its size; nothing starts from here.
            Button { model.consent = id } label: {
                HStack(spacing: AvaTheme.gap) {
                    VStack(alignment: .leading, spacing: AvaTheme.small) {
                        Text(verbatim: SummaryModels.lead(.downloaded(id))).font(.headline).foregroundStyle(AvaTheme.ink)
                        Text(verbatim: name).font(.subheadline).foregroundStyle(AvaTheme.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    Image(systemName: "chevron.forward").font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary).accessibilityHidden(true)
                }
                .padding(.horizontal, AvaTheme.groupGap)
                .padding(.vertical, AvaTheme.gap)
                .frame(minHeight: AvaTheme.target)
            }
            .buttonStyle(NoticeButtonStyle())
        }
    }
}
