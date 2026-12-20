import AppKit
import SwiftUI

extension FlayerMetrics {
    /// Width of the hand-off sheet: the width of the utility panels, which holds the two buttons side by side in German.
    static let handoffSheetWidth: CGFloat = 480
    /// The glyph that says what was recognised (link, torrent file, share link), in the recognised card.
    static let handoffKindGlyph: CGFloat = 28
    /// The icon of the application an item goes to.
    static let handoffAppIcon: CGFloat = 32
    /// Point size of the glyph inside `handoffKindGlyph`.
    static let handoffKindGlyphPointSize: CGFloat = 18
    /// Point size of the symbol that stands in for an application's icon (render samples), inside `handoffAppIcon`.
    static let handoffAppIconGlyphPointSize: CGFloat = 16
    /// Point size of the arrow in the "更换" pill.
    static let handoffMenuChevronPointSize: CGFloat = 9
}

/// What draws an application's icon: the real icon of the bundle, or (in render samples, which never read a real application's icon)
/// a symbol on a rounded tile.
enum HandoffIcon: Equatable {
    case file(URL)
    case symbol(String)
}

/// What the sheet reads from the system besides the request. Live by default; the render samples and tests replace it.
struct HandoffSheetServices {
    var icon: (HandoffTarget) -> HandoffIcon = { .file($0.applicationURL) }
    /// The size of a `.torrent` file in bytes; nil when it cannot be read.
    var fileSize: (URL) -> Int64? = { url in
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }
}

/// How the sheet ended (a cancel ends it with nil).
enum HandoffSheetDecision: Equatable {
    case confirm(target: HandoffTarget, remember: Bool)
    /// The "no application" state's own action: copy the links, or show the files in Finder.
    case fallback
}

/// What the sheet says about a 网盘资源 share the user handed over from the 影视 detail: the result's title instead of the link, and
/// whether Flayer will notice the video the user saves in the cloud-drive app. It never holds the link or the extraction code.
struct PanSouSheetInfo: Equatable {
    let title: String
    let hasExtractionCode: Bool
    let watch: WatchState

    enum WatchState: Equatable {
        /// A cloud folder is watched and the reminder is on.
        case willNotice(folderName: String)
        /// No cloud folder is watched.
        case noFolder
        /// A cloud folder is chosen but 下载完成时在首页提醒 is off.
        case remindersOff(folderName: String)
    }
}

/// The words of the 网盘资源 variant. Flayer hands the link over; it cannot save anything or learn whether anything was saved, and the
/// sheet says so.
enum HandoffPanSouRules {
    static func watchState(cloudFolderName: String?, reminds: Bool) -> PanSouSheetInfo.WatchState {
        guard let name = cloudFolderName, !name.isEmpty else { return .noFolder }
        return reminds ? .willNotice(folderName: name) : .remindersOff(folderName: name)
    }

    /// The card's second line.
    static func secondLine(hasExtractionCode: Bool) -> String {
        hasExtractionCode ? FL("夸克网盘分享 · 有提取码") : FL("夸克网盘分享 · 没有提取码")
    }

    /// The two lines of the card: the result's title and the kind of share. Never the link or the extraction code.
    static func cardLines(_ info: PanSouSheetInfo) -> [String] { [info.title, secondLine(hasExtractionCode: info.hasExtractionCode)] }

    /// The spoken label of the card.
    static func cardLabel(title: String) -> String { FL("要保存的资源：\(verbatim: title)") }

    /// The value of the row 「Flayer 正在留意的文件夹」.
    static func folderValue(_ watch: PanSouSheetInfo.WatchState) -> String {
        switch watch {
        case .willNotice(let name), .remindersOff(let name): return name
        case .noFolder: return FL("未选择")
        }
    }

    /// The note under that row, by state.
    static func watchNote(_ watch: PanSouSheetInfo.WatchState) -> String {
        switch watch {
        case .willNotice:
            return FL("Flayer 只会留意这个文件夹，不会把文件存到这里。在夸克里把视频保存到这个文件夹（或其中的子文件夹）后，Flayer 发现新视频时会在首页请你确认。")
        case .noFolder:
            return FL("Flayer 还没有留意夸克里的文件夹，保存后不会自动发现。要自动发现，请在“NAS 与媒体库”里打开夸克的保存文件夹，在“更多选项”里选择“设为云下载的存放文件夹”。")
        case .remindersOff:
            return FL("“下载完成时在首页提醒”已关闭，保存后 Flayer 不会自动发现。")
        }
    }

    /// Always shown: the hand-over is all Flayer does.
    static var cannotSaveNote: String { FL("Flayer 不能替你保存，也无法知道保存是否成功。") }
}

/// The confirmation sheet for one recognised item or a batch of them (magnet links, `.torrent` files, share links). With no
/// application to hand them to, the same sheet shows the "no application" state. The view holds no coordinator: it is given what
/// to show and says how it ended, so the render samples and the coordinator drive it the same way.
struct HandoffConfirmSheet: View {
    /// The items, in order. The first three are listed; the rest are counted.
    let items: [HandoffItem]
    let candidates: [HandoffTarget]
    let preselected: HandoffTarget?
    var services = HandoffSheetServices()
    /// Where the request originated: requests from outside Flayer always ask and never show "以后直接转交，不再询问".
    var origin: HandoffOrigin = .inApp
    /// Set for a 网盘资源 request: the title and the watch state take the place of the link, and the "without asking" box is not drawn.
    var panSou: PanSouSheetInfo?
    let finish: (HandoffSheetDecision?) -> Void

    /// Precomputed byte sizes for visible `.torrent` files so `body` never performs filesystem `stat` calls on the main actor.
    private let torrentSizes: [URL: Int64]
    // SwiftUI's @State macro is unavailable under Command Line Tools: local state lives in FlayerLocal boxes.
    @StateObject private var modeBox: FlayerLocal<HandoffTarget.Kind>
    @StateObject private var localChoiceBox: FlayerLocal<String?>
    @StateObject private var rememberBox = FlayerLocal(false)
    /// Keyboard focus starts on the main button (Return runs it either way).
    @FocusState private var primaryFocused: Bool
    private var mode: HandoffTarget.Kind { modeBox.value }
    private var localChoice: String? { localChoiceBox.value }
    private var remember: Bool { rememberBox.value }

    init(items: [HandoffItem], candidates: [HandoffTarget], preselected: HandoffTarget?,
         services: HandoffSheetServices = HandoffSheetServices(), origin: HandoffOrigin = .inApp,
         panSou: PanSouSheetInfo? = nil, finish: @escaping (HandoffSheetDecision?) -> Void) {
        self.items = items
        self.candidates = candidates
        self.preselected = preselected
        self.services = services
        self.origin = origin
        self.panSou = panSou
        self.finish = finish
        var sizes: [URL: Int64] = [:]
        for item in items.prefix(3) {
            if case .torrentFile(let file) = item, sizes[file] == nil, let bytes = services.fileSize(file) {
                sizes[file] = bytes
            }
        }
        self.torrentSizes = sizes
        let start = preselected ?? candidates.first
        _modeBox = StateObject(wrappedValue: FlayerLocal(start?.kind ?? .bitTorrentClient))
        _localChoiceBox = StateObject(wrappedValue: FlayerLocal(start?.kind == .bitTorrentClient ? start?.bundleIdentifier : nil))
    }

    // MARK: Derived state

    private var kind: HandoffItem.Kind { items.first?.kind ?? .magnet }
    /// Requests from outside Flayer and 网盘资源 shares are confirmed every time: the "without asking" box is not there.
    var showsRememberToggle: Bool { panSou == nil && origin == .inApp }
    private var local: [HandoffTarget] { candidates.filter { $0.kind == .bitTorrentClient } }
    private var cloud: [HandoffTarget] { candidates.filter { $0.kind == .cloudDrive } }
    /// The two methods are offered only when both exist, and never for a share link (it has no local method).
    private var offersMethods: Bool { kind != .shareLink && !local.isEmpty && !cloud.isEmpty }

    private var target: HandoffTarget? {
        switch mode {
        case .cloudDrive: return cloud.first ?? local.first
        case .bitTorrentClient: return local.first { $0.bundleIdentifier == localChoice } ?? local.first ?? cloud.first
        }
    }

    /// The title of the sheet; a 网盘资源 request has its own.
    static func title(for kind: HandoffItem.Kind, panSou: PanSouSheetInfo?) -> String {
        panSou == nil ? title(for: kind) : FL("交给夸克保存")
    }

    static func title(for kind: HandoffItem.Kind) -> String {
        switch kind {
        case .magnet: return FL("转交磁力链接")
        case .torrentFile: return FL("转交种子文件")
        case .shareLink: return FL("保存分享链接")
        }
    }

    // MARK: Body

    var body: some View {
        UtilityPanelPage(title: Self.title(for: kind, panSou: panSou), titleInset: FlayerMetrics.settingsCardInset) {
            Section { recognisedCard }
            if let target {
                Section {
                    if offersMethods { methodRow }
                    handoverRow(target)
                    SettingsNote(text: note(for: target))
                    if let panSou {
                        panSouWatchRows(panSou)
                    }
                    rememberChoiceControl(isOn: $rememberBox.value)
                }
            } else {
                Section {
                    warningRow
                    SettingsNote(text: Self.noApplicationNote(for: kind))
                    if panSou != nil {
                        SettingsNote(text: HandoffPanSouRules.cannotSaveNote)
                    }
                }
            }
        } footer: {
            buttons
        }
        .defaultFocus($primaryFocused, true)
    }

    @ViewBuilder func rememberChoiceControl(isOn: Binding<Bool>) -> some View {
        if showsRememberToggle {
            Toggle(FL("以后直接转交，不再询问"), isOn: isOn)
                .toggleStyle(.checkbox)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Recognised card

    /// One form row inside the group: the group is the only surface, so the card's left edge lines up with the rows below it.
    /// Read by VoiceOver as one element: the names of the listed items, and their second lines with the count of the rest.
    @ViewBuilder private var recognisedCard: some View {
        if let panSou { panSouCard(panSou) } else { itemsCard }
    }

    /// The card of a 网盘资源 request: the result's title and what kind of share it is; never the link or the code.
    private func panSouCard(_ info: PanSouSheetInfo) -> some View {
        let lines = HandoffPanSouRules.cardLines(info)
        let caption = lines[1]
        let more = items.count > 1 ? FL("另外还有 \(items.count - 1) 条") : nil
        return VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            HStack(alignment: .center, spacing: FlayerSpace.md) {
                Image(systemName: Self.glyph(for: .shareLink))
                    .flayerFont(size: FlayerMetrics.handoffKindGlyphPointSize, weight: .regular)
                    .foregroundStyle(FlayerPalette.textSecondary)
                    .frame(width: FlayerMetrics.handoffKindGlyph, height: FlayerMetrics.handoffKindGlyph)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                    Text(verbatim: lines[0])
                        .flayerFont(.rowLabel)
                        .foregroundStyle(FlayerPalette.textPrimary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .flayerFullText(lines[0])
                    Text(verbatim: caption)
                        .flayerFont(.cardCaption)
                        .foregroundStyle(FlayerPalette.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let more {
                Text(more)
                    .flayerFont(.cardCaption)
                    .foregroundStyle(FlayerPalette.textSecondary)
                    .padding(.leading, FlayerMetrics.handoffKindGlyph + FlayerSpace.md)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, FlayerSpace.xxs)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(HandoffPanSouRules.cardLabel(title: info.title))
        .accessibilityValue(([caption] + [more].compactMap { $0 }).joined(separator: ", "))
    }

    /// 「Flayer 正在留意的文件夹」 with its value, the note of the state and the note that is always there.
    @ViewBuilder private func panSouWatchRows(_ info: PanSouSheetInfo) -> some View {
        LabeledContent {
            Text(verbatim: HandoffPanSouRules.folderValue(info.watch))
                .flayerFont(.rowLabel)
                .foregroundStyle(FlayerPalette.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .flayerFullText(HandoffPanSouRules.folderValue(info.watch))
        } label: {
            Text(FL("Flayer 正在留意的文件夹")).flayerFont(.rowLabel).foregroundStyle(FlayerPalette.textPrimary)
        }
        SettingsNote(text: HandoffPanSouRules.watchNote(info.watch))
        SettingsNote(text: HandoffPanSouRules.cannotSaveNote)
    }

    private var itemsCard: some View {
        let shown = Array(items.prefix(3))
        let names = shown.map(Self.firstLine(of:))
        let captions = shown.map { Self.secondLine(of: $0, fileSize: { torrentSizes[$0] }) }.filter { !$0.isEmpty }
        let more = items.count > 3 ? FL("另外还有 \(items.count - 3) 条") : nil
        return VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            ForEach(Array(shown.enumerated()), id: \.offset) { _, item in
                recognisedRow(item)
            }
            if let more {
                Text(more)
                    .flayerFont(.cardCaption)
                    .foregroundStyle(FlayerPalette.textSecondary)
                    .padding(.leading, FlayerMetrics.handoffKindGlyph + FlayerSpace.md)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, FlayerSpace.xxs)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(FL("识别到：\(verbatim: names.joined(separator: ", "))"))
        .accessibilityValue((captions + [more].compactMap { $0 }).joined(separator: ", "))
    }

    private func recognisedRow(_ item: HandoffItem) -> some View {
        let name = Self.firstLine(of: item)
        let caption = Self.secondLine(of: item, fileSize: { torrentSizes[$0] })
        return HStack(alignment: .center, spacing: FlayerSpace.md) {
            Image(systemName: Self.glyph(for: item.kind))
                .flayerFont(size: FlayerMetrics.handoffKindGlyphPointSize, weight: .regular)
                .foregroundStyle(FlayerPalette.textSecondary)
                .frame(width: FlayerMetrics.handoffKindGlyph, height: FlayerMetrics.handoffKindGlyph)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                Text(verbatim: name)
                    .flayerFont(.rowLabel)
                    .foregroundStyle(FlayerPalette.textPrimary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .flayerFullText(name)
                if !caption.isEmpty {
                    Text(verbatim: caption)
                        .flayerFont(.cardCaption)
                        .foregroundStyle(FlayerPalette.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    static func glyph(for kind: HandoffItem.Kind) -> String {
        switch kind {
        case .magnet: return "link"
        case .torrentFile: return "doc.badge.arrow.up"
        case .shareLink: return "link.badge.plus"
        }
    }

    /// The first line of the card: the magnet's name, the file's name, or the share link itself.
    static func firstLine(of item: HandoffItem) -> String {
        switch item {
        case .magnet(let magnet): return magnet.displayName ?? FL("未命名的磁力链接")
        case .torrentFile(let file): return file.lastPathComponent
        case .shareLink(let share): return share.link
        }
    }

    /// The second line: the start and end of the info-hash, the file size, or the extraction code.
    static func secondLine(of item: HandoffItem, fileSize: (URL) -> Int64?) -> String {
        switch item {
        case .magnet(let magnet):
            let parts = magnet.identity.split(separator: ":", maxSplits: 1).map(String.init)
            let hash = parts.last ?? magnet.identity
            let head = String(hash.prefix(6)), tail = String(hash.suffix(4))
            return "\(parts.first == "btmh" ? "btmh" : "btih") \(head)…\(tail)"
        case .torrentFile(let file):
            return fileSize(file).map(FlayerFileFacts.size) ?? ""
        case .shareLink(let share):
            return share.extractionCode.map { FL("提取码 \(verbatim: $0)") } ?? FL("没有提取码")
        }
    }

    // MARK: Method, application, note

    private var methodRow: some View {
        FlayerFittingSegmented(label: FL("转交方式"), selection: $modeBox.value, items: [
            FlayerSegmentItem(value: HandoffTarget.Kind.bitTorrentClient, title: FL("本机下载软件"), symbol: "arrow.down.circle"),
            FlayerSegmentItem(value: HandoffTarget.Kind.cloudDrive, title: FL("网盘云下载"), symbol: "icloud.and.arrow.down"),
        ])
    }

    private func handoverRow(_ target: HandoffTarget) -> some View {
        // An HStack, not LabeledContent: the label stays centred on the taller icon.
        HStack(spacing: FlayerSpace.sm) {
            Text(FL("交给"))
                .flayerFont(.rowLabel)
                .foregroundStyle(FlayerPalette.textPrimary)
                .fixedSize()
            Spacer(minLength: FlayerSpace.md)
            // The name, not the empty space, gives way first: the spacer shrinks to its minimum before the name is cut.
            HStack(spacing: FlayerSpace.sm) {
                HandoffAppIconView(icon: services.icon(target))
                Text(verbatim: target.displayName)
                    .flayerFont(.rowLabel)
                    .foregroundStyle(FlayerPalette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .flayerFullText(target.displayName)
                if target.kind == .bitTorrentClient, local.count > 1 {
                    Menu {
                        ForEach(local) { option in
                            Button {
                                localChoiceBox.value = option.bundleIdentifier
                            } label: {
                                if option.bundleIdentifier == target.bundleIdentifier {
                                    Label(option.displayName, systemImage: "checkmark")
                                } else {
                                    Text(verbatim: option.displayName)
                                }
                            }
                        }
                    } label: {
                        // A pill like the buttons below it, in the primary text colour (the value-style label was 3.9:1 in light mode).
                        HStack(spacing: FlayerSpace.xxs) {
                            Text(FL("更换")).flayerFont(.cardCaption, emphasized: true).lineLimit(1)
                            Image(systemName: "chevron.down").flayerFont(size: FlayerMetrics.handoffMenuChevronPointSize, weight: .semibold)
                                .accessibilityHidden(true)
                        }
                        .foregroundStyle(FlayerPalette.textPrimary)
                        .padding(.horizontal, FlayerMetrics.chipPadding)
                        .padding(.vertical, FlayerMetrics.chipVerticalPadding)
                        .frame(minHeight: FlayerMetrics.chipHeight)
                        .background(Capsule().fill(FlayerPalette.selectedFill))
                    }
                    // The borderless menu style draws only its own accent-coloured text and chevron and ignores the label's pill.
                    .menuStyle(.button)
                    .buttonStyle(FlayerPlainButtonStyle(focusShape: .capsule)).focusEffectDisabled()
                    .menuIndicator(.hidden)
                    .fixedSize()
                }
            }
            .layoutPriority(1)
        }
    }

    func note(for target: HandoffTarget) -> String {
        // The pasteboard includes a code for each share that has one, even if it is not the first item shown.
        let hasCode = items.contains { item in
            guard case .shareLink(let share) = item else { return false }
            return share.extractionCode != nil
        }
        return Self.note(for: kind, target: target, hasExtractionCode: hasCode)
    }

    /// The line under the application row: what to do next in the chosen application. By the kind of application as well as the
    /// method: a cloud drive that takes the link directly gets no advice about a client's download options.
    static func note(for kind: HandoffItem.Kind, target: HandoffTarget, hasExtractionCode: Bool = false) -> String {
        let name = unbreakable(target.displayName)
        let raw: String
        switch (target.method, kind) {
        case (.openDirectly, _):
            if let guidance = HandoffGuidance.playWhileDownloading(for: target, displayedName: name) {
                raw = guidance
            } else {
                raw = FL("点下面的按钮后会交给 \(verbatim: name)。在 \(verbatim: name) 里确认“云下载”任务即可。")
            }
        case (_, .shareLink) where !hasExtractionCode:
            raw = FL("点下面的按钮后，链接会复制好并打开 \(verbatim: name)。在 \(verbatim: name) 里打开链接，点“保存到网盘”。")
        case (_, .shareLink):
            raw = FL("点下面的按钮后，链接和提取码会复制好并打开 \(verbatim: name)。在 \(verbatim: name) 里打开链接，点“保存到网盘”。")
        case (_, .torrentFile) where target.kind == .bitTorrentClient:
            raw = FL("点下面的按钮后，文件会在访达中选中并打开 \(verbatim: name)。把文件拖进该应用的窗口即可。")
        case (_, .torrentFile):
            raw = FL("点下面的按钮后，文件会在访达中选中并打开 \(verbatim: name)。把文件拖进 \(verbatim: name) 的“云下载”即可。")
        default:
            raw = FL("点下面的按钮后，链接会复制好并打开 \(verbatim: name)。在 \(verbatim: name) 里找到“云下载”或“添加链接”，粘贴即可。")
        }
        return FlayerAppNameSpacing.format(raw, appName: name)
    }

    /// `name` with U+2060 WORD JOINER between neighbouring characters when either one is not ASCII, so a name without word boundaries
    /// (a CJK app name) wraps as a unit instead of in the middle. Spaces and Latin letters are left alone: those names wrap as usual.
    static func unbreakable(_ name: String) -> String {
        var result = ""
        var previous: Character?
        for character in name {
            if let previous, !previous.isWhitespace, !character.isWhitespace, !(previous.isASCII && character.isASCII) { result.append("\u{2060}") }
            result.append(character)
            previous = character
        }
        return result
    }

    static func primaryTitle(for target: HandoffTarget) -> String {
        let raw: String
        switch target.method {
        case .openDirectly: raw = FL("交给 \(verbatim: target.displayName)")
        case .copyAndOpen: raw = FL("复制并打开 \(verbatim: target.displayName)")
        case .revealAndOpen: raw = FL("在访达中显示并打开 \(verbatim: target.displayName)")
        }
        return FlayerAppNameSpacing.format(raw, appName: target.displayName)
    }

    // MARK: No application

    /// What the warning row says when nothing can take the item: each kind names what is missing.
    static func noApplicationWarning(for kind: HandoffItem.Kind) -> String {
        switch kind {
        case .magnet: return FL("没有找到能下载磁力链接的软件")
        case .torrentFile: return FL("没有找到能打开种子文件的软件")
        case .shareLink: return FL("没有找到能保存分享链接的网盘软件")
        }
    }

    static func noApplicationNote(for kind: HandoffItem.Kind) -> String {
        switch kind {
        case .magnet: return FL("Flayer 自己不下载。装一个支持磁力链接的下载软件后再试；Flayer 不会替你安装。")
        case .torrentFile: return FL("Flayer 自己不下载。装一个能打开种子文件的下载软件后再试；Flayer 不会替你安装。")
        case .shareLink: return FL("Flayer 不能自己保存分享链接。装好网盘软件后再试；Flayer 不会替你安装。")
        }
    }

    private var warningRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(FlayerPalette.warning)
                .accessibilityHidden(true)
            Text(Self.noApplicationWarning(for: kind))
                .flayerFont(.rowLabel)
                .foregroundStyle(FlayerPalette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Buttons

    @ViewBuilder private var buttons: some View {
        let cancel = SettingsButton(FL("取消"), isCancel: true) { finish(nil) }
        Group {
            if let target {
                let primary = SettingsButton(Self.primaryTitle(for: target), prominent: true, isDefault: true) {
                    finish(.confirm(target: target, remember: showsRememberToggle && remember))
                }
                .flayerLayoutProbe("handoff.primary")
                .focused($primaryFocused)
                arranged(cancel, primary)
            } else {
                let primary = SettingsButton(kind == .torrentFile ? FL("在访达中显示") : FL("复制链接"), prominent: true, isDefault: true) {
                    finish(.fallback)
                }
                .flayerLayoutProbe("handoff.primary")
                .focused($primaryFocused)
                arranged(cancel, primary)
            }
        }
        .padding(.horizontal, FlayerMetrics.settingsCardInset)
        .padding(.bottom, FlayerSpace.lg)
        .padding(.top, FlayerSpace.xs)
    }

    /// Side by side when they fit, one above the other when a long language needs the room; the main button stays the default.
    private func arranged<A: View, B: View>(_ cancel: A, _ primary: B) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: FlayerSpace.sm) {
                Spacer(minLength: 0)
                cancel
                primary
            }
            VStack(alignment: .trailing, spacing: FlayerSpace.sm) {
                primary
                cancel
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }
}

/// An application's icon at the size of the hand-off row.
struct HandoffAppIconView: View {
    let icon: HandoffIcon

    var body: some View {
        Group {
            switch icon {
            case .file(let url):
                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().interpolation(.high)
            case .symbol(let name):
                Image(systemName: name)
                    .flayerFont(size: FlayerMetrics.handoffAppIconGlyphPointSize, weight: .semibold)
                    .foregroundStyle(FlayerPalette.accent)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(RoundedRectangle(cornerRadius: FlayerRadius.iconTile, style: .continuous).fill(FlayerPalette.selectedFill))
            }
        }
        .frame(width: FlayerMetrics.handoffAppIcon, height: FlayerMetrics.handoffAppIcon)
        .accessibilityHidden(true)
    }
}
