import SwiftUI

// MARK: - Pieces the result row and the save share

struct VodPanSouCaption: View {
    let text: String
    var body: some View {
        Text(text).flayerFont(.roomCaption).foregroundStyle(FlayerPalette.textSecondary).fixedSize(horizontal: false, vertical: true)
    }
}

struct VodPanSouPill: View {
    let label: String
    var prominent = false
    var isEnabled = true
    /// What VoiceOver says when the visible word alone does not name what the button acts on.
    var spoken: String?
    let action: () -> Void
    var body: some View {
        FlayerPillButton(title: label, style: prominent ? .prominent : .secondary, size: .compact, isEnabled: isEnabled, action: action)
            .accessibilityLabel(spoken ?? label)
    }
}

/// A message with its buttons beside it, or under it when the column is too narrow.
struct VodPanSouAccessory<Message: View, Controls: View>: View {
    @ViewBuilder let message: Message
    @ViewBuilder let controls: Controls

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: FlayerSpace.md) {
                message.frame(minWidth: FlayerMetrics.vodReasonFactsMinWidth, idealWidth: FlayerMetrics.vodReasonFactsMinWidth,
                              maxWidth: .infinity, alignment: .leading)
                controls.fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: FlayerSpace.sm) { message; controls }
        }
    }
}

/// The main button of a result row. It keeps the width of the widest of its titles, with its symbol, so that the row does not move
/// while the title changes.
struct VodPanSouSlotButton: View {
    let title: String
    let titles: [String]
    let symbol: String
    let showsSymbol: Bool
    let isEnabled: Bool
    var centersSymbol = false
    let action: () -> Void

    var body: some View {
        ZStack(alignment: .trailing) {
            FlayerPillButton(title: titles[0], symbol: symbol, style: .secondary, size: .compact,
                             isEnabled: false, reservedTitles: titles, centeredSymbol: centersSymbol ? false : nil, action: {})
                .hidden().accessibilityHidden(true).allowsHitTesting(false)
            FlayerPillButton(title: title, symbol: centersSymbol || showsSymbol ? symbol : nil, style: .secondary, size: .compact,
                             isEnabled: isEnabled, reservedTitles: titles, centeredSymbol: centersSymbol ? showsSymbol : nil, action: action)
                .accessibilityLabel(title)
        }
        .fixedSize(horizontal: true, vertical: false)
    }
}

// MARK: - The save in a result row

/// What a result row shows, as far as the save changes it.
enum VodPanSouRowParts {
    enum Kind: Equatable { case save, handOff }
    enum MenuItem: Equatable { case save(isEnabled: Bool), handOff(isEnabled: Bool), divider, recheck }

    static func button(of row: VodPanSouRowModel) -> Kind { row.offersSave ? .save : .handOff }
    static func stage(of row: VodPanSouRowModel) -> Kind { row.save == nil ? .handOff : .save }
    static func menu(of row: VodPanSouRowModel, canCheck: Bool) -> [MenuItem] {
        var items: [MenuItem] = row.offersSave ? [.save(isEnabled: row.canSave)] : []
        items.append(.handOff(isEnabled: row.canHandOff))
        if canCheck && !row.isChecking { items += [.divider, .recheck] }
        return items
    }
    /// Why 转存… cannot be clicked, or the other way to save where that one is open too.
    static func saveHint(of row: VodPanSouRowModel) -> String? {
        if let obstacle = row.saveObstacle { return obstacle }
        return row.canSave && row.canHandOff ? FL("也可以在右键菜单里选“交给夸克保存…”，自己到夸克里保存。") : nil
    }
    /// Listing a drive can take more than a minute, so another video of a list can be chosen while one opens; that ends the first.
    static func canPlay(_ card: VodPanSouSavedCard) -> Bool { !card.isOpening || card.videos.count > 1 }
}

struct VodPanSouSaveButton: View {
    let row: VodPanSouRowModel
    let action: () -> Void

    var body: some View {
        let isBusy = switch row.save {
        case .checking, .asking, .saving: true
        case nil, .stopped, .saved: false
        }
        VodPanSouSlotButton(title: row.saveTitle,
                            titles: [VodPanSouRules.saveTitle, VodPanSouRules.lookingTitle, VodPanSouRules.savingTitle, VodPanSouRules.waitingTitle],
                            symbol: "square.and.arrow.down", showsSymbol: !isBusy, isEnabled: row.canSave, centersSymbol: true, action: action)
            .help(VodPanSouRowParts.saveHint(of: row) ?? "")
            .accessibilityHint(row.saveObstacle ?? "")
    }
}

/// What became of a save, under its result row. Every text of it comes with the values; only buttons and labels are written here.
struct VodPanSouSaveStageView: View {
    let row: VodPanSouRowModel
    let actions: VodPanSouActions
    @StateObject private var showsAll: FlayerLocal<Bool>

    static let listedRows = 10

    /// `showsAll` is where the list starts; only this view remembers that it was opened.
    init(row: VodPanSouRowModel, actions: VodPanSouActions, showsAll: Bool = false) {
        self.row = row
        self.actions = actions
        _showsAll = StateObject(wrappedValue: FlayerLocal(showsAll))
    }

    static func listed<Video>(_ videos: [Video], showsAll: Bool) -> [Video] {
        showsAll ? videos : Array(videos.prefix(listedRows))
    }
    static func playLabel(_ name: String) -> String { FL("播放 \(verbatim: name)") }

    var body: some View {
        switch row.save {
        case nil: EmptyView()
        case .checking:
            VodPanSouAccessory {
                busy(FL("正在查看分享…"))
            } controls: {
                VodPanSouPill(label: FL("取消"), action: actions.cancelSave)
            }
        case .asking: VodPanSouCaption(text: FL("请在打开的窗口里继续。"))
        case .saving: busy(FL("正在转存，可能要几分钟。这时不要退出 Flayer 和 QuarkFS。"))
        case .stopped(let notice):
            VodPanSouAccessory {
                FlayerFormMessage(text: notice.message)
            } controls: {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: FlayerSpace.sm) { remedies }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .trailing, spacing: FlayerSpace.sm) { remedies }.frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        case .saved(let card): saved(card)
        }
    }

    private func busy(_ text: String) -> some View {
        HStack(spacing: FlayerSpace.sm) { VodBusySpinner().accessibilityHidden(true); VodPanSouCaption(text: text) }
    }

    @ViewBuilder private var remedies: some View {
        ForEach(row.remedies, id: \.self) { remedy in
            switch remedy {
            case .changeFolder: VodPanSouPill(label: FL("换个文件夹…")) { actions.changeSaveFolder(row.id) }
            case .handOff: VodPanSouPill(label: VodPanSouRules.handoffTitle) { actions.handOff(row.id) }
            case .searchAgain: VodPanSouPill(label: FL("重新搜索")) { actions.searchAgain(row.id) }
            }
        }
        acknowledge
    }

    private var acknowledge: some View { VodPanSouPill(label: FL("知道了")) { actions.dismissSave(row.id) } }

    @ViewBuilder private func saved(_ card: VodPanSouSavedCard) -> some View {
        VodPanSouAccessory {
            HStack(alignment: card.isOpening ? .center : .firstTextBaseline, spacing: FlayerSpace.sm) {
                if card.isOpening {
                    VodBusySpinner().accessibilityHidden(true)
                } else {
                    Image(systemName: "checkmark.circle.fill").flayerFont(.roomCaption)
                        .foregroundStyle(FlayerPalette.textPrimary).accessibilityHidden(true)
                }
                Text(card.message).flayerFont(.roomCaption).foregroundStyle(FlayerPalette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } controls: {
            // One video has its button here; a list has its own, with 知道了 under it.
            if card.videos.count < 2 {
                HStack(spacing: FlayerSpace.sm) {
                    if let video = card.videos.first { play(video.id, name: video.name, isEnabled: VodPanSouRowParts.canPlay(card)) }
                    if !card.isOpening { acknowledge }
                }
            }
        }
        if card.videos.count > 1 {
            VodPanSouCaption(text: FL("选一个播放："))
            videoList(card)
        }
        ForEach(card.notes, id: \.self) { VodPanSouCaption(text: $0) }
        if card.videos.count > 1 && !card.isOpening { acknowledge.frame(maxWidth: .infinity, alignment: .trailing) }
    }

    private func videoList(_ card: VodPanSouSavedCard) -> some View {
        VodPanSouCandidateCard {
            VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                ForEach(Self.listed(card.videos, showsAll: showsAll.value)) { video in
                    VodPanSouAccessory {
                        VStack(alignment: .leading, spacing: FlayerSpace.xs) {
                            Text(verbatim: video.name).flayerFont(.roomBody).foregroundStyle(FlayerPalette.textPrimary)
                                .lineLimit(1).truncationMode(.middle).flayerFullText(video.name)
                            if !video.detail.isEmpty { VodPanSouCaption(text: video.detail) }
                        }
                        .accessibilityElement(children: .ignore).accessibilityLabel(video.name).accessibilityValue(video.detail)
                    } controls: {
                        play(video.id, name: video.name, isEnabled: VodPanSouRowParts.canPlay(card))
                    }
                }
                if !showsAll.value && card.videos.count > Self.listedRows {
                    VodPanSouPill(label: FL("显示全部 \(card.videos.count) 个")) { showsAll.value = true }
                }
            }
        }
    }

    private func play(_ video: Int, name: String, isEnabled: Bool) -> some View {
        VodPanSouPill(label: FL("播放"), isEnabled: isEnabled, spoken: Self.playLabel(name)) { actions.playSaved(row.id, video) }
    }
}
