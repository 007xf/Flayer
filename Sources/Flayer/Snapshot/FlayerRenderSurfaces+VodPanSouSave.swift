import SwiftUI

/// Values of the pictures of a save. All titles are made up; nothing here asks QuarkFS, a search service or the drive.
@MainActor enum VodPanSouSaveSamples {
    private static var folder: String { FL("夸克网盘") + "/剧集/晴空物语" }  // l10n-ignore

    // MARK: The page

    static func tab(_ sample: VodDetailSample, into data: inout VodPanSouTabData, query: String) {
        data.offersSave = true
        for index in data.rows.indices { data.rows[index].offersSave = true }
        guard !data.rows.isEmpty else { return }
        data.rows[0].save = stage(sample, query: query)
        if sample == .pansouSaveSaving {
            for index in data.rows.indices.dropFirst() { data.rows[index].isSavingAnother = true }
        }
    }

    private static func stage(_ sample: VodDetailSample, query: String) -> VodPanSouSaveStage? {
        func stopped(_ error: any Error) -> VodPanSouSaveStage? {
            guard case .stop(let notice) = VodPanSouSaveText.verdict(error, .saving, size: FlayerFileFacts.size) else { return nil }
            return .stopped(notice)
        }
        func saved(_ message: String, _ count: Int, notes: [String] = [], isLong: Bool = false, isOpening: Bool = false) -> VodPanSouSaveStage {
            var card = VodPanSouSavedCard(message: message, notes: notes, isOpening: isOpening)
            card.videos = (0..<count).map { index in
                let number = String(format: "%02d", index + 1)
                let name = isLong ? "第一季/\(query)·钟声尽头的修表匠与第十三下·超清收藏版 \(number).mkv" : "第一季/\(number).mkv"  // l10n-ignore
                return .init(id: index, name: name, detail: FlayerFileFacts.size(Int64(1_200_000_000 + index * 35_000_000)))
            }
            return .saved(card)
        }
        switch sample {
        case .pansouSaveChecking: return .checking
        case .pansouSaveSaving: return .saving
        case .pansouSaveDisabled: return stopped(QuarkFSSaveError.unavailable(.disabled))
        case .pansouSaveUnavailable: return stopped(QuarkFSSaveError.unavailable(.enabledUnavailable))
        case .pansouSaveRefused: return stopped(QuarkFSSaveError.refused(.shareNotSaveable(.nameConflict)))
        case .pansouSaveUnknown: return .stopped(VodPanSouSaveText.uncertain)
        case .pansouSaveSaved: return saved(VodPanSouSaveText.saved(to: folder), 1)
        case .pansouSaveSavedList: return saved(VodPanSouSaveText.saved(to: folder), 12)
        case .pansouSaveSavedPartial:
            return saved(VodPanSouSaveText.savedInPart, 3, notes: [VodPanSouSaveText.skipped(2)])
        case .pansouSaveNoFiles: return saved(VodPanSouSaveText.savedWithoutFiles, 0)
        case .pansouSavePlayBlocked: return saved(VodPanSouSaveText.connectionNeeded, 1)
        case .pansouSaveNarrow520: return saved(VodPanSouSaveText.saved(to: folder), 12, isLong: true)
        case .pansouSaveOpening: return saved(VodPanSouSaveText.opening, 3, isOpening: true)
        default: return nil
        }
    }

    // MARK: The windows

    /// The window of a sample and its width.
    static func window(_ sample: VodDetailSample) -> (width: CGFloat, view: AnyView) {
        switch sample {
        case .pansouSaveConfirm, .pansouSaveConfirmNotes:
            let review = sample == .pansouSaveConfirm ? plainReview : fullReview
            return (FlayerMetrics.handoffSheetWidth,
                    AnyView(VodPanSouSaveSheetView(review: review, finish: { _ in })))
        case .pansouSavePasscode, .pansouSavePasscodeWrong:
            return (FlayerMetrics.dialogWidth, AnyView(FlayerTextDialog.pansouPasscode(wrong: sample == .pansouSavePasscodeWrong, finish: { _ in })))
        default:
            return (FlayerMetrics.dialogWidth, AnyView(VodPanSouFolderForm(listing: listing(sample), actions: .init())))
        }
    }

    private static var plainReview: VodPanSouSaveReview {
        .init(title: "晴空物语", subtitle: FL("夸克网盘分享"), fileCount: FL("\(12) 个"), totalSize: FlayerFileFacts.size(18_600_000_000),  // l10n-ignore
              location: folder, freeSpace: FlayerFileFacts.size(214_000_000_000), notes: [VodPanSouSaveText.savesAll])
    }

    private static var fullReview: VodPanSouSaveReview {
        let size = FlayerFileFacts.size(186_000_000_000)
        return .init(title: "星环战记 第一季至第三季与剧场版合集 4K 超清收藏版（含幕后花絮、设定资料与原声音乐）",  // l10n-ignore
                     subtitle: "星环战记合集", fileCount: FL("至少 \(500) 个"), totalSize: FL("至少 \(verbatim: size)"),  // l10n-ignore
                     location: folder + "/动画/科幻长篇/星环战记/第一季至第三季与剧场版", freeSpace: FlayerFileFacts.size(214_000_000_000),  // l10n-ignore
                     warnings: [VodPanSouSaveText.wasUncertain, VodPanSouSaveText.wasSaved(to: folder), VodPanSouSaveText.tookTooLong,
                                VodPanSouSaveText.connectionIsOff, VodPanSouSaveText.spaceIsUnknown],
                     notes: [VodPanSouSaveText.savesAllWithoutPlaying])
    }

    private static func listing(_ sample: VodDetailSample) -> VodPanSouFolderListing {
        var listing = VodPanSouFolderListing(location: FL("夸克网盘"), reading: .done)
        listing.remembered = FL("夸克网盘") + "/剧集"  // l10n-ignore
        let names = ["剧集", "动画", "电影", "纪录片", "时轨之门", "星环战记", "晴空物语", "雾港的回声", "收藏"]  // l10n-ignore
        switch sample {
        case .pansouSaveFolderLoading: listing.reading = .busy
        case .pansouSaveFolderEmpty:
            listing.location = FL("夸克网盘") + "/剧集"  // l10n-ignore
            listing.isRoot = false
            listing.skippedNote = FL("有 \(2) 个文件夹的名字无法识别，没有列出来。")
            listing.newName = "第一季/特别篇"  // l10n-ignore
            listing.message = VodPanSouDestination.nameProblem(listing.newName).map { .init(text: $0) }
        case .pansouSaveFolderError:
            if case .stay(let text, _) = VodPanSouSaveText.folderVerdict(QuarkFSSaveError.noAnswer, creating: false, size: FlayerFileFacts.size) {
                listing.reading = .failed(text)
            }
        case .pansouSaveFolderNew:
            listing.folders = names.enumerated().map { .init(id: "\($0.offset)", name: $0.element) }
            listing.newName = "晴空物语 第二季"  // l10n-ignore
            if case .stay(let text, let unsure) = VodPanSouSaveText.folderVerdict(QuarkFSSaveError.outcomeUnknown, creating: true,
                                                                                  size: FlayerFileFacts.size) {
                listing.message = .init(text: text, offersReload: unsure)
            }
        default: listing.folders = names.enumerated().map { .init(id: "\($0.offset)", name: $0.element) }
        }
        return listing
    }
}
