import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// What the home screen can do with one title, as the context menu of a tile, the hero and the 接着看 posters lists it. Items that
/// do not apply to a title are left out, not disabled.
enum HomeTitleAction: String, CaseIterable, Identifiable {
    case play, playFromStart, matchPoster, chooseImage, restoreAutomatic, addToSeries, reveal, remove

    var id: String { rawValue }

    var title: String {
        switch self {
        case .play: return FL("播放")
        case .playFromStart: return FL("从头播放")
        case .matchPoster: return FL("匹配海报…")
        case .chooseImage: return FL("选择图片…")
        case .restoreAutomatic: return FL("恢复自动海报")
        case .addToSeries: return FL("加入剧集…")
        case .reveal: return FL("在访达中显示")
        case .remove: return FL("从最近播放中移除")
        }
    }

    /// The menu's groups in order, each without the actions that do not apply. 从头播放 only exists for a title with something to
    /// resume (otherwise 播放 already starts at the beginning), 恢复自动海报 only while the title is locked (a chosen image or a hand match),
    /// 加入剧集… only for a standalone film when Home has at least one series and history is on, and 在访达中显示 only for files on this Mac.
    static func groups(for title: HomeTitle, isLocked: Bool, canAddToSeries: Bool = false) -> [[HomeTitleAction]] {
        var play: [HomeTitleAction] = [.play]
        if title.isUnfinished { play.append(.playFromStart) }
        var poster: [HomeTitleAction] = [.matchPoster, .chooseImage]
        if isLocked { poster.append(.restoreAutomatic) }
        var groups = [play, poster]
        if canAddToSeries && title.kind == .film { groups.append([.addToSeries]) }
        if title.canReveal { groups.append([.reveal]) }
        groups.append([.remove])
        return groups
    }
}

/// Runs the actions of a title. Failures are said on the OSD (the screen has no other place for them).
@MainActor
struct HomeTitleActions {
    let session: FlayerSession
    /// File choice is separate from assigning the picked picture; tests can cancel it without presenting a panel.
    var pickPosterURL: @MainActor () -> URL? = HomeTitleActions.openPosterPanel

    private var home: FlayerHomeService { session.home }

    static func canAddToSeries(_ title: HomeTitle, home: FlayerHomeService) -> Bool {
        guard title.kind == .film, home.preferences.value.persistHistory else { return false }
        return home.model.model.allTitles.contains { $0.kind == .series }
    }

    func perform(_ action: HomeTitleAction, on title: HomeTitle) {
        switch action {
        case .play: home.play(title)
        case .playFromStart: home.playFromStart(title)
        case .matchPoster:
            Task {
                await HomeMatchDialog.present(home: home, title: title, window: NSApp.keyWindow ?? NSApp.mainWindow,
                                              chooseImage: { chooseImage(for: title) }, openSettings: { session.onShowSettings?(.general) })
            }
        case .chooseImage: chooseImage(for: title)
        case .restoreAutomatic: Task { report(await home.restoreAutomaticPoster(for: title)) }
        case .addToSeries:
            Task {
                guard let chosenSeriesKey = await HomeSeriesPickerDialog.present(
                    home: home,
                    film: title,
                    window: NSApp.keyWindow ?? NSApp.mainWindow
                ) else { return }
                await home.model.refreshAndWait()
                showSeries(chosenSeriesKey, insteadOf: title)
            }
        case .reveal: home.reveal(title)
        case .remove: home.removeFromRecent(title)
        }
    }

    /// The film now belongs to a series: its page, if it is still the one there, becomes the page of the series. The settings may have
    /// been opened over it meanwhile, and stay.
    func showSeries(_ key: String, insteadOf film: HomeTitle) {
        guard session.ui.navigation.routeBehindSettings.titleKey == film.key else { return }
        session.ui.navigation.replaceTitle(key: key, selectingSeason: nil)
    }

    private func chooseImage(for title: HomeTitle) {
        guard let url = pickPosterURL() else { return }
        Task { report(await home.chooseImage(for: title, at: url)) }
    }

    static func openPosterPanel() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.jpeg, .png, .webP]
        panel.message = FL("选择一张图片作为海报")
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func report(_ result: Result<Void, HomeActionError>) {
        if case .failure(let error) = result { session.ui.showOSD(error.message, symbol: "exclamationmark.triangle") }
    }
}

// MARK: - Menus

/// The context menu of a title in SwiftUI.
struct HomeTitleMenu: View {
    /// The menu's groups (`HomeArt.menuGroups(for:home:)` on the wall and the hero, `HomeTitleAction.groups` elsewhere).
    let groups: [[HomeTitleAction]]
    let perform: (HomeTitleAction) -> Void

    var body: some View {
        ForEach(Array(groups.enumerated()), id: \.offset) { index, group in
            if index > 0 { Divider() }
            ForEach(group) { action in
                Button(action.title) { perform(action) }
            }
        }
    }
}

/// Where a tile or row is on screen, so that the menu key or `⋯` button can open the same menu there.
@MainActor
final class HomeMenuAnchor: ObservableObject {
    fileprivate weak var view: NSView?
    /// Shows a finished menu and says whether something was chosen. It waits until the menu is closed, so a test puts its own here.
    static var present: (_ menu: NSMenu, _ point: NSPoint, _ view: NSView) -> Bool = { $0.popUp(positioning: nil, at: $1, in: $2) }

    struct MenuItem {
        var title: String
        var isEnabled: Bool = true
        var isChecked: Bool = false
        var submenu: [MenuItem]? = nil
        var run: (() -> Void)? = nil
    }

    /// Pops the title's menu up at the tile's centre. Does nothing before the tile has a window.
    func popUp(actions groups: [[HomeTitleAction]], perform: @escaping (HomeTitleAction) -> Void) {
        popUp(groups: groups.map { group in group.map { action in (title: action.title, run: { perform(action) }) } })
    }

    /// Pops a menu of grouped entries up at the anchor's centre (a separator between groups): the menu key on a row of the detail page.
    func popUp(groups: [[(title: String, run: () -> Void)]]) {
        popUp(sections: groups.map { group in group.map { MenuItem(title: $0.title, run: $0.run) } })
    }

    /// Pops a rich AppKit menu supporting submenus, checkmarks, and disabled items.
    /// When dismissed without choosing an item (for example with Esc), restores the prior first responder and invokes `onCancel`.
    func popUp(sections: [[MenuItem]], atTrailingEdge: Bool = false, onCancel: (() -> Void)? = nil) {
        guard let view, let window = view.window else { return }
        let nonEmpty = sections.filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { return }
        let previousResponder = window.firstResponder
        let menu = NSMenu()
        menu.autoenablesItems = false
        for (index, section) in nonEmpty.enumerated() {
            if index > 0 { menu.addItem(.separator()) }
            for entry in section {
                menu.addItem(makeNSMenuItem(entry))
            }
        }
        let point = atTrailingEdge
            ? NSPoint(x: view.bounds.maxX - 16, y: view.bounds.midY)
            : NSPoint(x: view.bounds.midX, y: view.bounds.midY)
        let chosen = Self.present(menu, point, view)
        if !chosen {
            if let previousResponder, window.firstResponder !== previousResponder {
                _ = window.makeFirstResponder(previousResponder)
            }
            onCancel?()
        }
    }

    /// Wraps a popover's `isPresented` binding so that when the popover itself dismisses (not when the app clears the
    /// binding directly), keyboard focus returns to the anchor button only if dismissal was not caused by a pointer click
    /// and nothing else took focus in the meantime.
    func popoverPresentation(
        isPresented: Binding<Bool>,
        hasOtherFocus: @escaping @MainActor () -> Bool = { false },
        currentEvent: @escaping @MainActor () -> NSEvent? = { NSApp?.currentEvent },
        keyWindow: @escaping @MainActor () -> NSWindow? = { NSApp?.keyWindow },
        isAppActive: @escaping @MainActor () -> Bool = { NSApp?.isActive ?? false },
        restoreFocus: @escaping @MainActor () -> Void
    ) -> Binding<Bool> {
        Binding(
            get: { isPresented.wrappedValue },
            set: { [weak self] open in
                let wasOpen = isPresented.wrappedValue
                isPresented.wrappedValue = open
                guard wasOpen, !open, let self else { return }
                guard Self.allowsPopoverFocusReturn(for: currentEvent()) else { return }
                let wasActive = isAppActive()
                DispatchQueue.main.async { [weak self] in
                    guard let self, !isPresented.wrappedValue,
                          !(wasActive && !isAppActive()),
                          self.canReturnFocusAfterPopover(hasOtherFocus: hasOtherFocus(),
                                                          keyWindow: keyWindow(),
                                                          isAppActive: isAppActive()) else { return }
                    restoreFocus()
                }
            }
        )
    }

    /// Pointer clicks outside a popover dismiss it in favor of whatever the user clicked, so focus must not jump back.
    static func allowsPopoverFocusReturn(for event: NSEvent?) -> Bool {
        guard let event else { return true }
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseUp, .rightMouseUp, .otherMouseUp:
            return false
        default:
            return true
        }
    }

    /// True only while the anchor's window still owns focus and neither another SwiftUI control, another AppKit control,
    /// a sheet nor another window has taken it.
    func canReturnFocusAfterPopover(hasOtherFocus: Bool, keyWindow: NSWindow?, isAppActive: Bool) -> Bool {
        guard !hasOtherFocus, let view, let window = view.window else { return false }
        if window.attachedSheet != nil { return false }
        if let keyWindow, keyWindow !== window { return false }
        if isAppActive && !window.isKeyWindow { return false }
        guard let responder = window.firstResponder, responder !== window else { return true }
        guard let responderView = responder as? NSView else { return false }
        let isHostContainer = view.isDescendant(of: responderView)
            && !(responderView is NSControl)
            && !(responderView is NSTextView)
        return isHostContainer
    }

    private func makeNSMenuItem(_ entry: MenuItem) -> NSMenuItem {
        if let children = entry.submenu {
            let parent = NSMenuItem(title: entry.title, action: nil, keyEquivalent: "")
            parent.isEnabled = entry.isEnabled
            let sub = NSMenu()
            sub.autoenablesItems = false
            for child in children {
                sub.addItem(makeNSMenuItem(child))
            }
            parent.submenu = sub
            return parent
        }
        let item = NSMenuItem(title: entry.title, action: entry.run != nil ? #selector(HomeMenuTarget.fire) : nil, keyEquivalent: "")
        item.isEnabled = entry.isEnabled
        item.state = entry.isChecked ? .on : .off
        if let run = entry.run {
            let target = HomeMenuTarget(run)
            item.target = target
            item.representedObject = target
        }
        return item
    }
}

private final class HomeMenuTarget: NSObject {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
    @objc func fire() { run() }
}

struct HomeMenuAnchorView: NSViewRepresentable {
    let anchor: HomeMenuAnchor

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        anchor.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { anchor.view = view }
}
