import SwiftUI

/// The question before an AI subtitle is deleted for good: its readable name, what is removed, and for a transcript that has
/// translations the checkbox that takes them along. The answer is nil when cancelled, else whether the translations go too.
struct FlayerDeleteAISubtitleDialog: View {
    let name: String
    let offersTranslations: Bool
    let finish: (Bool?) -> Void
    @StateObject private var withTranslations = FlayerLocal(false)

    /// What the dialog answers: the checkbox counts only when it was offered.
    static func answer(offers: Bool, checked: Bool) -> Bool { offers && checked }

    var body: some View {
        FlayerDialogFrame(title: FL("删除“\(name)”？"), symbol: "trash", message: FL("字幕文件及其保存的副本会被删除，无法恢复。"),
                          confirmTitle: FL("删除", context: "subtitle"), isDestructive: true,
                          onCancel: { finish(nil) }, onConfirm: { finish(Self.answer(offers: offersTranslations, checked: withTranslations.value)) }) {
            if offersTranslations {
                Toggle(FL("同时删除由它翻译出的字幕"), isOn: $withTranslations.value)
                    .toggleStyle(.checkbox)
                    .flayerFont(.callout)
                    .foregroundStyle(FlayerPalette.textPrimary)
            }
        }
    }
}

/// How one row of the subtitle lists reads: a track that is an AI result goes by its readable name (the file name is the tooltip),
/// carries "来自缓存" when it is the stored copy, and has a remove button only when the result can be deleted.
struct SubtitleRowPresentation: Equatable {
    let title: String
    /// The engine (and model) under the title; nil for an ordinary subtitle.
    let subtitle: String?
    let help: String?
    let isFromCache: Bool
    let isRemovable: Bool
    let symbol: String

    init(track: FlayerTrack, result: AISubtitleTrackResult?) {
        guard let result else {
            title = trackTitle(track); subtitle = nil; help = nil; isFromCache = false; isRemovable = false
            symbol = track.isExternal ? "doc.text" : "captions.bubble"
            return
        }
        title = result.headline
        subtitle = result.engineText
        help = result.fileName
        isFromCache = result.fromCache
        isRemovable = result.canDelete
        symbol = result.record.kind == .transcript ? "waveform.badge.mic" : "character.bubble"
    }
}

/// The delete flow of an AI subtitle row with its three outside actors injected, so that the order and the mapping are testable:
/// ask whether translations exist, ask the person, delete. Nothing is deleted unless the person said so.
@MainActor
struct AISubtitleDeletionFlow {
    enum Outcome: Equatable {
        case cancelled
        case deleted(includingTranslations: Bool)
        /// The reason in the words of `AISubtitleDeletionError` (or the error's own description).
        case failed(String)
    }

    var offersTranslations: () async -> Bool
    /// The dialog: nil cancelled, else whether the translations go too. Receives whether the checkbox is offered.
    var confirm: (_ offersTranslations: Bool) async -> Bool?
    var delete: (_ includingTranslations: Bool) async throws -> Void
    /// Whether the row that was clicked still is the same subtitle (same track, same file, same record). The track list can change
    /// while the dialog is open; the person said yes to one subtitle, so a different one is never deleted: the flow ends as cancelled.
    var stillCurrent: () -> Bool = { true }

    func run() async -> Outcome {
        let offers = await offersTranslations()
        guard let withTranslations = await confirm(offers) else { return .cancelled }
        guard stillCurrent() else { return .cancelled }
        do {
            try await delete(withTranslations)
            return .deleted(includingTranslations: withTranslations)
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }
}
