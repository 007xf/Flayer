import AppKit
import SwiftUI

// The drive browser's tiles and rows (drive-browser spec 2.3, 2.4, 2.5, 3.4, 3.5, 4): the 16:9 tile of the grid, the row of the list, the
// pictures they show for each state, the generated tile, the dot, the bar and the check, the selection bar. The views take plain values
// (`DriveItemData`, the picture state) and closures; what a click does is `NASBrowserState.click`.

/// The pointer and the modifier keys of the click that is being handled (a button's action does not receive them).
enum DriveClickInput {
    static func current() -> (command: Bool, shift: Bool, count: Int, fromMouse: Bool) {
        guard let event = NSApp.currentEvent else { return (false, false, 1, false) }
        switch event.type {
        case .leftMouseUp, .leftMouseDown:
            return (event.modifierFlags.contains(.command), event.modifierFlags.contains(.shift), max(event.clickCount, 1), true)
        default:
            return (false, false, 1, false)
        }
    }
}

/// What a tile or a row needs besides the item: the way the click runs, the actions and the switches that change how it looks.
struct DriveItemContext {
    /// The seed of the generated picture (the series title, else the folder name).
    var seed = ""
    var isSelected = false
    var isFocused = false
    var historyOn = true
    /// A video is open (panel host): a subtitle file can be loaded.
    var mediaIsOpen = false
    var narrow = false
    var hoveredOverride: Bool?
    var click: (_ command: Bool, _ shift: Bool, _ count: Int, _ fromMouse: Bool) -> Void = { _, _, _, _ in }
    var play: () -> Void = {}
    var showDetail: (() -> Void)?
    var toggleWatched: () -> Void = {}
    /// A key of the browser pressed on this item (Return, ⌘Return); true when it was handled.
    var keyPress: (DriveKeyboard.Chord) -> Bool = { _ in false }
    /// Bare Space pressed on this tile or row: swallowed so the button does not activate; in the panel host over video it toggles play/pause.
    var onSpace: () -> Void = {}
}

extension View {
    /// Return opens the focused tile or row, ⌘Return plays a video (a folder enters), and bare Space never activates a tile or row.
    func driveItemKeys(_ context: DriveItemContext) -> some View {
        onKeyPress(keys: [.return], phases: .down) { press in
            if press.modifiers.contains(.command) {
                return context.keyPress(.commandReturn) ? .handled : .ignored
            }
            guard press.modifiers.isEmpty else { return .ignored }
            return context.keyPress(.returnKey) ? .handled : .ignored
        }
        .onKeyPress(keys: [.space], phases: .down) { press in
            guard press.modifiers.isEmpty else { return .ignored }
            context.onSpace()
            return .handled
        }
    }

    /// The actions of an item for VoiceOver, in the order of the context menu: 播放, 查看详情, 标记为已看 / 未看.
    func driveAccessibilityActions(_ item: DriveItemData, _ context: DriveItemContext) -> some View {
        accessibilityActions {
            if item.kind.isMedia {
                Button(FL("播放"), action: context.play)
                if let showDetail = context.showDetail { Button(FL("查看详情"), action: showDetail) }
                if context.historyOn { Button(item.phase == .watched ? FL("标记为未看") : FL("标记为已看"), action: context.toggleWatched) }
            }
        }
    }
}

// MARK: - Pictures

/// The loading picture: the quiet ground with the film glyph, a slow pulse between 55 % and 100 % (1.2 s, ease in and out). Static with Reduce Motion
/// and in offscreen pictures.
struct DriveLoadingPicture: View {
    @StateObject private var pulsing = FlayerLocal(false)
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private var animates: Bool { !reduceMotion && !FlayerSnapshotMode.isActive }

    var body: some View {
        Rectangle().fill(FlayerPalette.quietFill)
            .overlay(Image(systemName: "film").font(.flayerGlyph(FlayerMetrics.posterPlaceholderGlyph)).foregroundStyle(FlayerPalette.textTertiary)
                .opacity(animates && !pulsing.value ? 0.55 : 1)
                .accessibilityHidden(true))
            .onAppear {
                guard animates else { return }
                withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true)) { pulsing.value = true }
            }
    }
}

/// A picture made in code: the poster palette of the series as a diagonal gradient, `第 3 集` (or the first character of the title) large in white,
/// a small film glyph bottom-left. No third-party picture and no text from the file other than the title or the number. With Increase Contrast the
/// ground is darker, so that white keeps at least 4.5:1.
struct DriveGeneratedTile: View {
    let seed: String
    let label: String?
    /// A glyph in place of the label (audio files).
    var centerSymbol: String?
    /// The small film glyph bottom-left (left out under the no-data chip, which takes the corner).
    var showsFilmGlyph = true
    /// Compact size for list thumbnails: smaller label with bottom clearance when the no-data chip sits in the corner.
    var compact = false
    @Environment(\.flayerIncreaseContrast) private var increaseContrast

    private var hasTextLabel: Bool {
        guard centerSymbol == nil, let label else { return false }
        return !label.isEmpty
    }

    var body: some View {
        let ground = DriveGeneratedGround.colors(seed: seed, increasedContrast: increaseContrast)
        LinearGradient(colors: [Color(nsColor: ground.top), Color(nsColor: ground.bottom)], startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay {
                if let centerSymbol {
                    Image(systemName: centerSymbol).font(.flayerGlyph(compact ? 18 : FlayerMetrics.posterPlaceholderGlyph + 6)).foregroundStyle(FlayerPalette.OnVideo.text)
                        .flayerShadow(.textOnVideo)
                } else if let label, !label.isEmpty {
                    Text(label).flayerFont(compact ? .cardTitle : .heroTitle).foregroundStyle(FlayerPalette.OnVideo.text).lineLimit(1)
                        .minimumScaleFactor(compact ? 0.65 : 0.4)
                        .padding(.horizontal, compact ? FlayerSpace.sm : FlayerSpace.md)
                        .padding(.bottom, compact && !showsFilmGlyph ? 18 : 0)
                        .flayerShadow(.textOnVideo)
                } else {
                    Image(systemName: "film").font(.flayerGlyph(compact ? 18 : FlayerMetrics.posterPlaceholderGlyph + 6)).foregroundStyle(FlayerPalette.OnVideo.text)
                        .flayerShadow(.textOnVideo)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if showsFilmGlyph, centerSymbol != nil || hasTextLabel {
                    Image(systemName: "film").font(.flayerGlyph(compact ? 10 : 14)).foregroundStyle(FlayerPalette.OnVideo.text.opacity(0.7))
                        .padding(compact ? FlayerSpace.xs : FlayerSpace.sm)
                }
            }
            .accessibilityHidden(true)
    }
}

/// Small failure chip over a generated tile (`无数据`, `超时`, `已达上限`, `未读出`). Hidden from VoiceOver
/// because the tile's spoken label announces the failure status.
struct DrivePictureFailureChip: View {
    let chip: DrivePictureChip
    var showsText = true

    var body: some View {
        HStack(spacing: FlayerSpace.xs) {
            Image(systemName: chip.symbol).font(.flayerGlyph(11, weight: .semibold))
            if showsText { Text(chip.title).flayerFont(.micro).lineLimit(1) }
        }
        .foregroundStyle(FlayerPalette.OnVideo.text)
        .padding(.horizontal, FlayerSpace.sm).padding(.vertical, FlayerSpace.xs)
        .background(RoundedRectangle(cornerRadius: FlayerRadius.xxs, style: .continuous).fill(FlayerPalette.OnVideo.hudFill))
        .padding(FlayerSpace.sm)
        .accessibilityHidden(true)
    }
}

/// The picture of an item for each of its states (spec 2.3): a folder, a subtitle file, and a video or audio file by its picture state.
struct DriveItemPicture: View {
    let item: DriveItemData
    let state: DrivePictureState?
    let image: NSImage?
    let seed: String
    var compact = false
    @Environment(\.flayerReduceMotion) private var reduceMotion

    var body: some View {
        switch item.kind {
        case .folder: folderPicture
        case .subtitle: glyph("captions.bubble", size: 24)
        case .audio: generated(centerSymbol: "music.note")
        case .video: videoPicture
        }
    }

    @ViewBuilder private var folderPicture: some View {
        if let image {
            Rectangle().fill(FlayerPalette.quietFill)
                .overlay(Image(nsImage: image).resizable().aspectRatio(contentMode: .fill).transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion)))
                .clipped()
                .overlay(alignment: .bottomLeading) {
                    Image(systemName: "folder.fill")
                        .font(.flayerGlyph(12, weight: .semibold))
                        .foregroundStyle(FlayerPalette.OnVideo.text)
                        .frame(width: 24, height: 24)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: FlayerRadius.xs, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: FlayerRadius.xs, style: .continuous).strokeBorder(FlayerPalette.OnImage.secondaryStroke, lineWidth: FlayerMetrics.outlineWidth))
                        .environment(\.colorScheme, .dark)
                        .padding(FlayerSpace.sm)
                        .accessibilityHidden(true)
                }
        } else {
            glyph("folder.fill", size: 28)
        }
    }

    private func glyph(_ symbol: String, size: CGFloat) -> some View {
        Rectangle().fill(FlayerPalette.quietFill)
            .overlay(Image(systemName: symbol).font(.flayerGlyph(size)).foregroundStyle(FlayerPalette.textTertiary).accessibilityHidden(true))
    }

    private func generated(centerSymbol: String? = nil) -> some View {
        DriveGeneratedTile(seed: seed, label: DriveGeneratedLabel.text(title: item.title, episode: item.episode), centerSymbol: centerSymbol,
                           showsFilmGlyph: DrivePictureChip(state: state) == nil, compact: compact)
    }

    @ViewBuilder private var videoPicture: some View {
        switch state ?? .loading {
        case .loading: DriveLoadingPicture()
        case .picture:
            if let image {
                Rectangle().fill(FlayerPalette.quietFill)
                    .overlay(Image(nsImage: image).resizable().aspectRatio(contentMode: .fill).transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion)))
                    .clipped()
            } else {
                DriveLoadingPicture()
            }
        case .noData, .generated: generated()
        }
    }
}

// MARK: - Grid tile

/// A tile of the grid: a `FlayerPosterTile` at 16:9 with the drive browser's differences (leading two-line title, the dot, the selection outline,
/// the no-data chip). The picture's state lives in `DriveTilePicture`; a tile that has none (folders, subtitle files) is drawn at once.
struct DriveGridTile: View {
    let item: DriveItemData
    let picture: DriveTilePicture?
    var folderPicture: DriveFolderPicture?
    let context: DriveItemContext
    var reserveTitleLines = false
    var onAppearEntry: () -> Void = {}
    var onDisappearEntry: () -> Void = {}

    var body: some View {
        Group {
            if let picture {
                Observed(picture: picture, item: item, context: context, reserveTitleLines: reserveTitleLines)
                    .id(ObjectIdentifier(picture))
            } else if let folderPicture {
                ObservedFolder(picture: folderPicture, item: item, context: context, reserveTitleLines: reserveTitleLines)
                    .id(ObjectIdentifier(folderPicture))
            } else {
                DriveGridTileBody(item: item, state: nil, image: nil, context: context, reserveTitleLines: reserveTitleLines)
            }
        }
        .onAppear(perform: onAppearEntry)
        .onDisappear(perform: onDisappearEntry)
    }

    /// Follows the model's state and tells it when the tile comes into view and leaves.
    private struct Observed: View {
        @ObservedObject var picture: DriveTilePicture
        let item: DriveItemData
        let context: DriveItemContext
        var reserveTitleLines = false

        var body: some View {
            DriveGridTileBody(item: item, state: picture.state, image: picture.image, context: context, reserveTitleLines: reserveTitleLines)
                .onAppear { picture.appear() }
                .onDisappear { picture.disappear() }
        }
    }

    private struct ObservedFolder: View {
        @ObservedObject var picture: DriveFolderPicture
        let item: DriveItemData
        let context: DriveItemContext
        var reserveTitleLines = false

        var body: some View {
            DriveGridTileBody(item: item, state: nil, image: picture.image, context: context, reserveTitleLines: reserveTitleLines)
                .onAppear { picture.appear() }
                .onDisappear { picture.disappear() }
        }
    }
}

struct DriveGridTileBody: View {
    let item: DriveItemData
    let state: DrivePictureState?
    let image: NSImage?
    let context: DriveItemContext
    var reserveTitleLines = false
    @Environment(\.flayerReduceMotion) private var reduceMotion

    private var isNoData: Bool { state == .noData }
    private var chip: DrivePictureChip? { item.kind == .video ? DrivePictureChip(state: state) : nil }

    private var caption: String? { isNoData ? FL("网盘没有送来数据") : item.caption }

    private var help: String {
        if item.kind == .subtitle, !context.mediaIsOpen { return FL("播放视频时可以加载这个字幕") }
        return item.displayFileName
    }

    private var extraActions: [FlayerTileAction] {
        guard item.kind.isMedia else { return [] }
        var actions: [FlayerTileAction] = []
        if let showDetail = context.showDetail { actions.append(FlayerTileAction(title: FL("查看详情"), run: showDetail)) }
        if context.historyOn {
            actions.append(FlayerTileAction(title: item.phase == .watched ? FL("标记为未看") : FL("标记为已看"), run: context.toggleWatched))
        }
        return actions
    }

    var body: some View {
        FlayerPosterTile(title: item.title, caption: caption, image: nil, progress: item.progress, isFinished: item.isFinished, help: help,
                         aspect: 16.0 / 9.0, playOnHover: item.kind.isMedia ? context.play : nil, textAlignment: .leading, titleLineLimit: 2,
                         reserveTitleLines: reserveTitleLines,
                         showsUnwatchedDot: item.showsUnwatchedDot, isSelected: context.isSelected,
                         pictureContent: AnyView(DriveItemPicture(item: item, state: state, image: image, seed: context.seed)),
                         pictureChip: chip.map { chip in { hovering in AnyView(DrivePictureFailureChip(chip: chip).opacity(hovering ? 0 : 1)) } },
                         captionIsWarning: isNoData,
                         spokenTitle: DriveItemText.spokenTitle(title: item.title, kind: item.kind, chip: chip),
                         spokenValueOverride: item.kind.isMedia ? DriveItemText.spokenValue(caption: caption, state: item.watch)
                             : (item.kind == .folder ? (item.isFinished ? FL("已看完") : "") : nil),
                         extraActions: extraActions,
                         action: { let click = DriveClickInput.current(); context.click(click.command, click.shift, click.count, click.fromMouse) })
            .driveItemKeys(context)
            .padding(FlayerSpace.xs)
            .background(RoundedRectangle(cornerRadius: FlayerRadius.sm + FlayerSpace.xs, style: .continuous)
                .fill(context.isSelected ? AnyShapeStyle(FlayerPalette.selectedFill) : AnyShapeStyle(Color.clear)))
            .opacity(item.kind == .subtitle ? FlayerDisabledLook.controlOpacity : 1)
            .animation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion), value: item.phase)
    }
}

// MARK: - List row

/// A row of the list: a 128 x 72 thumbnail, the title, the file name, the facts, and the status column (a check, a bar, a dot). On the hovered or
/// keyboard-focused row the status column is replaced by the marking button, so the row's height never changes.
struct DriveListRow: View {
    let item: DriveItemData
    let picture: DriveTilePicture?
    var folderPicture: DriveFolderPicture?
    let context: DriveItemContext
    var onAppearEntry: () -> Void = {}
    var onDisappearEntry: () -> Void = {}

    var body: some View {
        Group {
            if let picture {
                Observed(picture: picture, item: item, context: context)
                    .id(ObjectIdentifier(picture))
            } else if let folderPicture {
                ObservedFolder(picture: folderPicture, item: item, context: context)
                    .id(ObjectIdentifier(folderPicture))
            } else {
                DriveListRowBody(item: item, state: nil, image: nil, context: context)
            }
        }
        .onAppear(perform: onAppearEntry)
        .onDisappear(perform: onDisappearEntry)
    }

    private struct Observed: View {
        @ObservedObject var picture: DriveTilePicture
        let item: DriveItemData
        let context: DriveItemContext

        var body: some View {
            DriveListRowBody(item: item, state: picture.state, image: picture.image, context: context)
                .onAppear { picture.appear() }
                .onDisappear { picture.disappear() }
        }
    }

    private struct ObservedFolder: View {
        @ObservedObject var picture: DriveFolderPicture
        let item: DriveItemData
        let context: DriveItemContext

        var body: some View {
            DriveListRowBody(item: item, state: nil, image: picture.image, context: context)
                .onAppear { picture.appear() }
                .onDisappear { picture.disappear() }
        }
    }
}

struct DriveListRowBody: View {
    let item: DriveItemData
    let state: DrivePictureState?
    let image: NSImage?
    let context: DriveItemContext

    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.flayerHoverOverride) private var hoverOverride
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerTextScale) private var textScale

    private var isHovering: Bool { context.hoveredOverride ?? hoverOverride ?? hovering.value }
    static func showsInlineMarkButton(isHovering: Bool, isFocused: Bool) -> Bool { isHovering || isFocused }
    private var showsMarkButton: Bool { Self.showsInlineMarkButton(isHovering: isHovering, isFocused: context.isFocused) }
    private var isNoData: Bool { state == .noData }
    private var chip: DrivePictureChip? { item.kind == .video ? DrivePictureChip(state: state) : nil }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: FlayerRadius.control, style: .continuous) }
    private var thumbnail: CGSize { DriveGridMetrics.thumbnailSize(narrow: context.narrow) }
    /// The status column: sized for the status text in narrow windows (where the inline mark button is icon-only), and
    /// for the wide mark button's label otherwise so no translation is cut.
    private var statusWidth: CGFloat {
        if context.narrow {
            let font = FlayerFit.nsFont(.cardCaption, scale: textScale)
            let widest = [FL("已看完"), FL("未看")].map { FlayerFit.textWidth($0, font: font) }.max() ?? 0
            return max(88, ceil(widest) + FlayerMetrics.minimumTextSize + FlayerSpace.xs + FlayerSpace.sm)
        }
        let font = FlayerFit.nsFont(.cardCaption, scale: textScale, emphasized: true)
        let widest = [FL("标记为已看"), FL("标记为未看")].map { FlayerFit.textWidth($0, font: font) }.max() ?? 0
        // Chip padding on both sides, the glyph, its gap, and slack so long labels (e.g. ru) never truncate.
        return max(FlayerMetrics.detailEpisodeStatusWidth, ceil(widest) + FlayerMetrics.chipPadding * 2 + FlayerMetrics.capsuleGlyph + FlayerMetrics.capsuleGap + FlayerSpace.xl)
    }

    private var help: String {
        if item.kind == .subtitle, !context.mediaIsOpen { return FL("播放视频时可以加载这个字幕") }
        return item.displayFileName
    }

    var body: some View {
        ZStack(alignment: .trailing) {
            Button(action: { let click = DriveClickInput.current(); context.click(click.command, click.shift, click.count, click.fromMouse) }) {
                HStack(spacing: FlayerSpace.md) {
                    DriveItemPicture(item: item, state: state, image: image, seed: context.seed, compact: true)
                        .frame(width: thumbnail.width, height: thumbnail.height)
                        .clipShape(RoundedRectangle(cornerRadius: FlayerRadius.xs, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: FlayerRadius.xs, style: .continuous).strokeBorder(FlayerPalette.hairline, lineWidth: FlayerMetrics.outlineWidth))
                        .overlay { selectionOutline }
                        .overlay(alignment: .bottomLeading) { failureChip }
                    texts
                    Spacer(minLength: FlayerSpace.sm)
                    Color.clear.frame(width: statusWidth, height: 1)
                }
                .padding(.vertical, FlayerSpace.sm).padding(.horizontal, FlayerSpace.sm)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(shape.fill(rowFill))
                .contentShape(Rectangle())
                .opacity(item.kind == .subtitle ? FlayerDisabledLook.controlOpacity : 1)
            }
            .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(FlayerRadius.control))).focusEffectDisabled()
            .help(help)
            .accessibilityLabel(DriveItemText.listSpokenLabel(title: item.title, displayFileName: item.displayFileName, kind: item.kind, chip: chip))
            .accessibilityValue(item.kind.isMedia ? DriveItemText.spokenValue(caption: isNoData ? FL("网盘没有送来这个文件的数据，可能也无法播放") : item.facts, state: item.watch) : "")
            .accessibilityAddTraits(context.isSelected ? .isSelected : [])
            .driveAccessibilityActions(item, context)
            .driveItemKeys(context)
            statusColumn
                .padding(.trailing, FlayerSpace.sm)
        }
        .onHover { hovering.value = $0 }
    }

    private var rowFill: AnyShapeStyle {
        if context.isSelected { return AnyShapeStyle(FlayerPalette.selectedFill) }
        return showsMarkButton ? AnyShapeStyle(FlayerPalette.quietFill) : AnyShapeStyle(Color.clear)
    }

    @ViewBuilder private var selectionOutline: some View {
        if context.isSelected {
            RoundedRectangle(cornerRadius: FlayerRadius.xs, style: .continuous)
                .strokeBorder(FlayerPalette.accent, lineWidth: FlayerMetrics.selectionOutlineWidth)
        }
    }

    @ViewBuilder private var failureChip: some View {
        if let chip { DrivePictureFailureChip(chip: chip, showsText: false).padding(-FlayerSpace.xs) }
    }

    // Text column

    private var texts: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
            Text(item.title).flayerFont(.rowLabel, emphasized: true).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1).truncationMode(.tail)
            switch item.kind {
            case .folder:
                Text(FL("文件夹")).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1)
            case .subtitle:
                Text(item.caption ?? "").flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1)
            case .video, .audio:
                Text(item.displayFileName).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1).truncationMode(.middle)
                if isNoData {
                    Text(FL("网盘没有送来这个文件的数据，可能也无法播放")).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.warning).lineLimit(1)
                } else if let facts = item.facts {
                    Text(facts).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textTertiary).lineLimit(1)
                }
            }
        }
    }

    // Status column

    @ViewBuilder private var statusColumn: some View {
        Group {
            switch item.kind {
            case .folder:
                Image(systemName: "chevron.right").font(.flayerGlyph(FlayerMetrics.minimumTextSize, weight: .semibold)).foregroundStyle(FlayerPalette.textTertiary)
                    .accessibilityHidden(true)
            case .subtitle:
                EmptyView()
            case .video, .audio:
                if showsMarkButton { markButton } else { status }
            }
        }
        .frame(width: statusWidth, alignment: .trailing)
        .animation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion), value: showsMarkButton)
    }

    @ViewBuilder private var markButton: some View {
        let isWatched = item.phase == .watched
        let title = isWatched ? FL("标记为未看") : FL("标记为已看")
        let symbol = isWatched ? "checkmark.circle.badge.xmark" : "checkmark"
        if context.narrow {
            FlayerIconButton(symbol: symbol, label: title, size: FlayerMetrics.rowButton, isEnabled: context.historyOn, action: context.toggleWatched)
                .focusable(false)
                .help(context.historyOn ? title : FL("记录播放历史已关闭，无法标记"))
                .transition(.opacity)
        } else {
            FlayerCapsuleButton(title: title, symbol: symbol, style: .surfaceSecondary, size: .chip,
                                isEnabled: context.historyOn, action: context.toggleWatched)
                .fixedSize(horizontal: true, vertical: false)
                .focusable(false)
                .help(context.historyOn ? "" : FL("记录播放历史已关闭，无法标记"))
                .transition(.opacity)
        }
    }

    @ViewBuilder private var status: some View {
        switch item.status {
        case .watched:
            HStack(spacing: FlayerSpace.xs) {
                Image(systemName: "checkmark.circle.fill").font(.flayerGlyph(FlayerMetrics.minimumTextSize, weight: .semibold)).accessibilityHidden(true)
                Text(FL("已看完")).lineLimit(1)
            }
            .flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
        case .inProgress(let fraction, let remaining):
            VStack(alignment: .trailing, spacing: FlayerSpace.xs) {
                FlayerProgressBar(fraction: fraction).frame(width: 72)
                if let remaining { Text(remaining).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1) }
            }
        case .unwatched:
            HStack(spacing: FlayerSpace.xs) {
                Circle().fill(FlayerPalette.accent).frame(width: FlayerMetrics.chipDot, height: FlayerMetrics.chipDot).accessibilityHidden(true)
                Text(FL("未看")).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1)
            }
        }
    }
}

// MARK: - Selection bar

/// The bar at the bottom of the page while something is selected: how many, the two marks, play, cancel. 44 high, glass, centred,
/// using the full bar whenever it fits (shortening labels before collapsing to compact on genuinely narrow windows).
struct DriveSelectionBar: View {
    let count: Int
    let historyOn: Bool
    let markWatched: () -> Void
    let markUnwatched: () -> Void
    let play: () -> Void
    let cancel: () -> Void

    private static let maximumWidth: CGFloat = 920

    private var countText: String { count == 1 ? FL("已选 1 项") : FL("已选 \(count) 项") }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            barPlate { fullBar }
            barPlate { shortFullBar }
            barPlate { compactBar }
        }
        .frame(maxWidth: Self.maximumWidth)
        .padding(.horizontal, FlayerSpace.lg)
        .accessibilityElement(children: .contain)
    }

    private func barPlate<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, FlayerSpace.md)
            .frame(height: 44)
            .flayerGlass(.chrome, cornerRadius: FlayerRadius.md)
    }

    private var fullBar: some View {
        HStack(spacing: FlayerSpace.sm) {
            Text(countText).flayerFont(.cardTitle).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1)
            Spacer(minLength: FlayerSpace.md)
            FlayerCapsuleButton(title: FL("标记为已看"), symbol: "checkmark", style: .surfaceSecondary, size: .chip, isEnabled: historyOn, action: markWatched)
                .help(historyOn ? "" : FL("记录播放历史已关闭，无法标记"))
            FlayerCapsuleButton(title: FL("标记为未看"), symbol: "checkmark.circle.badge.xmark", style: .surfaceSecondary, size: .chip, isEnabled: historyOn, action: markUnwatched)
                .help(historyOn ? "" : FL("记录播放历史已关闭，无法标记"))
            FlayerCapsuleButton(title: FL("播放所选"), style: .surfacePrimary, size: .chip, action: play)
            // Esc is the page's (levelKeys): it clears a filter before the selection.
            FlayerCapsuleButton(title: FL("取消选择"), style: .surfaceSecondary, size: .chip, action: cancel)
        }
    }

    /// Shorter full bar for longer languages (en / de / ru): keeps both marking actions directly on the bar using dedicated short action labels, with an icon button for Clear Selection.
    private var shortFullBar: some View {
        HStack(spacing: FlayerSpace.sm) {
            Text(countText).flayerFont(.cardTitle).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1)
            Spacer(minLength: FlayerSpace.sm)
            FlayerCapsuleButton(title: FL("标为已看"), symbol: "checkmark", style: .surfaceSecondary, size: .chip, isEnabled: historyOn, action: markWatched)
                .accessibilityLabel(FL("标记为已看"))
                .help(historyOn ? FL("标记为已看") : FL("记录播放历史已关闭，无法标记"))
            FlayerCapsuleButton(title: FL("标为未看"), symbol: "checkmark.circle.badge.xmark", style: .surfaceSecondary, size: .chip, isEnabled: historyOn, action: markUnwatched)
                .accessibilityLabel(FL("标记为未看"))
                .help(historyOn ? FL("标记为未看") : FL("记录播放历史已关闭，无法标记"))
            FlayerCapsuleButton(title: FL("播放所选"), style: .surfacePrimary, size: .chip, action: play)
            FlayerIconButton(symbol: "xmark", label: FL("取消选择"), size: FlayerMetrics.chipHeight, action: cancel)
                .help(FL("取消选择"))
        }
    }

    private var compactBar: some View {
        HStack(spacing: FlayerSpace.sm) {
            Text(countText).flayerFont(.cardTitle).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1)
            Spacer(minLength: FlayerSpace.sm)
            FlayerCapsuleButton(title: FL("播放所选"), style: .surfacePrimary, size: .chip, action: play)
            Menu {
                Button(FL("标记为已看"), action: markWatched).disabled(!historyOn)
                Button(FL("标记为未看"), action: markUnwatched).disabled(!historyOn)
                Divider()
                Button(FL("取消选择"), action: cancel)
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.flayerGlyph(FlayerMetrics.rowButton * 0.46, weight: .semibold))
                    .foregroundStyle(FlayerPalette.textPrimary)
                    .frame(width: FlayerMetrics.chipHeight, height: FlayerMetrics.chipHeight)
                    .contentShape(Circle())
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden)
            .fixedSize()
            .help(FL("更多选项"))
            .accessibilityLabel(FL("更多选项"))
        }
    }
}
