import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// What the home screen can do with one title, as the context menu of a tile, the hero and the 接着看 posters lists it. Items that
/// do not apply to a title are left out, not disabled.
enum HomeTitleAction: String, CaseIterable, Identifiable {
    case play, playFromStart, matchPoster, chooseImage, restoreAutomatic, reveal, remove

    var id: String { rawValue }

    var title: String {
        switch self {
        case .play: return FL("播放")
        case .playFromStart: return FL("从头播放")
        case .matchPoster: return FL("匹配海报…")
        case .chooseImage: return FL("选择图片…")
        case .restoreAutomatic: return FL("恢复自动海报")
        case .reveal: return FL("在访达中显示")
        case .remove: return FL("从最近播放中移除")
        }
    }

    /// The menu's groups in order, each without the actions that do not apply. 从头播放 only exists for a title with something to
    /// resume (otherwise 播放 already starts at the beginning), 恢复自动海报 only while the poster is one the user chose, and
    /// 在访达中显示 only for files on this Mac.
    static func groups(for title: HomeTitle, hasUserPoster: Bool) -> [[HomeTitleAction]] {
        var play: [HomeTitleAction] = [.play]
        if title.isUnfinished { play.append(.playFromStart) }
        var poster: [HomeTitleAction] = [.matchPoster, .chooseImage]
        if hasUserPoster { poster.append(.restoreAutomatic) }
        var groups = [play, poster]
        if title.canReveal { groups.append([.reveal]) }
        groups.append([.remove])
        return groups
    }
}

/// Runs the actions of a title. Failures are said on the OSD (the screen has no other place for them).
@MainActor
struct HomeTitleActions {
    let session: FlayerSession

    private var home: FlayerHomeService { session.home }

    func perform(_ action: HomeTitleAction, on title: HomeTitle) {
        switch action {
        case .play: home.play(title)
        case .playFromStart: home.playFromStart(title)
        case .matchPoster: Task { await HomeMatchDialog.present(home: home, title: title, window: NSApp.keyWindow ?? NSApp.mainWindow) }
        case .chooseImage: chooseImage(for: title)
        case .restoreAutomatic: Task { report(await home.restoreAutomaticPoster(for: title)) }
        case .reveal: home.reveal(title)
        case .remove: home.removeFromRecent(title)
        }
    }

    private func chooseImage(for title: HomeTitle) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.jpeg, .png, .webP]
        panel.message = FL("选择一张图片作为海报")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { report(await home.chooseImage(for: title, at: url)) }
    }

    private func report(_ result: Result<Void, HomeActionError>) {
        if case .failure(let error) = result { session.ui.showOSD(error.message, symbol: "exclamationmark.triangle") }
    }
}

// MARK: - Menus

/// The context menu of a title in SwiftUI.
struct HomeTitleMenu: View {
    let title: HomeTitle
    let hasUserPoster: Bool
    let perform: (HomeTitleAction) -> Void

    var body: some View {
        let groups = HomeTitleAction.groups(for: title, hasUserPoster: hasUserPoster)
        ForEach(Array(groups.enumerated()), id: \.offset) { index, group in
            if index > 0 { Divider() }
            ForEach(group) { action in
                Button(action.title) { perform(action) }
            }
        }
    }
}

/// Where a tile is on screen, so that the menu key can open the same menu there. The view is found once the tile is in a window.
@MainActor
final class HomeMenuAnchor: ObservableObject {
    fileprivate weak var view: NSView?

    /// Pops the title's menu up at the tile's centre. Does nothing before the tile has a window.
    func popUp(_ title: HomeTitle, hasUserPoster: Bool, perform: @escaping (HomeTitleAction) -> Void) {
        let groups = HomeTitleAction.groups(for: title, hasUserPoster: hasUserPoster)
        popUp(groups: groups.map { group in group.map { action in (title: action.title, run: { perform(action) }) } })
    }

    /// Pops a menu of grouped entries up at the anchor's centre (a separator between groups): the menu key on a row of the detail page.
    func popUp(groups: [[(title: String, run: () -> Void)]]) {
        guard let view, view.window != nil else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        for (index, group) in groups.enumerated() {
            if index > 0 { menu.addItem(.separator()) }
            for entry in group {
                let item = NSMenuItem(title: entry.title, action: #selector(HomeMenuTarget.fire), keyEquivalent: "")
                let target = HomeMenuTarget(entry.run)
                item.target = target
                item.representedObject = target
                menu.addItem(item)
            }
        }
        menu.popUp(positioning: nil, at: NSPoint(x: view.bounds.midX, y: view.bounds.midY), in: view)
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
