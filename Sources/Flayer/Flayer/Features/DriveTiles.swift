import AppKit
import Combine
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
    var disconnected = false
    var pictureOpacity: Double { disconnected ? 0.5 : 1 }
    var hoveredOverride: Bool?
    var click: (_ command: Bool, _ shift: Bool, _ count: Int, _ fromMouse: Bool) -> Void = { _, _, _, _ in }
    var play: () -> Void = {}
    var showDetail: (() -> Void)?
    var toggleWatched: () -> Void = {}
    /// A key of the browser pressed on this item (Return, ⌘Return); true when it was handled.
    var keyPress: (DriveKeyboard.Chord) -> Bool = { _ in false }
    /// Bare Space pressed on this tile or row: swallowed so the button does not activate; in the panel host over video it toggles play/pause.
    var onSpace: () -> Void = {}
    /// The pointer or the keyboard comes to rest on a folder; and it leaves.
    var rest: () -> Void = {}
    var leave: () -> Void = {}
    /// Who is on screen, where the grid and the list stand over each other for a moment.
    var sight: DriveSight?
}

/// Counts the places in which a thing is on screen. While the listing changes from the grid to the list both are there, and the one that goes
/// must not take the pictures away from the one that has come.
@MainActor final class DriveSight: ObservableObject {
    private var places: [AnyHashable: Int] = [:]

    func came(_ id: AnyHashable) { places[id, default: 0] += 1 }

    /// True when that was the last place.
    func left(_ id: AnyHashable) -> Bool {
        let rest = (places[id] ?? 1) - 1
        places[id] = rest > 0 ? rest : nil
        return rest <= 0
    }
}

extension View {
    /// One stop of the keyboard whether or not the system's keyboard navigation reaches buttons, like every tile and line of the room. What
    /// answers a key goes after this; the button inside no longer has the focus itself, so whoever uses it draws the ring.
    func driveItemStop() -> some View { focusable(false).focusable().focusEffectDisabled() }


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
            // Stands still while the settings lie over the page, and goes on afterwards.
            .onChange(of: animates) { _, now in
                withTransaction(Transaction(animation: nil)) { pulsing.value = false }
                if now { withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true)) { pulsing.value = true } }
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
    /// A thing without any picture, drawn like a title card: the label in the middle, and large, faint and cut off at the right behind it. No glyph.
    var ghost = false
    @Environment(\.flayerIncreaseContrast) private var increaseContrast

    private var hasTextLabel: Bool {
        guard centerSymbol == nil, let label else { return false }
        return !label.isEmpty
    }

    var body: some View {
        let ground = DriveGeneratedGround.colors(seed: seed, increasedContrast: increaseContrast)
        LinearGradient(colors: [Color(nsColor: ground.top), Color(nsColor: ground.bottom)], startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay {
                if ghost, centerSymbol == nil, let label {
                    DriveGhostLetter(label: label)
                }
            }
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
                } else if !ghost {
                    Image(systemName: "film").font(.flayerGlyph(compact ? 18 : FlayerMetrics.posterPlaceholderGlyph + 6)).foregroundStyle(FlayerPalette.OnVideo.text)
                        .flayerShadow(.textOnVideo)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if showsFilmGlyph, !ghost, centerSymbol != nil || hasTextLabel {
                    Image(systemName: "film").font(.flayerGlyph(compact ? 10 : 14)).foregroundStyle(FlayerPalette.OnVideo.text.opacity(0.7))
                        .flayerPosterCornerPadding(compact ? FlayerSpace.xs : FlayerSpace.sm)
                }
            }
            .accessibilityHidden(true)
    }
}

/// The large faint letter behind the words of a title card, cut off at the right.
struct DriveGhostLetter: View {
    let label: String

    /// Its size as a share of the picture's height, how far its middle lies right of the picture's, and how white it is. Any larger, and of 山 or 北
    /// only bars are left.
    private static let size: CGFloat = 1.25, shift: CGFloat = 0.62, white = 0.10
    /// A number of several digits begins here instead (a share of the width), so that its first digit is whole.
    private static let numberStart: CGFloat = 0.34

    var body: some View {
        GeometryReader { proxy in
            Text(label).font(.flayerGlyph(proxy.size.height * Self.size, weight: .bold)).lineLimit(1).fixedSize()
                .foregroundStyle(FlayerPalette.OnVideo.text.opacity(Self.white))
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: label.count > 1 ? .leading : .center)
                .offset(x: label.count > 1 ? proxy.size.width * Self.numberStart : proxy.size.height * Self.shift)
        }
        .clipped()
        .allowsHitTesting(false)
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
        .flayerPosterCornerPadding(FlayerSpace.sm)
        .accessibilityHidden(true)
    }
}

/// The sign every picture of a folder carries, so that it is not taken for a film. The words say it as well.
struct DriveFolderSign: View {
    var compact = false
    @Environment(\.flayerReduceTransparency) private var reduceTransparency

    var body: some View {
        let side: CGFloat = compact ? 18 : 24
        Image(systemName: "folder.fill").font(.flayerGlyph(compact ? 9 : 12, weight: .semibold))
            .foregroundStyle(Color.white)
            .frame(width: side, height: side)
            .background(Circle().fill(reduceTransparency ? Color.black.opacity(0.80) : RoomPalette.markOnPicture))
            .flayerPosterCornerPadding(compact ? FlayerSpace.xs : FlayerSpace.sm)
            .accessibilityHidden(true)
    }
}

/// The season on a picture that several folders share: at the top left, on a shadow that ends before the figure of the picture. The small picture of a row
/// has room for the number only, and none of this for season 0 (特别篇), where "0" would say nothing. A screen reader has the folder's name.
struct DriveSeasonMark: View {
    let season: Int
    var compact = false

    static let shade = 0.60, shadeWidth: CGFloat = 0.70

    var body: some View {
        if !compact || season != 0 { mark }
    }

    private var mark: some View {
        LinearGradient(stops: [.init(color: .black.opacity(Self.shade), location: 0), .init(color: .clear, location: Self.shadeWidth)], startPoint: .leading, endPoint: .trailing)
            .overlay(alignment: .topLeading) {
                Group {
                    if compact { Text(verbatim: "\(season)").font(.flayerGlyph(14, weight: .semibold)).monospacedDigit() }
                    else { Text(TitleDetailText.season(season)).flayerFont(.roomShelf).lineLimit(1).minimumScaleFactor(0.7) }
                }
                .foregroundStyle(FlayerPalette.OnVideo.text)
                .padding(compact ? FlayerSpace.sm - 2 : FlayerSpace.gap)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// The picture of a folder: its own; a quiet dark ground while one may still come; or the blank with the first letter of its name.
struct DriveFolderFace: View {
    let name: String
    let image: NSImage?
    var isAwaited = false
    /// The season the folder holds, where the folders beside it would have the same picture.
    var season: Int?
    /// How many posters stand side by side in `image`.
    var strips = 1
    var compact = false
    @Environment(\.flayerReduceMotion) private var reduceMotion

    /// The first letter or numeral of the name; whatever it begins with where it has none.
    static func letter(of name: String) -> String? {
        (name.first { $0.isLetter || $0.isNumber } ?? name.first { !$0.isWhitespace }).map { String($0).uppercased() }
    }

    /// What is drawn; a change of it fades.
    private enum Shown: Hashable { case picture(ObjectIdentifier), waiting, blank }
    private var shown: Shown { image.map { .picture(ObjectIdentifier($0)) } ?? (isAwaited ? .waiting : .blank) }

    var body: some View {
        ZStack {
            if let image {
                // Built like the picture of a video, so that one image looks the same on both.
                // Between the strips of a collage the ground of the page is seen.
                Rectangle().fill(FlayerPalette.quietFill).opacity(strips > 1 ? 0 : 1)
                    .overlay(Image(nsImage: image).resizable().aspectRatio(contentMode: .fill))
                    .clipped()
                    .overlay { RoomTileStripEdges(count: strips, pixelWidth: image.size.width) }
                    .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            } else if isAwaited {
                Color.black.overlay(Color(nsColor: DriveGeneratedGround.colors(seed: name, increasedContrast: false).top).opacity(0.40))
                    .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            } else {
                DriveGeneratedTile(seed: name, label: Self.letter(of: name), compact: compact, ghost: true)
                    .transition(FlayerMotion.transition(.fade, reduceMotion: reduceMotion))
            }
        }
        .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: shown)
        .overlay { if let season, image != nil { DriveSeasonMark(season: season, compact: compact) } }
        // A collage has a poster in the lower corner, and a poster often has its title there. It never carries a season, so the upper one is free.
        .overlay(alignment: strips > 1 ? .topLeading : .bottomLeading) { DriveFolderSign(compact: compact) }
    }
}

/// The picture of an item for each of its states (spec 2.3): a folder, a subtitle file, and a video or audio file by its picture state.
struct DriveItemPicture: View {
    let item: DriveItemData
    let state: DrivePictureState?
    let image: NSImage?
    let seed: String
    var isAwaited = false
    var season: Int?
    var strips = 1
    var compact = false
    @Environment(\.flayerReduceMotion) private var reduceMotion

    var body: some View {
        switch item.kind {
        case .folder: DriveFolderFace(name: item.title, image: image, isAwaited: isAwaited, season: season, strips: strips, compact: compact)
        case .subtitle: glyph("captions.bubble", size: 24)
        case .audio: generated(centerSymbol: "music.note")
        case .video: videoPicture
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

// MARK: - What a tile and a row have in common

/// What a tile or a row draws of its item's picture.
struct DriveArt {
    var state: DrivePictureState?
    var image: NSImage?
    /// A folder's picture may still come.
    var isAwaited = false
    var season: Int?
    var strips = 1
}

/// The one place where a tile of the grid and a row of the list get their picture, a folder's as well as a file's: it follows the model, tells
/// it when the item comes into sight and leaves, and hands on what there is to draw. An item without a model is drawn at once. When the
/// pointer or the keyboard rests on a folder, its picture goes onto the ground of the window; files do not touch the ground.
struct DriveItemArt<Content: View>: View {
    let item: DriveItemData
    let picture: DriveTilePicture?
    let folderPicture: DriveFolderArt?
    let context: DriveItemContext
    var onAppearEntry: () -> Void = {}
    var onDisappearEntry: () -> Void = {}
    @ViewBuilder let content: (DriveArt) -> Content

    var body: some View {
        Group {
            if let picture {
                OfFile(picture: picture, sight: context.sight, content: content).id(ObjectIdentifier(picture))
            } else if let folderPicture {
                OfFolder(picture: folderPicture, sight: context.sight, content: content).id(ObjectIdentifier(folderPicture))
            } else {
                content(DriveArt())
            }
        }
        .modifier(DriveFolderRest(picture: folderPicture, context: context, name: item.kind == .folder ? item.title : nil))
        .flayerLayoutProbe("drive.item." + item.entry.name)
        .onAppear { context.sight?.came(item.id); onAppearEntry() }
        .onDisappear { if context.sight?.left(item.id) != false { onDisappearEntry() } }
    }

    private struct OfFile: View {
        @ObservedObject var picture: DriveTilePicture
        let sight: DriveSight?
        let content: (DriveArt) -> Content

        var body: some View {
            content(DriveArt(state: picture.state, image: picture.image))
                .onAppear { sight?.came(ObjectIdentifier(picture)); picture.appear() }
                .onDisappear { if sight?.left(ObjectIdentifier(picture)) != false { picture.disappear() } }
        }
    }

    private struct OfFolder: View {
        @ObservedObject var picture: DriveFolderArt
        let sight: DriveSight?
        let content: (DriveArt) -> Content

        private var art: DriveArt {
            switch picture.shown {
            case .picture(let image): return DriveArt(image: image, season: picture.season, strips: picture.strips)
            case .waiting: return DriveArt(isAwaited: true, strips: picture.strips)
            case .none: return DriveArt()
            }
        }

        var body: some View {
            content(art)
                .onAppear { sight?.came(ObjectIdentifier(picture)); picture.appear() }
                .onDisappear { if sight?.left(ObjectIdentifier(picture)) != false { picture.disappear() } }
        }
    }
}

/// Says when the pointer or the keyboard comes to rest on a folder and when it leaves.
private struct DriveFolderRest: ViewModifier {
    let picture: DriveFolderArt?
    let context: DriveItemContext
    /// The folder's name; nil for a file, which does not touch the ground.
    let name: String?
    @StateObject private var hovering = FlayerLocal(false)

    @ViewBuilder func body(content: Content) -> some View {
        if let name {
            content
                .flayerLayoutProbe("drive.folder." + name)
                .onHover { hovering.value = $0; follow($0) }
                .onChange(of: context.isFocused) { _, focused in follow(focused) }
                // A picture that is found while the pointer or the keyboard already rests here still goes onto the ground.
                .onReceive(picture?.$state.dropFirst().eraseToAnyPublisher() ?? Empty().eraseToAnyPublisher()) { found in
                    if case .picture = found, hovering.value || context.isFocused { follow(true) }
                }
                .onDisappear { context.leave() }
        } else {
            content
        }
    }

    private func follow(_ resting: Bool) {
        if resting { context.rest() } else { context.leave() }
    }
}

// MARK: - Grid tile

/// A tile of the grid: a `FlayerPosterTile` at 16:9 with the drive browser's differences (two-line title, the dot, the selection outline,
/// the no-data chip). Folders and files are tiles of one size.
struct DriveGridTile: View {
    let item: DriveItemData
    let picture: DriveTilePicture?
    var folderPicture: DriveFolderArt?
    let context: DriveItemContext
    var reserveTitleLines = false
    var onAppearEntry: () -> Void = {}
    var onDisappearEntry: () -> Void = {}

    var body: some View {
        DriveItemArt(item: item, picture: picture, folderPicture: folderPicture, context: context, onAppearEntry: onAppearEntry, onDisappearEntry: onDisappearEntry) { art in
            DriveGridTileBody(item: item, state: art.state, image: art.image, context: context, isAwaited: art.isAwaited, season: art.season, strips: art.strips, reserveTitleLines: reserveTitleLines)
        }
    }
}

struct DriveGridTileBody: View {
    let item: DriveItemData
    let state: DrivePictureState?
    let image: NSImage?
    let context: DriveItemContext
    var isAwaited = false
    var season: Int?
    var strips = 1
    var reserveTitleLines = false
    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.flayerHoverOverride) private var hoverOverride
    @Environment(\.flayerReduceMotion) private var reduceMotion

    /// As `FlayerPosterTile` has it: the ring grows with the picture, which would run over it otherwise.
    private var isLifted: Bool { (hoverOverride ?? hovering.value) && !reduceMotion }
    private var isNoData: Bool { state == .noData }
    private var chip: DrivePictureChip? { item.kind == .video ? DrivePictureChip(state: state) : nil }

    var caption: String? { isNoData ? FL("网盘没有送来数据") : (item.caption ?? (item.kind == .folder ? FL("文件夹") : nil)) }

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
                         aspect: 16.0 / 9.0, playOnHover: item.kind.isMedia ? context.play : nil, titleLineLimit: 2,
                         reserveTitleLines: reserveTitleLines,
                         showsUnwatchedDot: item.showsUnwatchedDot, isSelected: context.isSelected,
                         pictureContent: AnyView(DriveItemPicture(item: item, state: state, image: image, seed: context.seed, isAwaited: isAwaited, season: season, strips: strips).opacity(context.pictureOpacity)),
                         pictureChip: chip.map { chip in { hovering in AnyView(DrivePictureFailureChip(chip: chip).opacity(hovering ? 0 : 1)) } },
                         captionIsWarning: isNoData,
                         spokenTitle: DriveItemText.spokenTitle(title: item.title, kind: item.kind, chip: chip),
                         spokenValueOverride: item.kind.isMedia ? DriveItemText.spokenValue(caption: caption, state: item.watch)
                             : (item.kind == .folder ? DriveItemText.spokenFolder(caption: item.caption, isFinished: item.isFinished) : nil),
                         extraActions: extraActions,
                         action: { let click = DriveClickInput.current(); context.click(click.command, click.shift, click.count, click.fromMouse) })
            .driveItemStop()
            .overlay(alignment: .top) {
                Color.clear.aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .overlay { FlayerFocusRing(shape: .rounded(RoomMetrics.posterRadius), isFocused: context.isFocused) }
                    // Outside the picture, in the tile's own padding: inside it the ring would look just like the outline of a selected tile.
                    .environment(\.flayerFocusRingInside, false)
                    .scaleEffect(isLifted ? FlayerMetrics.posterLiftScale : 1)
                    .animation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion), value: isLifted)
                    .allowsHitTesting(false)
            }
            .onHover { hovering.value = $0 }
            .driveItemKeys(context)
            .padding(FlayerSpace.xs)
            .opacity(item.kind == .subtitle ? FlayerDisabledLook.controlOpacity : 1)
            .animation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion), value: item.phase)
    }
}

// MARK: - List row

/// A row of the list, for folders and files alike: a small picture, the name, one line of facts, and for a file its status. The band of light is
/// the list's (`RoomBeamList`); a row draws no ground of its own. On the hovered or keyboard-focused row the status gives way to the marking
/// button, so the row's height never changes.
struct DriveListRow: View {
    let item: DriveItemData
    let picture: DriveTilePicture?
    var folderPicture: DriveFolderArt?
    let context: DriveItemContext
    var onAppearEntry: () -> Void = {}
    var onDisappearEntry: () -> Void = {}

    var body: some View {
        DriveItemArt(item: item, picture: picture, folderPicture: folderPicture, context: context, onAppearEntry: onAppearEntry, onDisappearEntry: onDisappearEntry) { art in
            DriveListRowBody(item: item, state: art.state, image: art.image, context: context, isAwaited: art.isAwaited, season: art.season, strips: art.strips)
        }
    }
}

struct DriveListRowBody: View {
    private static let progressWidth: CGFloat = 72
    /// From this text size on a narrow window has no room for a column of status words beside the name.
    static let statusJoinsFactsFrom: CGFloat = 1.3

    let item: DriveItemData
    let state: DrivePictureState?
    let image: NSImage?
    let context: DriveItemContext
    var isAwaited = false
    var season: Int?
    var strips = 1

    @StateObject private var hovering = FlayerLocal(false)
    @Environment(\.flayerHoverOverride) private var hoverOverride
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerIncreaseContrast) private var increaseContrast
    @Environment(\.flayerTextScale) private var textScale
    @Environment(\.flayerFamily) private var family

    private var isHovering: Bool { context.hoveredOverride ?? hoverOverride ?? hovering.value }
    static func showsInlineMarkButton(isHovering: Bool, isFocused: Bool) -> Bool { isHovering || isFocused }
    private var showsMarkButton: Bool { Self.showsInlineMarkButton(isHovering: isHovering, isFocused: context.isFocused) }
    private var isNoData: Bool { state == .noData }
    private var chip: DrivePictureChip? { item.kind == .video ? DrivePictureChip(state: state) : nil }
    private var pictureShape: RoundedRectangle { RoundedRectangle(cornerRadius: RoomMetrics.posterRadius, style: .continuous) }
    private var thumbnail: CGSize { DriveGridMetrics.thumbnailSize(narrow: context.narrow) }
    private var statusJoinsFacts: Bool { context.narrow && textScale >= Self.statusJoinsFactsFrom }
    /// The status column: nothing for a folder or a subtitle file; sized for the status text in narrow windows (where the inline mark button
    /// is icon-only), and for the wide mark button's label otherwise so no translation is cut.
    private var statusWidth: CGFloat {
        guard item.kind.isMedia else { return 0 }
        if statusJoinsFacts { return FlayerMetrics.rowButton }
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

    private var spokenValue: String {
        switch item.kind {
        case .folder: return DriveItemText.spokenFolder(caption: item.caption, isFinished: item.isFinished)
        case .subtitle: return ""
        case .video, .audio: return DriveItemText.spokenValue(caption: isNoData ? Self.noDataWarning : item.facts, state: item.watch)
        }
    }

    var body: some View {
        ZStack(alignment: .trailing) {
            Button(action: { let click = DriveClickInput.current(); context.click(click.command, click.shift, click.count, click.fromMouse) }) {
                HStack(spacing: FlayerSpace.md) {
                    smallPicture
                    texts
                    Spacer(minLength: FlayerSpace.sm)
                    if statusWidth > 0 { Color.clear.frame(width: statusWidth, height: 1) }
                }
                .padding(.vertical, FlayerSpace.gap)
                .padding(.leading, RoomMetrics.beamLead).padding(.trailing, FlayerSpace.sm)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .opacity(item.kind == .subtitle ? FlayerDisabledLook.controlOpacity : 1)
            }
            .buttonStyle(FlayerPlainButtonStyle(focusShape: .rounded(RoomMetrics.beamRadius))).focusEffectDisabled()
            .help(help)
            .accessibilityLabel(DriveItemText.listSpokenLabel(title: item.title, displayFileName: item.displayFileName, kind: item.kind, chip: chip))
            .accessibilityValue(spokenValue)
            .accessibilityAddTraits(context.isSelected ? .isSelected : [])
            .driveAccessibilityActions(item, context)
            if item.kind.isMedia { statusColumn.padding(.trailing, FlayerSpace.sm) }
        }
        .driveItemStop()
        .overlay { FlayerFocusRing(shape: .rounded(RoomMetrics.beamRadius), isFocused: context.isFocused) }
        .driveItemKeys(context)
        .onHover { hovering.value = $0 }
    }

    // Picture

    /// A selected row says so on its picture: a white outline and a check. The band of light stays with the keyboard.
    private var smallPicture: some View {
        DriveItemPicture(item: item, state: state, image: image, seed: context.seed, isAwaited: isAwaited, season: season, strips: strips, compact: true)
            .opacity(context.pictureOpacity)
            .frame(width: thumbnail.width, height: thumbnail.height)
            .overlay(alignment: .bottomLeading) { if let chip { DrivePictureFailureChip(chip: chip, showsText: false).padding(-FlayerSpace.xs) } }
            .clipShape(pictureShape)
            .overlay { if increaseContrast { pictureShape.strokeBorder(RoomPalette.pictureOutline, lineWidth: FlayerMetrics.outlineWidth) } }
            .overlay { if context.isSelected { pictureShape.strokeBorder(FlayerPalette.mark, lineWidth: FlayerMetrics.selectionOutlineWidth) } }
            .overlay(alignment: .topLeading) {
                if context.isSelected {
                    Image(systemName: "checkmark.circle.fill").symbolRenderingMode(.palette).font(.flayerGlyph(14, weight: .semibold))
                        .foregroundStyle(FlayerPalette.onProminent, FlayerPalette.prominentFill)
                        .padding(FlayerSpace.xs + 1)
                        .accessibilityHidden(true)
                }
            }
    }

    // Text column

    /// The words of the second line, as they stand there.
    func secondLine(statusJoins: Bool) -> String {
        guard isNoData else { return facts(statusJoins: statusJoins) ?? "" }
        return [statusJoins && item.kind.isMedia ? Self.statusText(item) : nil, Self.noDataWarning].compactMap { $0 }.joined(separator: " · ")
    }

    private static var noDataWarning: String { FL("网盘没有送来这个文件的数据，可能也无法播放") }

    private func facts(statusJoins: Bool) -> String? {
        let parts: [String?]
        switch item.kind {
        case .folder: parts = [item.caption ?? (item.isFinished ? nil : FL("文件夹")), item.isFinished ? FL("已看完") : nil]
        case .subtitle: parts = [item.caption]
        // The status first: where the line does not fit, its end gives way, and that is the date.
        case .video, .audio: parts = [statusJoins ? Self.statusText(item) : nil, item.facts]
        }
        let known = parts.compactMap { $0 }
        return known.isEmpty ? nil : known.joined(separator: " · ")
    }

    static func statusText(_ item: DriveItemData) -> String {
        switch item.status {
        case .watched: return FL("已看完")
        case .inProgress(let fraction, let remaining): return remaining ?? FlayerL10n.percent(fraction)
        case .unwatched: return FL("未看")
        }
    }

    /// The warning in the place of the facts. Without a column for it the status stays before the warning, which then has two lines.
    private var noDataLine: Text {
        let warning = Text(Self.noDataWarning).foregroundStyle(FlayerPalette.warningText)
        guard statusJoinsFacts, item.kind.isMedia else { return warning }
        return Text(Self.statusText(item) + " · ").foregroundStyle(FlayerPalette.textSecondary) + warning
    }

    private var texts: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
            Text(item.title).flayerFont(.rowLabel, emphasized: true).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1).truncationMode(.tail)
            if isNoData {
                noDataLine.flayerFont(.cardCaption).lineLimit(statusJoinsFacts ? 2 : 1).multilineTextAlignment(.leading)
                    .flayerLayoutProbe("drive.list.noData")
            } else if let facts = facts(statusJoins: statusJoinsFacts) {
                Text(facts).flayerFont(.cardCaption).monospacedDigit().foregroundStyle(FlayerPalette.textSecondary).lineLimit(1)
                    .flayerLayoutProbe("drive.list.facts." + item.entry.name)
            }
        }
    }

    // Status column

    private var statusColumn: some View {
        Group {
            if showsMarkButton { markButton } else if !statusJoinsFacts { status }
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
                // The shared bar is filled with the system's accent; nothing on the pages of the room is.
                if family == .room {
                    HomeProgressBar(progress: fraction, width: Self.progressWidth)
                        .accessibilityElement().accessibilityValue(FlayerL10n.percent(fraction))
                } else {
                    FlayerProgressBar(fraction: fraction).frame(width: Self.progressWidth)
                }
                if let remaining { Text(remaining).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1) }
            }
        case .unwatched:
            HStack(spacing: FlayerSpace.xs) {
                Circle().fill(FlayerPalette.mark).frame(width: FlayerMetrics.chipDot, height: FlayerMetrics.chipDot).accessibilityHidden(true)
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
    /// More of the film's ink than any other glass takes: the bar lies over pictures, and its words must be read on the brightest one.
    static let tint = 0.80
    @Environment(\.flayerFamily) private var family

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

    /// On the page a capsule of the room's glass (`flayerGlass(.chrome)` draws nothing there); in the panel over a film its own glass.
    @ViewBuilder private func barPlate<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        let bar = content().fixedSize(horizontal: true, vertical: false)
        if family == .room {
            bar.padding(.leading, FlayerSpace.lg).padding(.trailing, FlayerSpace.md).frame(height: 44)
                .roomGlass(in: Capsule(), tint: Self.tint, interactive: false)
                .flayerLayoutProbe("drive.selection.bar")
        } else {
            bar.padding(.horizontal, FlayerSpace.md).frame(height: 44)
                .flayerGlass(.chrome, cornerRadius: FlayerRadius.md)
        }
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
            .menuStyle(.button).menuIndicator(.hidden)
            .buttonStyle(FlayerPressStyle(focusShape: .circle)).focusEffectDisabled()
            .fixedSize()
            .help(FL("更多选项"))
            .accessibilityLabel(FL("更多选项"))
        }
    }
}
