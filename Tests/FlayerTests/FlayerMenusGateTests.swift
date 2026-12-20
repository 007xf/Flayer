import AppKit
import Foundation
import Testing
@testable import Flayer

/// The new menu items of 0.7.0: which of them exist, which can be chosen, what they are called and why a disabled one is disabled.
/// The rules are a pure function of `FlayerMenuGateInput`; the menu objects are built without a session and given the same input.
@Suite("Flayer menus: switches and situations")
@MainActor struct FlayerMenusGateTests {
    // MARK: Fixtures

    /// Every switch of the menu items on.
    private func allOn() -> FlayerPreferences {
        var p = FlayerPreferences()
        p.vodEnabled = true
        p.cinemaEnabled = true
        p.smartPlaylistsEnabled = true
        p.subtitleSyncEnabled = true
        p.setVodOptIn(.skipPoints, to: true)
        p.setVodOptIn(.midrollSkips, to: true)
        return p
    }

    private func input(_ prefs: FlayerPreferences? = nil, _ edit: (inout FlayerMenuGateInput) -> Void = { _ in }) -> FlayerMenuGateInput {
        var value = FlayerMenuGateInput(preferences: prefs ?? allOn())
        edit(&value)
        return value
    }

    private var playingVod: VodSkipMenuState {
        VodSkipMenuState(isPresent: true, showsMidroll: true, canMark: true, canEndMidroll: false, hasPoints: false, isFilm: false,
                         manageTitle: "", clearTitle: "")
    }

    private func state(_ id: FlayerMenuItemID, _ i: FlayerMenuGateInput) -> FlayerMenuItemState { FlayerMenuGate.state(i)[id] }

    // MARK: The switches

    /// The item, the switch that is its own, and the switch it hangs under besides the master (nil = none).
    struct Switch: CustomTestStringConvertible, Sendable {
        let id: FlayerMenuItemID
        let off: @Sendable (inout FlayerPreferences) -> Void
        let name: String
        var testDescription: String { name }
    }

    static let switches: [Switch] = [
        Switch(id: .cinema, off: { $0.cinemaEnabled = false }, name: "cinema"),
        Switch(id: .cinemaFullBrowse, off: { $0.cinemaEnabled = false }, name: "cinemaFullBrowse"),
        Switch(id: .smartPlaylists, off: { $0.smartPlaylistsEnabled = false }, name: "smartPlaylists"),
        Switch(id: .subtitleSync, off: { $0.subtitleSyncEnabled = false }, name: "subtitleSync"),
        Switch(id: .skip, off: { $0.setVodOptIn(.skipPoints, to: false) }, name: "skip"),
        Switch(id: .skipIntroEnd, off: { $0.setVodOptIn(.skipPoints, to: false) }, name: "skipIntroEnd"),
        Switch(id: .skipOutroStart, off: { $0.setVodOptIn(.skipPoints, to: false) }, name: "skipOutroStart"),
        Switch(id: .skipMidrollStart, off: { $0.setVodOptIn(.midrollSkips, to: false) }, name: "skipMidrollStart"),
        Switch(id: .skipMidrollEnd, off: { $0.setVodOptIn(.midrollSkips, to: false) }, name: "skipMidrollEnd"),
        Switch(id: .skipClear, off: { $0.setVodOptIn(.skipPoints, to: false) }, name: "skipClear"),
    ]

    /// A situation in which the item would be enabled, so that "absent" is not confused with "disabled".
    private func readyInput(_ prefs: FlayerPreferences) -> FlayerMenuGateInput {
        input(prefs) {
            $0.skipMenu = VodSkipMenuState(isPresent: true, showsMidroll: true, canMark: true, canEndMidroll: true, hasPoints: true,
                                           isFilm: false, manageTitle: "", clearTitle: "")
            $0.isLocalFilePlayback = true
            $0.hasMedia = false
            $0.cinemaOnScreen = true
        }
    }

    @Test(arguments: FlayerMenusGateTests.switches)
    func anItemIsThereOnlyWhileItsOwnSwitchAndTheMasterSwitchAreOn(entry: Switch) {
        #expect(state(entry.id, readyInput(allOn())).isVisible, "\(entry.name): everything on")
        #expect(state(entry.id, readyInput(allOn())).isEnabled, "\(entry.name): ready")

        var own = allOn(); entry.off(&own)
        let ownOff = state(entry.id, readyInput(own))
        #expect(!ownOff.isVisible && !ownOff.isEnabled, "\(entry.name): its own switch is off")

        var master = allOn(); master.vodEnabled = false
        let masterOff = state(entry.id, readyInput(master))
        #expect(!masterOff.isVisible && !masterOff.isEnabled, "\(entry.name): the master switch is off")
    }

    @Test func theVodItemFollowsTheMasterSwitchAlone() {
        var p = allOn(); p.vodEnabled = false
        #expect(!state(.vod, input(p)).isVisible && !state(.vod, input(p)).isEnabled)
        #expect(state(.vod, input(allOn())).isVisible)
        // The cinema switch alone is not enough either: the master decides.
        var cinemaOnly = FlayerPreferences(); cinemaOnly.cinemaEnabled = true
        #expect(!state(.cinema, input(cinemaOnly)).isVisible)
    }

    @Test func theMidrollItemsNeedTheSkipSwitchToo() {
        var p = allOn(); p.setVodOptIn(.skipPoints, to: false)   // the mid-roll switch hangs under the skip switch
        for id in [FlayerMenuItemID.skipMidrollStart, .skipMidrollEnd, .skip, .skipIntroEnd, .skipOutroStart, .skipClear] {
            #expect(!state(id, input(p)).isVisible, "\(id)")
        }
        var midrollOff = allOn(); midrollOff.setVodOptIn(.midrollSkips, to: false)
        #expect(state(.skipIntroEnd, input(midrollOff)).isVisible && state(.skip, input(midrollOff)).isVisible)
        #expect(!state(.skipMidrollStart, input(midrollOff)).isVisible && !state(.skipMidrollEnd, input(midrollOff)).isVisible)
    }

    @Test func withNothingSwitchedOnNoNewItemExistsExceptTheAlwaysThereOnes() {
        let off = FlayerPreferences()
        let alwaysThere: Set<FlayerMenuItemID> = [.undo, .returnToLive, .sidebarToggle, .layoutFirst, .layoutSecond]
        for id in FlayerMenuItemID.allCases {
            #expect(state(id, input(off)).isVisible == alwaysThere.contains(id), "\(id)")
        }
    }

    // MARK: 影视 and 影院: not while something plays

    @Test func vodAndCinemaAreDisabledWhilePlayingWithAReason() {
        for id in [FlayerMenuItemID.vod, .cinema] {
            let playing = state(id, input { $0.hasMedia = true })
            #expect(playing.isVisible && !playing.isEnabled && playing.toolTip == FL("停止播放后可用"), "\(id)")
            let idle = state(id, input { $0.hasMedia = false })
            #expect(idle.isEnabled && idle.toolTip == nil, "\(id)")
        }
    }

    // MARK: 回到直播

    @Test func returnToLiveIsAlwaysThereAndEnabledByTheSessionsAnswer() {
        let yes = state(.returnToLive, input { $0.canReturnToLive = true })
        let no = state(.returnToLive, input { $0.canReturnToLive = false })
        #expect(yes.isVisible && yes.isEnabled && yes.toolTip == nil)
        #expect(no.isVisible && !no.isEnabled && no.toolTip == FL("只在直播可回看时可用"))
        #expect(state(.returnToLive, input(FlayerPreferences()) { $0.canReturnToLive = true }).isVisible, "no switch hides it")
    }

    // MARK: 跳过

    @Test func theSkipItemsFollowTheMenuStateOfThePlayer() {
        let idle = input()
        for id in [FlayerMenuItemID.skipIntroEnd, .skipOutroStart, .skipMidrollStart, .skipMidrollEnd, .skipClear] {
            let s = state(id, idle)
            #expect(s.isVisible && !s.isEnabled && s.toolTip == FL("只在播放影视时可用"), "\(id) outside a 影视 playback")
        }
        #expect(state(.skip, idle).isEnabled, "the parent stays open so that the feature can be seen")

        let playing = input { $0.skipMenu = playingVod }
        #expect(state(.skipIntroEnd, playing).isEnabled && state(.skipOutroStart, playing).isEnabled)
        #expect(state(.skipMidrollStart, playing).isEnabled)
        #expect(!state(.skipMidrollEnd, playing).isEnabled, "no start waits for its end")
        #expect(!state(.skipClear, playing).isEnabled, "no skip point yet")

        var draft = playingVod; draft.canEndMidroll = true; draft.hasPoints = true
        let withDraft = input { $0.skipMenu = draft }
        #expect(state(.skipMidrollEnd, withDraft).isEnabled && state(.skipClear, withDraft).isEnabled)

        var unseekable = playingVod; unseekable.canMark = false; unseekable.canEndMidroll = true
        let blocked = input { $0.skipMenu = unseekable }
        #expect(!state(.skipIntroEnd, blocked).isEnabled && !state(.skipMidrollEnd, blocked).isEnabled)

        var notPresent = draft; notPresent.isPresent = false
        let absent = input { $0.skipMenu = notPresent }
        #expect(!state(.skipIntroEnd, absent).isEnabled && !state(.skipClear, absent).isEnabled)
    }

    @Test func theClearItemTakesItsTitleFromThePlayerWithAFallback() {
        var film = playingVod; film.clearTitle = "清除本片跳过点"   // l10n-ignore
        #expect(state(.skipClear, input { $0.skipMenu = film }).title == "清除本片跳过点")   // l10n-ignore
        #expect(state(.skipClear, input()).title == FL("清除本剧跳过点"))
    }

    // MARK: 语音对齐字幕…

    @Test func subtitleSyncNeedsALocalFile() {
        let local = state(.subtitleSync, input { $0.isLocalFilePlayback = true })
        let other = state(.subtitleSync, input { $0.isLocalFilePlayback = false })
        #expect(local.isVisible && local.isEnabled && local.toolTip == nil)
        #expect(other.isVisible && !other.isEnabled && other.toolTip == FL("只在播放本机文件时可用"))
    }

    // MARK: 编辑 › 撤销

    @Test func theUndoItemNamesThePendingPlayerUndoAndOtherwiseLetsTheResponderChainHaveCommandZ() {
        let names = ["撤销跳过片头", "撤销跳过片尾", "撤销跳过片中段", "撤销清除跳过点", "撤销移除跳过点"]   // l10n-ignore
        for name in names {
            let pending = input { $0.pendingUndoTitle = name }
            #expect(FlayerMenuGate.playerUndoApplies(pending), Comment(rawValue: name))
            let s = state(.undo, pending)
            #expect(s.title == name && s.isEnabled && s.isVisible, Comment(rawValue: name))
        }
        // Nothing pending: the plain title, enabled only when something in the responder chain can undo.
        let plain = state(.undo, input { $0.responderCanUndo = false })
        #expect(plain.title == FL("撤销") && !plain.isEnabled && plain.isVisible)
        #expect(state(.undo, input { $0.responderCanUndo = true }).isEnabled)
        #expect(!FlayerMenuGate.playerUndoApplies(input()))
    }

    @Test func aTextFieldOrAnotherWindowKeepsCommandZEvenWhileASkipCanBeUndone() {
        let editing = input { $0.pendingUndoTitle = "撤销跳过片头"; $0.isEditingText = true; $0.responderCanUndo = true }   // l10n-ignore
        #expect(!FlayerMenuGate.playerUndoApplies(editing))
        #expect(state(.undo, editing).title == FL("撤销") && state(.undo, editing).isEnabled)

        let elsewhere = input { $0.pendingUndoTitle = "撤销跳过片头"; $0.keyWindowIsPlayer = false; $0.responderCanUndo = false }   // l10n-ignore
        #expect(!FlayerMenuGate.playerUndoApplies(elsewhere))
        #expect(state(.undo, elsewhere).title == FL("撤销") && !state(.undo, elsewhere).isEnabled)
    }

    // MARK: 显示 › 隐藏侧栏

    @Test func theSidebarItemChangesItsTitleAndNeedsAnIdleWindowWideEnough() {
        let shown = state(.sidebarToggle, input { $0.sidebarHidden = false })
        #expect(shown.title == FL("隐藏侧栏") && shown.isEnabled && shown.toolTip == nil && shown.isVisible)
        #expect(state(.sidebarToggle, input { $0.sidebarHidden = true }).title == FL("显示侧栏"))

        let playing = state(.sidebarToggle, input { $0.hasMedia = true })
        #expect(!playing.isEnabled && playing.toolTip == FL("停止播放后可用"))
        let narrow = state(.sidebarToggle, input { $0.windowFitsSidebar = false })
        #expect(!narrow.isEnabled && narrow.toolTip == FL("窗口太窄，放不下侧栏"))
        #expect(narrow.title == FL("显示侧栏"), "a window too narrow for the sidebar offers 显示侧栏 even if the sidebar was never hidden")
        let both = state(.sidebarToggle, input { $0.hasMedia = true; $0.windowFitsSidebar = false })
        #expect(both.toolTip == FL("停止播放后可用"), "playing is the first reason")
        // No switch hides it.
        #expect(state(.sidebarToggle, input(FlayerPreferences())).isVisible)
    }

    // MARK: ⌘1 and ⌘2

    @Test func commandOneAndTwoAreOneItemEachWhoseTitleFollowsThePageOnScreen() {
        // The drive browser on screen.
        var drive = allOn(); drive.driveBrowserLayout = .list
        let onDrive = input(drive) { $0.driveBrowserOnScreen = true }
        #expect(state(.layoutFirst, onDrive).title == FL("以网格显示") && state(.layoutFirst, onDrive).isEnabled)
        #expect(state(.layoutSecond, onDrive).title == FL("以列表显示") && state(.layoutSecond, onDrive).isEnabled)
        #expect(state(.layoutFirst, onDrive).isChecked == false && state(.layoutSecond, onDrive).isChecked == true)

        // The cinema on screen.
        let shelves = input { $0.cinemaOnScreen = true; $0.cinemaDisplayMode = .shelves }
        #expect(state(.layoutFirst, shelves).title == FL("以货架显示") && state(.layoutFirst, shelves).isEnabled)
        #expect(state(.layoutSecond, shelves).title == FL("以海报墙显示") && state(.layoutSecond, shelves).isEnabled)
        #expect(state(.layoutFirst, shelves).isChecked == true && state(.layoutSecond, shelves).isChecked == false)
        let wall = input { $0.cinemaOnScreen = true; $0.cinemaDisplayMode = .posterWall }
        #expect(state(.layoutFirst, wall).isChecked == false && state(.layoutSecond, wall).isChecked == true)

        // Neither: the drive browser's titles, disabled.
        let neither = input()
        #expect(state(.layoutFirst, neither).title == FL("以网格显示") && !state(.layoutFirst, neither).isEnabled)
        #expect(state(.layoutSecond, neither).title == FL("以列表显示") && !state(.layoutSecond, neither).isEnabled)

        // Another window has the keys: disabled even while a page is on screen.
        let away = input { $0.cinemaOnScreen = true; $0.keyWindowIsPlayer = false }
        #expect(!state(.layoutFirst, away).isEnabled && !state(.layoutSecond, away).isEnabled)
    }

    @Test func theCinemaLayoutItemsAreThereWhateverTheCinemaSwitchIsButAreInertWithoutAPage() {
        // The cinema page is never "on screen" with its switch off (`FlayerUIState.cinemaOnScreen`), so the items fall back to the drive browser's.
        let off = input(FlayerPreferences()) { $0.cinemaOnScreen = false }
        #expect(state(.layoutFirst, off).isVisible && !state(.layoutFirst, off).isEnabled)
    }

    // MARK: 显示 › 全屏浏览影院

    @Test func fullBrowseIsATickedItemThatIsAvailableOnTheCinemaPage() {
        let page = state(.cinemaFullBrowse, input { $0.cinemaOnScreen = true; $0.isCinemaFullBrowse = true })
        #expect(page.isEnabled && page.isChecked == true && page.title == nil)
        let away = state(.cinemaFullBrowse, input { $0.cinemaOnScreen = false })
        #expect(away.isVisible && !away.isEnabled && away.toolTip == FL("只在影院页可用") && away.isChecked == false)
    }

    // MARK: The menu objects

    private func bar() -> (FlayerMenuBuilder, NSMenu) {
        let builder = FlayerMenuBuilder(session: nil)
        return (builder, builder.mainMenu(registeringIn: nil))
    }

    private func items(in menu: NSMenu) -> [NSMenuItem] {
        menu.items.flatMap { item in [item] + (item.submenu.map(items(in:)) ?? []) }
    }

    private func gated(_ id: FlayerMenuItemID, _ builder: FlayerMenuBuilder, _ menu: NSMenu) throws -> NSMenuItem {
        try #require(items(in: menu).first { builder.gate(of: $0) == id }, "no menu item for \(id)")
    }

    @Test func everyGateHasExactlyOneMenuItem() {
        let (builder, menu) = bar()
        let found = items(in: menu).compactMap { builder.gate(of: $0) }
        #expect(found.count == Set(found).count, "a gate on two items")
        #expect(Set(found) == Set(FlayerMenuItemID.allCases))
    }

    @Test func theNewItemsCarryTheirShortcutsAndTheOldOnesAreUnchanged() throws {
        let (builder, menu) = bar()
        func key(_ id: FlayerMenuItemID) throws -> (String, NSEvent.ModifierFlags) {
            let item = try gated(id, builder, menu)
            return (item.keyEquivalent, item.keyEquivalentModifierMask.intersection(.deviceIndependentFlagsMask))
        }
        #expect(try key(.vod) == ("j", [.command, .shift]))
        #expect(try key(.cinema) == ("e", [.command, .shift]))
        #expect(try key(.returnToLive) == ("l", [.command, .option]))
        #expect(try key(.sidebarToggle) == ("s", [.command, .control]))
        #expect(try key(.undo) == ("z", [.command]))
        #expect(try key(.layoutFirst) == ("1", [.command]) && key(.layoutSecond) == ("2", [.command]))
        for id in [FlayerMenuItemID.smartPlaylists, .skipIntroEnd, .skipOutroStart, .skipMidrollStart, .skipMidrollEnd, .skipClear,
                   .subtitleSync, .cinemaFullBrowse] {
            #expect(try key(id).0 == "", "\(id) has no shortcut")
        }
    }

    @Test func theMenuBarHasNoDuplicateShortcutsBesidesTheKnownCommandPaletteTwice() {
        let (builder, menu) = bar()
        var seen: [String: [String]] = [:]
        for item in items(in: menu) where !item.keyEquivalent.isEmpty {
            let mask = item.keyEquivalentModifierMask.intersection(.deviceIndependentFlagsMask).rawValue
            seen["\(item.keyEquivalent)/\(mask)", default: []].append(item.title)
        }
        let duplicates = seen.filter { $0.value.count > 1 }
        // 命令面板… in 显示 and 命令面板 in 帮助 share ⌘K since before this round; nothing new joins them.
        #expect(Set(duplicates.keys) == ["k/\(NSEvent.ModifierFlags.command.rawValue)"], "\(duplicates)")
        for id in FlayerMenuItemID.allCases {
            guard let item = items(in: menu).first(where: { builder.gate(of: $0) == id }), !item.keyEquivalent.isEmpty else { continue }
            let mask = item.keyEquivalentModifierMask.intersection(.deviceIndependentFlagsMask).rawValue
            #expect(seen["\(item.keyEquivalent)/\(mask)"]?.count == 1, "\(id) shares its shortcut")
        }
    }

    @Test func aMenuBuiltWithoutASessionListsEveryNewItemForTheShortcutDocument() throws {
        let (builder, menu) = bar()
        for id in FlayerMenuItemID.allCases {
            #expect(try !gated(id, builder, menu).isHidden, "\(id)")
        }
    }

    @Test func switchedOffItemsAreHiddenAndTheirShortcutsDoNothing() throws {
        let (builder, menu) = bar()
        let off = input(FlayerPreferences())
        builder.apply(off, to: menu)
        for id in [FlayerMenuItemID.vod, .cinema, .smartPlaylists, .skip, .skipIntroEnd, .skipOutroStart, .skipMidrollStart, .skipMidrollEnd,
                   .skipClear, .subtitleSync, .cinemaFullBrowse] {
            let item = try gated(id, builder, menu)
            #expect(item.isHidden, "\(id) is hidden")
            #expect(!builder.validate(item, gate: id, input: off), "\(id) cannot fire its shortcut")
        }
        for id in [FlayerMenuItemID.returnToLive, .sidebarToggle, .undo, .layoutFirst, .layoutSecond] {
            #expect(!(try gated(id, builder, menu)).isHidden, "\(id) stays")
        }
        // Everything on: back again.
        let on = readyInput(allOn())
        builder.apply(on, to: menu)
        for id in [FlayerMenuItemID.vod, .cinema, .smartPlaylists, .skip, .skipMidrollEnd, .subtitleSync, .cinemaFullBrowse] {
            let item = try gated(id, builder, menu)
            #expect(!item.isHidden && builder.validate(item, gate: id, input: on), "\(id)")
        }
    }

    @Test func aDisabledItemShowsItsReasonAsATooltipAndAnEnabledOneShowsNone() throws {
        let (builder, menu) = bar()
        let playing = input { $0.hasMedia = true }
        builder.apply(playing, to: menu)
        let vod = try gated(.vod, builder, menu)
        #expect(vod.toolTip == FL("停止播放后可用") && !builder.validate(vod, gate: .vod, input: playing))
        let idle = input()
        builder.apply(idle, to: menu)
        #expect(vod.toolTip == nil && builder.validate(vod, gate: .vod, input: idle))
    }

    @Test func titlesFollowTheSituationOnTheMenuObjects() throws {
        let (builder, menu) = bar()
        builder.apply(input { $0.cinemaOnScreen = true; $0.sidebarHidden = true; $0.pendingUndoTitle = "撤销跳过片头" }, to: menu)   // l10n-ignore
        #expect(try gated(.layoutFirst, builder, menu).title == FL("以货架显示"))
        #expect(try gated(.layoutSecond, builder, menu).title == FL("以海报墙显示"))
        #expect(try gated(.sidebarToggle, builder, menu).title == FL("显示侧栏"))
        #expect(try gated(.undo, builder, menu).title == "撤销跳过片头")   // l10n-ignore
        builder.apply(input(), to: menu)
        #expect(try gated(.layoutFirst, builder, menu).title == FL("以网格显示"))
        #expect(try gated(.sidebarToggle, builder, menu).title == FL("隐藏侧栏"))
        #expect(try gated(.undo, builder, menu).title == FL("撤销"))
        // The ticks.
        builder.apply(input { $0.cinemaOnScreen = true; $0.cinemaDisplayMode = .posterWall; $0.isCinemaFullBrowse = true }, to: menu)
        #expect(try gated(.layoutFirst, builder, menu).state == .off && gated(.layoutSecond, builder, menu).state == .on)
        #expect(try gated(.cinemaFullBrowse, builder, menu).state == .on)
    }

    @Test func noSeparatorStandsFirstLastOrNextToAnotherWhateverIsSwitchedOff() {
        let (builder, menu) = bar()
        func check(_ label: String) {
            for menu in [menu] + items(in: menu).compactMap(\.submenu) {
                var previousWasSeparator = true
                var lastVisible: NSMenuItem?
                for item in menu.items where !item.isHidden {
                    if item.isSeparatorItem { #expect(!previousWasSeparator, "\(label): \(menu.title) has a separator first or twice") }
                    previousWasSeparator = item.isSeparatorItem
                    lastVisible = item
                }
                #expect(lastVisible?.isSeparatorItem != true, "\(label): \(menu.title) ends in a separator")
            }
        }
        builder.apply(input(FlayerPreferences()), to: menu); check("all off")
        builder.apply(input(allOn()), to: menu); check("all on")
        var skipsOnly = FlayerPreferences(); skipsOnly.vodEnabled = true; skipsOnly.setVodOptIn(.skipPoints, to: true)
        builder.apply(input(skipsOnly), to: menu); check("skip without mid-roll")
        var midrollOnly = allOn(); midrollOnly.cinemaEnabled = false; midrollOnly.smartPlaylistsEnabled = false
        builder.apply(input(midrollOnly), to: menu); check("file menu without cinema")
    }

    @Test func theUndoItemIsTheBuildersOwnAndKeepsTheStandardActionName() throws {
        let (builder, menu) = bar()
        let undo = try gated(.undo, builder, menu)
        #expect(undo.target === builder, "the builder decides between the player's undo and the responder chain's")
        #expect(undo.action == Selector(("undo:")))
        #expect(undo.keyEquivalent == "z" && undo.keyEquivalentModifierMask == .command)
    }

    @Test func theSkipMenuHasTheItemsOfTheSpecInOrder() throws {
        let (builder, menu) = bar()
        let parent = try gated(.skip, builder, menu)
        let children = try #require(parent.submenu).items
        let ids = children.map { builder.gate(of: $0) }
        #expect(ids == [.skipIntroEnd, .skipOutroStart, nil, .skipMidrollStart, .skipMidrollEnd, nil, .skipClear])
        #expect(children[2].isSeparatorItem && children[5].isSeparatorItem)
        // With the mid-roll switch off, exactly one separator is left between the two marks and 清除….
        var p = allOn(); p.setVodOptIn(.midrollSkips, to: false)
        builder.apply(input(p), to: menu)
        #expect(children.filter { !$0.isHidden }.map { builder.gate(of: $0) } == [.skipIntroEnd, .skipOutroStart, nil, .skipClear])
    }

    @Test func theItemsSitInTheMenusTheSpecNamesThem() throws {
        let (builder, menu) = bar()
        func owner(of id: FlayerMenuItemID) throws -> String {
            let item = try gated(id, builder, menu)
            return try #require(menu.items.first { $0.submenu.map { items(in: $0).contains(item) } == true }).title
        }
        #expect(try owner(of: .vod) == FL("文件") && owner(of: .cinema) == FL("文件") && owner(of: .smartPlaylists) == FL("文件"))
        #expect(try owner(of: .undo) == FL("编辑"))
        #expect(try owner(of: .returnToLive) == FL("播放", context: "playback") && owner(of: .skip) == FL("播放", context: "playback"))
        #expect(try owner(of: .subtitleSync) == FL("字幕"))
        for id in [FlayerMenuItemID.sidebarToggle, .layoutFirst, .layoutSecond, .cinemaFullBrowse] {
            #expect(try owner(of: id) == FL("显示"), "\(id)")
        }
    }

    @Test func theMenusThatChangeTheirItemsHaveTheBuilderAsDelegate() {
        let (builder, menu) = bar()
        let names = [FL("文件"), FL("编辑"), FL("播放", context: "playback"), FL("字幕"), FL("显示")]
        for item in menu.items where names.contains(item.title) {
            #expect(item.submenu?.delegate === builder, "\(item.title)")
        }
    }

    @Test func freshMainMenuWithSessionHidesDisabledGatedShortcutsImmediately() throws {
        let folder = try ArtworkTestSupport.scratchFolder("menu-initial-gate")
        defer { try? FileManager.default.removeItem(at: folder) }
        let controller = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                             playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
                                             library: MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite")))
        let session = FlayerSession(controller: controller)
        let prefs = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("prefs.json"))
        prefs.value.vodEnabled = false
        prefs.attach(to: session)

        let builder = FlayerMenuBuilder(session: session)
        let menu = builder.mainMenu(registeringIn: nil)
        let vodItem = try gated(.vod, builder, menu)
        let cinemaItem = try gated(.cinema, builder, menu)
        #expect(vodItem.isHidden && cinemaItem.isHidden, "disabled gated items must be hidden immediately without waiting for menuNeedsUpdate")
        let conflicts = FlayerKeyMenuConflicts.items(in: menu)
        #expect(!conflicts.contains { $0.key.lowercased() == "j" && $0.modifiers == [.command, .shift] })
        #expect(!conflicts.contains { $0.key.lowercased() == "e" && $0.modifiers == [.command, .shift] })
    }
}
