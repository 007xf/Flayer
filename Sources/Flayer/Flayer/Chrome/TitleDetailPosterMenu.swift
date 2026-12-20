import AppKit
import SwiftUI

// MARK: - The play target the header and the poster share

extension TitleDetailCard {
    /// What the header's primary button, its 从头播放 button and the detail poster play, resolved once (UI spec 3: the poster and the button
    /// never disagree). The drive branch targets the clicked file while the active group contains it; a group's own target applies on another
    /// group (a related series, a film unit); every other page plays the group's target or the page's playback file.
    struct ResumeTarget {
        var continueRequest: FlayerOpenRequest?
        var playFromStartRequest: FlayerOpenRequest?
        var targetFile: TitleDetailFile?
        /// The group's target stands in for the page's (a drive page showing another group).
        var usesGroupTarget: Bool
        var primary: Primary
        /// The spoken label of the primary action (the group's, when there is one) and of 从头播放.
        var primaryLabel: String
        var fromStartLabel: String

        /// The poster, like the primary button, is off exactly when the file it would play is missing.
        var isEnabled: Bool { primary.isEnabled }

        enum Play: Equatable { case resume, fromStart }

        /// The one place that says what a play press asks for: the header's buttons, the poster and its menu all call it. Nil when the
        /// page has nothing to play (the buttons are off then).
        func request(_ play: Play) -> FlayerOpenRequest? {
            guard isEnabled else { return nil }
            switch play {
            case .resume: return continueRequest
            case .fromStart: return playFromStartRequest
            }
        }

        /// ⌘Return plays from the start when the page offers it, else it is the primary action.
        var commandReturn: Play { primary.showsFromStart ? .fromStart : .resume }
        var commandReturnRequest: FlayerOpenRequest? { request(commandReturn) }
    }

    static func resumeTarget(local: TitleDetailLocal, presentation: GroupPresentation?, primary: Primary, isDrive: Bool,
                             selectedGroup: TitleDetailSeason.ID?, selectedFilm: TitleDetailMemberFilm?) -> ResumeTarget {
        if isDrive {
            let target = driveButtonTarget(local: local, presentation: presentation, selectedGroup: selectedGroup, selectedFilm: selectedFilm)
            return ResumeTarget(
                continueRequest: target.continueRequest, playFromStartRequest: target.playFromStartRequest, targetFile: target.targetFile,
                usesGroupTarget: target.usesGroupTarget, primary: primary,
                primaryLabel: (target.usesGroupTarget ? presentation?.primaryAccessibilityLabel : nil) ?? primary.title,
                fromStartLabel: (target.usesGroupTarget ? presentation?.fromStartAccessibilityLabel : nil) ?? TitleDetailText.playFromStart)
        }
        return ResumeTarget(
            continueRequest: presentation?.continueRequest ?? local.continueRequest,
            playFromStartRequest: presentation?.playFromStartRequest ?? local.playFromStartRequest,
            targetFile: presentation?.targetFile ?? local.playbackFile,
            usesGroupTarget: presentation != nil, primary: primary,
            primaryLabel: presentation?.primaryAccessibilityLabel ?? primary.title,
            fromStartLabel: presentation?.fromStartAccessibilityLabel ?? TitleDetailText.playFromStart)
    }
}

// MARK: - The poster menu

/// The menu of the detail poster (UI spec 3): right click, the menu key and VoiceOver's actions. A list per page kind that a table test can
/// check; items that do not apply are left out, not disabled (history off disables the artwork items, as the row menus do).
enum TitleDetailPosterMenu {
    /// What the page is, as far as the menu is concerned.
    enum Page: Equatable {
        case series(Selection)
        /// A split unit's own page (`K#sN`): one group, the unit-scoped match.
        case splitUnitPage
        case film
        case bareFile
        case webVideo
        case drive
    }

    /// The group a series page has selected.
    enum Selection: Equatable {
        /// Own season, specials, unnumbered files, or a matched related series that is not a split unit.
        case plain
        /// A numbered season N >= 2 that comes from a folder, of a key with two or more units.
        case folderSeason
        /// A split unit's related segment on the predecessor's page.
        case splitUnit
        case unmatchedRelated
        /// A `剧场版` film.
        case memberFilm
    }

    enum Action: Hashable {
        case play, playFromStart
        case matchPoster, matchSeason, matchRelated, matchFilm, chooseImage, restoreAutomatic, restoreSeason
        case addToSeries
    }

    struct Item: Equatable {
        var action: Action
        var title: String
        var isEnabled: Bool = true
    }

    struct Facts: Equatable {
        var page: Page
        var primaryTitle: String
        var primaryEnabled = true
        var offersFromStart = false
        /// The tile is locked: a user image or a hand match.
        var tileLocked = false
        /// The selected unit has a locked `K#sN` row or decision.
        var unitLocked = false
        var historyOn = true
        var canAddToSeries = false
    }

    static func title(of action: Action, primaryTitle: String) -> String {
        switch action {
        case .play: return primaryTitle
        case .playFromStart: return TitleDetailText.playFromStart
        case .matchPoster: return FL("匹配海报…")
        case .matchSeason: return FL("匹配本季…")
        case .matchRelated, .matchFilm: return FL("匹配…")
        case .chooseImage: return FL("选择图片…")
        case .restoreAutomatic: return FL("恢复自动海报")
        case .restoreSeason: return FL("恢复本季自动识别")
        case .addToSeries: return FL("加入剧集…")
        }
    }

    /// The menu's groups in order: play, artwork, and for a film that can join a series, 加入剧集….
    static func groups(_ facts: Facts) -> [[Item]] {
        func item(_ action: Action, enabled: Bool = true) -> Item {
            Item(action: action, title: title(of: action, primaryTitle: facts.primaryTitle), isEnabled: enabled)
        }
        var play = [item(.play, enabled: facts.primaryEnabled)]
        if facts.offersFromStart { play.append(item(.playFromStart, enabled: facts.primaryEnabled)) }
        var artwork: [Action] = []
        var extra: [Action] = []
        switch facts.page {
        case .drive, .webVideo:
            return [play]
        case .series(let selection):
            artwork.append(.matchPoster)
            switch selection {
            case .plain: break
            case .folderSeason, .splitUnit: artwork.append(.matchSeason)
            case .unmatchedRelated: artwork.append(.matchRelated)
            case .memberFilm: artwork.append(.matchFilm)
            }
            artwork.append(.chooseImage)
            if facts.tileLocked { artwork.append(.restoreAutomatic) }
            if (selection == .folderSeason || selection == .splitUnit), facts.unitLocked { artwork.append(.restoreSeason) }
        case .splitUnitPage, .film, .bareFile:
            artwork = [.matchPoster, .chooseImage]
            if facts.tileLocked { artwork.append(.restoreAutomatic) }
            if facts.page == .film, facts.canAddToSeries { extra = [.addToSeries] }
        }
        var groups = [play, artwork.map { item($0, enabled: facts.historyOn) }]
        if !extra.isEmpty { groups.append(extra.map { item($0, enabled: facts.historyOn) }) }
        return groups
    }

    /// What VoiceOver says for the poster: the primary action and the page, in both states (it stays a button).
    static func accessibilityLabel(target: TitleDetailCard.ResumeTarget, pageTitle: String) -> String {
        target.primaryLabel + FL("，") + pageTitle
    }

    /// With no file to play, the poster says so with the header's own text (`找不到文件`); otherwise it has no value.
    static func accessibilityValue(target: TitleDetailCard.ResumeTarget) -> String {
        target.isEnabled ? "" : FL("找不到文件")
    }

    /// The VoiceOver actions by name: the enabled items of the artwork and third groups (the play group is the element's own action).
    static func namedActions(_ groups: [[Item]]) -> [Item] { groups.dropFirst().flatMap { $0 }.filter(\.isEnabled) }

    /// The facts of the page `model` shows. `tileLocked` is the tile's `HomeTitle.isUserLocked` (a user image or a hand match);
    /// `canAddToSeries` the card's `加入剧集…` availability.
    @MainActor
    static func facts(model: TitleDetailModel, presentation: TitleDetailCard.GroupPresentation?, primary: TitleDetailCard.Primary,
                      tileLocked: Bool, canAddToSeries: Bool) -> Facts {
        var facts = Facts(page: page(model: model), primaryTitle: primary.title, primaryEnabled: primary.isEnabled,
                          offersFromStart: primary.showsFromStart, tileLocked: tileLocked, unitLocked: model.isSelectedUnitLocked,
                          historyOn: model.historyOn, canAddToSeries: canAddToSeries)
        if model.local.splitUnitScope != nil { facts.tileLocked = tileLocked || model.local.isUserLocked }
        return facts
    }

    @MainActor
    static func page(model: TitleDetailModel) -> Page {
        if model.drive != nil { return .drive }
        if model.title?.key.hasPrefix("network-") == true { return .webVideo }
        switch model.local.kind {
        case .film: return .film
        case .other: return .bareFile
        case .series:
            if model.local.splitUnitScope != nil { return .splitUnitPage }
            guard let id = model.selectedSeason else { return .series(.plain) }
            switch id {
            case .films: return .series(.memberFilm)
            case .relatedUnmatched: return .series(.unmatchedRelated)
            case .related(let key):
                return .series(model.local.relatedGroup(for: key)?.splitUnitScope != nil ? .splitUnit : .plain)
            default:
                return .series(model.selectedUnitScope != nil ? .folderSeason : .plain)
            }
        }
    }
}

// MARK: - The poster

/// The poster of the header card as a button: left click, Space and Return play (the header's primary action), ⌘Return plays from the start
/// when the page offers it, right click, the menu key and VoiceOver open the poster menu. Under the pointer or with keyboard focus the wall
/// tile's play circle shows; with no file to play there is no circle and the click does nothing, but the menu still opens.
struct TitleDetailPosterView: View {
    let image: NSImage?
    let width: CGFloat
    let target: TitleDetailCard.ResumeTarget
    let pageTitle: String
    let groups: [[TitleDetailPosterMenu.Item]]
    /// Plays what the card's shared play function resolves for this press.
    let play: (TitleDetailCard.ResumeTarget.Play) -> Void
    let perform: (TitleDetailPosterMenu.Action) -> Void

    @StateObject private var hovering = FlayerLocal(false)
    @StateObject private var anchor = HomeMenuAnchor()
    @Environment(\.flayerHoverOverride) private var hoverOverride
    @Environment(\.flayerSnapshot) private var snapshot

    private var forced: FlayerSnapshotContext.DetailPosterState? { snapshot?.detailPoster }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: FlayerRadius.sm, style: .continuous) }

    /// What a press does: the primary action, when there is a file to play.
    private func primaryPressed() {
        guard target.isEnabled else { return }
        play(.resume)
    }

    private func menuSections() -> [[HomeMenuAnchor.MenuItem]] {
        groups.map { group in group.map { entry in HomeMenuAnchor.MenuItem(title: entry.title, isEnabled: entry.isEnabled, run: { run(entry) }) } }
    }

    private func run(_ entry: TitleDetailPosterMenu.Item) {
        guard entry.isEnabled else { return }
        perform(entry.action)
    }

    private var namedActions: [TitleDetailPosterMenu.Item] { TitleDetailPosterMenu.namedActions(groups) }

    var body: some View {
        let enabled = target.isEnabled
        Button(action: primaryPressed) {
            HomePosterFace(image: image, width: width, progress: nil, finished: false, shadow: .heroPoster)
                .overlay(alignment: .bottomLeading) {
                    if enabled {
                        PosterHoverPlay(isHovering: hoverOverride ?? hovering.value, action: nil, isForcedVisible: forced != nil)
                    }
                }
        }
        // Not `.disabled`: with no file to play the poster still takes keyboard focus and opens its menu (UI spec 3).
        .buttonStyle(PosterButtonStyle(isEnabled: enabled)).focusEffectDisabled()
        .overlay {
            if forced == .focus {
                FlayerFocusRing(shape: .rounded(FlayerRadius.sm), isFocused: true).environment(\.flayerKeyboardFocus, nil)
            }
        }
        // The detail page's scroll view draws rings inside the edge, where a bright poster hides them: this one sits outside the poster.
        .environment(\.flayerFocusRingInside, false)
        .onHover { hovering.value = $0 }
        .help(enabled ? target.primary.title : "")
        .onKeyPress(keys: [.return], phases: .down) { press in
            guard enabled else { return .handled }
            play(press.modifiers.contains(.command) ? target.commandReturn : .resume)
            return .handled
        }
        .background(HomeMenuAnchorView(anchor: anchor))
        .onKeyPress(keys: [KeyEquivalent(Character(UnicodeScalar(NSMenuFunctionKey)!))]) { _ in
            anchor.popUp(sections: menuSections())
            return .handled
        }
        .contextMenu {
            ForEach(Array(groups.enumerated()), id: \.offset) { index, group in
                if index > 0 { Divider() }
                ForEach(Array(group.enumerated()), id: \.offset) { _, entry in
                    Button(entry.title) { run(entry) }.disabled(!entry.isEnabled)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(TitleDetailPosterMenu.accessibilityLabel(target: target, pageTitle: pageTitle))
        .accessibilityValue(TitleDetailPosterMenu.accessibilityValue(target: target))
        .accessibilityAddTraits(.isButton)
        .modifier(PosterNamedActions(items: namedActions, run: run))
    }
}

/// The poster's one button style: the press feedback and focus ring of every custom chrome button while there is a file to play, and the
/// same focus ring with the label left alone (no scale, no dimming) while there is not. One style, so the button keeps its identity
/// (and its keyboard focus) when the file appears or goes away.
private struct PosterButtonStyle: ButtonStyle {
    let isEnabled: Bool

    func makeBody(configuration: Configuration) -> some View {
        PosterButtonBody(configuration: configuration, isEnabled: isEnabled)
    }
}

private struct PosterButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let isEnabled: Bool
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        let pressed = configuration.isPressed && isEnabled
        configuration.label
            .scaleEffect(pressed && !reduceMotion ? 0.92 : 1)
            .opacity(pressed ? 0.85 : 1)
            .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: pressed)
            .overlay(FlayerFocusRing(shape: .rounded(FlayerRadius.sm), isFocused: isFocused))
    }
}

/// The named VoiceOver actions of the poster: one per enabled artwork or third-group item.
private struct PosterNamedActions: ViewModifier {
    let items: [TitleDetailPosterMenu.Item]
    let run: (TitleDetailPosterMenu.Item) -> Void

    func body(content: Content) -> some View {
        items.reduce(AnyView(content)) { view, item in
            AnyView(view.accessibilityAction(named: Text(item.title)) { if item.isEnabled { run(item) } })
        }
    }
}
