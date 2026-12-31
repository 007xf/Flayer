import AppKit
import SwiftUI

extension FlayerRenderSurfaces {
    private static let narrow700 = CGSize(width: 700, height: 720)
    private static let narrow640 = CGSize(width: 640, height: 720)
    private static let narrow520 = CGSize(width: 520, height: 720)

    /// The home screen in the main window: the real chrome view over the video stand-in, on the home fixture's library.
    /// A title page to photograph: which title of the library opens, and the synthetic reading its page is drawn from.
    struct DetailRequest {
        var pick: (HomeModel) -> HomeTitle?
        var make: (HomeTitle) -> TitleDetailFixture
    }

    static func homeStage(_ env: FlayerRenderEnv, _ scene: FlayerRenderHomeFixture.Scene, whiteHero: Bool = false, dropTargeted: Bool = false,
                          scrolled: Bool = false, recentsPage: Bool = false, launchProgress: Double? = nil, detail: DetailRequest? = nil,
                          detailPoster: FlayerSnapshotContext.DetailPosterState? = nil,
                          configure: (FlayerSession) -> Void = { _ in }) -> FlayerRenderBuilt {
        guard let fixture = try? env.fixture.homeFixture() else { return FlayerRenderBuilt(view: NSView()) }
        fixture.reset()
        fixture.install(scene)
        prepareGround(fixture.session, env)
        fixture.session.ui.navigation.select(.home)   // the session is shared by every surface: start from the home page
        FlayerPreferencesStore.shared.value.vodEnabled = false
        configure(fixture.session)
        FlayerRenderHome.prepare(fixture.session, whiteHero: whiteHero, keyArt: scene == .many, mixedRecents: scene == .mixedRecents || scene == .longRecents)
        var detailFixture: TitleDetailFixture?
        if let detail, let title = detail.pick(fixture.session.home.model.model) {
            detailFixture = detail.make(title)
            fixture.session.ui.navigation.openTitle(key: title.key)
        }
        // A title page without any picture asks for the wall's; this one is about there being none.
        let bare = detailFixture.map { $0.hidesPoster && $0.backdrop == nil && $0.tmdbBackdrop == nil } ?? false
        FlayerRenderStills.install(in: fixture.session, whiteHero: whiteHero, bare: bare)
        if recentsPage { FlayerRenderRecents.install(scene, in: fixture) }
        let root = FlayerCanvasView(frame: NSRect(origin: .zero, size: env.size))
        root.showsMedia = false
        pin(videoLayer(env), in: root)
        let session = fixture.session
        let context = FlayerSnapshotContext(standInGlass: true, legacyMaterials: env.options.legacyMaterials, launchProgress: launchProgress,
                                            homeScrolled: scrolled, dropTargeted: dropTargeted, homeRecentsPage: recentsPage, detailPoster: detailPoster)
        let chrome = NSHostingView(rootView: AnyView(PlayerChromeView(session: session)
            .environment(\.flayerKeyboardFocus, session.ui.keyboardFocus)
            .flayerTextScaleRoot()
            .flayerHostedRoot()
            .environment(\.flayerSnapshot, context)
            .environment(\.titleDetailFixture, detailFixture)
            .environment(\.flayerAccessibility, env.options.accessibilityOverride)))
        chrome.sizingOptions = []
        pin(chrome, in: root)
        var built = FlayerRenderBuilt(view: root)
        built.configureWindow = { FlayerWindowController.configureWindow($0, showsMedia: false) }
        built.notes.append("Titles, files and posters are invented; the posters are drawn in code. The library is the home fixture's own.")
        return built
    }

    private static func stickyBar(width: CGFloat) -> FlayerRenderSurface {
        .init(name: "home-compact-sticky-play-" + String(Int(width)), group: "home", size: CGSize(width: width, height: 180)) { env in
            env.fixture.apply(.home)
            FlayerPreferencesStore.shared.value.vodEnabled = true
            let back = HomePage.drives.title + " · " + String(repeating: longFolderName + " ", count: 3) + "4K"
            let short = FL("首页")
            @MainActor func row(_ title: String, playing: Bool) -> HomeTopRow {
                HomeTopRow(compact: true, scrolled: playing, page: .drives, selectPage: { _ in }, openSearch: {},
                           openPalette: {}, openAction: { _ in },
                           detail: .init(backTitle: title, backLabel: title, back: {}, stickyTitle: playing ? longFolderName : nil,
                                         play: playing ? .init(title: FL("继续播放"), isEnabled: true, action: {}) : nil),
                           pages: [.home, .recents, .cinema])
            }
            let chrome = VStack(spacing: FlayerSpace.xxs) {
                row(back, playing: true)
                row(short, playing: false)
                row(short, playing: true)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(FlayerPalette.Surface.background).flayerFamilyRoot(.surface).flayerTextScaleRoot()
            var result = FlayerRenderBuilt(view: env.host(chrome))
            result.notes.append("Real compact detail rows: long with Play, short without, and the same short back pill with Play. All destinations enabled.")
            return result
        }
    }

    static let home: [FlayerRenderSurface] = [
        stickyBar(width: 520), stickyBar(width: 640), stickyBar(width: 800),
        .init(name: "home-sidebar-short", group: "home", size: CGSize(width: 300, height: 400)) { env in
            env.fixture.apply(.home)
            FlayerPreferencesStore.shared.value.vodEnabled = true
            let side = HomeSidebar(page: .cinema, select: { _ in }, openAction: { _ in }, openSettings: {},
                                   width: HomeSidebar.width(), cinemaEnabled: true)
                .frame(maxWidth: .infinity, alignment: .leading).flayerFamilyRoot(.surface).flayerTextScaleRoot()
            return FlayerRenderBuilt(view: env.host(side))
        },
        .init(name: "home-many", group: "home", usesWindowSize: true) { homeStage($0, .many) },
        .init(name: "home-few", group: "home", usesWindowSize: true) { env in
            var built = homeStage(env, .few)
            built.notes.append("A short library: the first-time online-matching notice stands above the film's title; the opening actions follow the wall below the window's edge.")
            return built
        },
        .init(name: "home-first-launch", group: "home", usesWindowSize: true) { homeStage($0, .first) },
        .init(name: "home-first-launch-online-notice", group: "home", usesWindowSize: true) { env in
            var built = homeStage(env, .first) { _ in
                FlayerPreferencesStore.shared.value.onlinePosterNoticeDismissed = false
                FlayerPreferencesStore.shared.value.onlinePosterNoticeVersion = 0
            }
            built.notes.append("Empty library on first launch with the v2 online poster matching notice shown above the headline.")
            return built
        },
        .init(name: "home-first-launch-wrap", group: "home", size: narrow700) { env in
            var built = homeStage(env, .first)
            built.notes.append("The first launch in a 700 pt window without a sidebar.")
            return built
        },
        .init(name: "home-action-cards-wrap", group: "home", size: CGSize(width: 640, height: 220)) { env in
            // A separate fixture caption (not a user-visible string) exercises equal heights independently of the language.
            let cards = FlayerEqualHeightRow(spacing: FlayerMetrics.homeCardRowGap) {
                FlayerActionCard(symbol: "folder", title: "Open", caption: "Short caption", layout: .vertical, fillsHeight: true) {}
                FlayerActionCard(symbol: "link", title: "Paste", caption: "A caption long enough that it has to wrap onto a second line in a card this narrow", layout: .vertical, fillsHeight: true) {}
                FlayerActionCard(symbol: "dot.radiowaves.left.and.right", title: "Live", caption: "Another short caption", layout: .vertical, fillsHeight: true) {}
            }
            .padding(FlayerSpace.xl)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(FlayerPalette.Surface.background)
            .flayerFamilyRoot(.surface)
            .flayerTextScaleRoot()
            var built = FlayerRenderBuilt(view: env.host(cards))
            built.notes.append("Fixture captions: one wraps to two lines, and all three cards share the taller height.")
            return built
        },
        .init(name: "home-drag-over", group: "home", usesWindowSize: true) { env in
            var built = homeStage(env, .many, dropTargeted: true)
            built.notes.append("The drag-over state is forced; in the app it shows only while something is dragged over the window.")
            return built
        },
        .init(name: "home-compact-pages-520", group: "home", size: CGSize(width: 520, height: 408)) { env in
            env.fixture.apply(.home)
            // Only the isolated snapshot preferences. No synthetic action opens a page or reads a provider.
            FlayerPreferencesStore.shared.value.vodEnabled = true
            let pages: [HomePage] = [.home, .recents, .cinema, .vod, .drives]
            let chrome = VStack(spacing: 0) {
                ForEach(pages, id: \.self) { page in
                    HomeTopRow(compact: true, scrolled: false, page: page, selectPage: { _ in }, openSearch: {},
                               openPalette: {}, openAction: { _ in }, pages: [.home, .recents, .cinema])
                    Divider()
                }
                HomeTopRow(compact: true, scrolled: true, page: .drives, selectPage: { _ in }, openSearch: {},
                           openPalette: {}, openAction: { _ in },
                           detail: .init(backTitle: HomePage.drives.title, backLabel: HomePage.drives.title, back: {}),
                           pages: [.home, .recents, .cinema])
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).background(FlayerPalette.Surface.background)
            .flayerFamilyRoot(.surface).flayerTextScaleRoot()
            var result = FlayerRenderBuilt(view: env.host(chrome))
            result.notes.append("Actual compact rows, in order: Home, Recents, Cinema, online video, drives, then a drive detail. No buttons are invoked.")
            return result
        },
        .init(name: "home-strip-visible-wall", group: "home", size: CGSize(width: 1348, height: 1040)) { env in
            var result = homeStage(env, .many)
            result.notes.append("A tall window: the stills of Continue Watching and the Recently Played wall are both visible; the films shown as stills are not on this wall.")
            return result
        },
        .init(name: "home-narrow-700", group: "home", size: narrow700) { homeStage($0, .many) },
        .init(name: "home-narrow-520", group: "home", size: narrow520) { homeStage($0, .many) },
        .init(name: "home-narrow-700-recents", group: "home", size: narrow700) { env in
            var built = homeStage(env, .many, recentsPage: true)
            built.notes.append("The Recently Played page in a window with no sidebar: the top row carries the Home / Recently Played switch, left of the four open buttons; the wall has as many columns as fit.")
            return built
        },
        .init(name: "home-narrow-640-recents", group: "home", size: narrow640) { env in
            var built = homeStage(env, .longRecents, recentsPage: true)
            built.notes.append("The Recently Played page where its tiles are narrowest, with an episode that has more than an hour left: all episodes take their short form, so that the time stays.")
            return built
        },
        .init(name: "home-narrow-520-recents", group: "home", size: narrow520) { env in
            var built = homeStage(env, .many, recentsPage: true)
            built.notes.append("As the 700 pt picture, at the narrowest window: the switch, the search field and the four buttons share one row.")
            return built
        },
        .init(name: "home-narrow-520-drag-over", group: "home", size: narrow520) { env in
            var built = homeStage(env, .many, dropTargeted: true)
            built.notes.append("The drag-over state in a narrow window: dark, with one line in the middle.")
            return built
        },
        .init(name: "home-strip-3", group: "home", size: CGSize(width: FlayerMetrics.homeContinueStripBreakpoint + FlayerFit.SidebarMaximum.home, height: 720)) { env in
            var built = homeStage(env, .many)
            built.notes.append("The narrowest window that keeps the sidebar in every language: the row of stills runs out at the window's edge.")
            return built
        },
        .init(name: "home-strip-4", group: "home", size: CGSize(width: 1208, height: 720)) { env in
            var built = homeStage(env, .many)
            built.notes.append("A 992 pt content column: four stills and part of the next.")
            return built
        },
        .init(name: "home-strip-5", group: "home", size: CGSize(width: 1348, height: 720)) { env in
            var built = homeStage(env, .many)
            built.notes.append("A 1132 pt content column: the row of stills.")
            return built
        },
        .init(name: "home-scrolled", group: "home", usesWindowSize: true) { env in
            var built = homeStage(env, .many, scrolled: true)
            built.notes.append("Scrolled down to the wall: the ground is out of focus and the content fades out under the top row.")
            return built
        },
        .init(name: "home-recents-page", group: "home", usesWindowSize: true) { env in
            var built = homeStage(env, .many, recentsPage: true)
            built.notes.append("The Recently Played page of the sidebar: the films by day as a wall of wide pictures, the first one out of focus on the ground.")
            return built
        },
        .init(name: "home-recents-empty", group: "home", usesWindowSize: true) { env in
            var built = homeStage(env, .first, recentsPage: true) { $0.ui.navigation.select(.recents) }
            built.notes.append("The Recently Played page before anything was played: the first screen of the first launch.")
            return built
        },
        .init(name: "home-recents-mixed", group: "home", usesWindowSize: true) { env in
            var built = homeStage(env, .mixedRecents, recentsPage: true)
            built.notes.append("Four days on the Recently Played page with every kind of picture: a still, a frame of the file, a poster set in 16:9, and none.")
            return built
        },
        .init(name: "home-recents-long-name", group: "home", usesWindowSize: true) { env in
            var built = homeStage(env, .longRecents, recentsPage: true)
            built.notes.append("The Recently Played page with one very long file name: it is cut in one line under its picture and moves nothing.")
            return built
        },
        .init(name: "home-hero-contrast", group: "home", usesWindowSize: true) { env in
            var built = homeStage(env, .many, whiteHero: true)
            built.notes.append("The film's still is plain white: the worst case for the white text on the ground.")
            return built
        },
        .init(name: "home-launch", group: "home", usesWindowSize: true) { env in
            var built = homeStage(env, .many, launchProgress: env.options.launchProgress)
            built.notes.append("The launch moment is frozen at \(env.options.launchProgress) of its length (--launch-progress); the instant is the live one; the ground is blended from its two pictures.")
            return built
        },
        .init(name: "home-generated-posters", group: "home", size: CGSize(width: 1120, height: 1290)) { env in
            var built = FlayerRenderBuilt(view: env.host(HomeGeneratedPosterWall().flayerTextScaleRoot()))
            built.notes.append("24 titles of the home fixture with posters from the app's own generator (no text on them; the title and year are under each tile), six columns; three tiles carry the fixture's drawn key art, as real posters would sit beside them.")
            return built
        },
        .init(name: "home-tile-menu", group: "home", size: CGSize(width: 760, height: 420)) { env in
            var built = FlayerRenderBuilt(view: env.host(HomeMenuGallery().flayerTextScaleRoot()))
            // A real menu is as wide as its longest item: the stand-ins are too, and wrap onto a second row (taller picture) when the
            // five do not fit side by side in 760 pt.
            let rows = HomeMenuGallery.rowCount(available: 760)
            if rows > 1 { built.size = CGSize(width: 760, height: 420 + CGFloat(rows - 1) * 300) }
            built.notes.append("The context menu cannot be opened offscreen: this lists what it holds for five kinds of title (a title matched by hand offers the restore item like one with a chosen picture), each as wide as its longest item (the real menu is an NSMenu and sizes itself).")
            return built
        },
        .init(name: "match-dialog-results", group: "home") { env in
            dialog(env, width: HomeMatchDialog.width) { HomeMatchDialog(model: HomeMatchFixture.model(.results), autoSearch: false) { _ in } }
        },
        .init(name: "match-dialog-notice-unanswered", group: "home") { env in
            dialog(env, width: HomeMatchDialog.width) { HomeMatchDialog(model: HomeMatchFixture.pending(), autoSearch: false) { _ in } }
        },
        .init(name: "match-dialog-notice-unanswered-season", group: "home") { env in
            dialog(env, width: HomeMatchDialog.width) { HomeMatchDialog(model: HomeMatchFixture.pending(season: true), autoSearch: false) { _ in } }
        },
        .init(name: "match-dialog-notice-unanswered-results", group: "home") { env in
            dialog(env, width: HomeMatchDialog.width) { HomeMatchDialog(model: HomeMatchFixture.pending(stored: true), autoSearch: false) { _ in } }
        },
        .init(name: "match-dialog-notice-six", group: "home") { env in
            dialog(env, width: HomeMatchDialog.width) {
                HomeMatchDialog(model: HomeMatchFixture.pending(stored: true, storedCount: 6), autoSearch: false) { _ in }
            }
        },
        .init(name: "match-dialog-no-services", group: "home") { env in
            dialog(env, width: HomeMatchDialog.width) {
                HomeMatchDialog(model: HomeMatchFixture.model(.noServices), autoSearch: false, chooseImage: {}) { _ in }
            }
        },
        .init(name: "match-dialog-off", group: "home") { env in
            dialog(env, width: HomeMatchDialog.width) { HomeMatchDialog(model: HomeMatchFixture.model(.matchingOff), autoSearch: false) { _ in } }
        },
        .init(name: "match-dialog-history-off", group: "home") { env in
            dialog(env, width: HomeMatchDialog.width) { HomeMatchDialog(model: HomeMatchFixture.model(.historyOff), autoSearch: false, openSettings: {}) { _ in } }
        },
        .init(name: "match-dialog-empty", group: "home") { env in
            dialog(env, width: HomeMatchDialog.width) { HomeMatchDialog(model: HomeMatchFixture.model(.empty), autoSearch: false) { _ in } }
        },
        .init(name: "match-dialog-error", group: "home") { env in
            dialog(env, width: HomeMatchDialog.width) { HomeMatchDialog(model: HomeMatchFixture.model(.failed), autoSearch: false, chooseImage: {}) { _ in } }
        },
    ]
}

/// Candidates for the match dialog's pictures: invented titles with posters drawn in code and addresses that are never requested.
@MainActor
enum HomeMatchFixture {
    /// The candidates of the match dialog (title, year, service, kind). The third is the Chinese-titled one (`--sample-text latin` names it in English).
    static var candidateRows: [(String, Int, ArtworkService, MediaKindGuess)] { [
        ("Night Shift", 2021, .tmdb, .series), ("Night Shift: Origins", 2023, .tmdb, .series), (FlayerRenderSampleText.pick("夜班医生", latin: "Night Ward"), 2021, .bangumi, .series),  // l10n-ignore
        ("Night Shift (Special)", 2019, .tvmaze, .series), ("The Night Shift Files", 2016, .tvmaze, .series),
    ] }

    static func pending(season: Bool = false, stored: Bool = false, storedCount: Int = 1) -> HomeMatchModel {
        let name = "晴空物语" // l10n-ignore
        let candidate = ArtworkSearchCandidate(service: .tmdb, providerID: "731", title: name, year: 2021, kind: .series,
                                               posterURL: URL(fileURLWithPath: "/fixture/sky.png"))
        let scope = season ? HomeMatchScope(folderName: "S02", fileCount: 3, season: 2, anchor: candidate) : nil
        let backend = HomeMatchModel.Backend(search: { _, _, _ in ArtworkCandidateSearch(state: .searched, candidates: [], failedServices: []) },
                                             poster: { _ in nil }, choose: { _ in .success(()) }, turnOnMatching: {}, awaitsPosterAnswer: { true })
        let names = ["时轨之门", "星环战记", "晴空物语", "雾港的回声"] // l10n-ignore
        let rows = [candidate] + (1..<max(1, storedCount)).map { index in
            ArtworkSearchCandidate(service: .tmdb, providerID: "fixture-\(index)", title: names[index % names.count],
                                   year: 2021 + index, kind: .series, posterURL: URL(fileURLWithPath: "/fixture/\(index).png"))
        }
        var images: [String: NSImage] = [:]
        for row in rows {
            if let cg = GeneratedPosterRenderer.render(GeneratedPosterContent(title: row.title), width: 120) {
                images[row.id] = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
        }
        return HomeMatchModel(title: name, year: 2021, kind: .series, phase: stored ? .results : .noticeUnanswered,
                              images: images, suggestedCandidates: stored ? rows : [], scope: scope, backend: backend)
    }

    static func model(_ phase: HomeMatchModel.Phase) -> HomeMatchModel {
        let rows = candidateRows
        let candidates = rows.enumerated().compactMap { index, row -> ArtworkSearchCandidate? in
            URL(string: "https://example.invalid/poster/\(index)").map { ArtworkSearchCandidate(service: row.2, providerID: "fixture-\(index)", title: row.0, year: row.1, kind: row.3, posterURL: $0) }
        }
        var images: [String: NSImage] = [:]
        for candidate in candidates {
            if let image = GeneratedPosterRenderer.render(GeneratedPosterContent(title: candidate.title), width: 120) {
                images[candidate.id] = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
            }
        }
        let backend = HomeMatchModel.Backend(search: { _, _, _ in ArtworkCandidateSearch(state: .searched, candidates: [], failedServices: []) },
                                             poster: { _ in nil }, choose: { _ in .success(()) }, turnOnMatching: {})
        switch phase {
        case .results: return HomeMatchModel(title: "Night Shift", year: 2021, kind: .series, phase: .results, candidates: candidates, images: images, backend: backend)
        case .matchingOff: return HomeMatchModel(title: "Night Shift", year: 2021, kind: .series, phase: .matchingOff, backend: backend)
        case .empty: return HomeMatchModel(title: "Night Shift Zero", year: nil, kind: .film, phase: .empty, backend: backend)
        case .failed: return HomeMatchModel(title: "Night Shift", year: 2021, kind: .series, phase: .failed, failedServices: [.tmdb, .tvmaze], backend: backend)
        default: return HomeMatchModel(title: "Night Shift", year: 2021, kind: .series, phase: phase, backend: backend)
        }
    }
}

/// What the tile menu holds for five kinds of title, drawn as lists in the surface style.
private struct HomeMenuGallery: View {
    private struct Case {
        let name: String
        let title: HomeTitle
        let userPoster: Bool
    }

    private static func title(_ name: String, unfinished: Bool, local: Bool) -> HomeTitle {
        let item = HomeItem(id: 1, url: URL(fileURLWithPath: "/fixture/\(name).mkv"), title: name, season: nil, episode: nil, duration: 5400,
                            resumePosition: unfinished ? 2000 : 0, watched: !unfinished, lastPlayed: Date())
        return HomeTitle(key: name, memberKeys: [name], displayTitle: name, kind: .film, guess: .film, year: 2021, items: [item], resumeItem: item,
                         lastPlayed: Date(), progress: unfinished ? 0.37 : 1, isFinished: !unfinished, isUnfinished: unfinished, remainingSeconds: unfinished ? 3400 : nil,
                         caption: .year(2021), canReveal: local)
    }

    private static let menuCount = 5

    private let cases = [
        Case(name: "Unfinished title on this Mac", title: title("a", unfinished: true, local: true), userPoster: false),
        Case(name: "Finished title on this Mac", title: title("b", unfinished: false, local: true), userPoster: false),
        Case(name: "Title with a poster the user chose", title: title("c", unfinished: false, local: true), userPoster: true),
        Case(name: "Title on a remote drive", title: title("d", unfinished: true, local: false), userPoster: false),
        Case(name: "Title matched by hand", title: { var matched = title("e", unfinished: false, local: true); matched.isUserLocked = true; return matched }(), userPoster: false),
    ]

    /// The width of the stand-in menu: as wide as the longest item and its padding, at least the 150 pt of the Chinese menus.
    static func menuWidth() -> CGFloat {
        let font = FlayerFit.nsFont(.rowLabel)
        let widest = HomeTitleAction.allCases.map { FlayerFit.textWidth($0.title, font: font) }.max() ?? 0
        return max(150, ceil(widest) + FlayerSpace.control * 2 + FlayerSpace.xs * 2 + 2)
    }

    /// How many rows the five menus take in `available` points (each a menu wide, `xl` apart, `xl` of margin each side).
    static func rowCount(available: CGFloat) -> Int {
        let width = menuWidth()
        let usable = available - FlayerSpace.xl * 2
        let perRow = max(Int((usable + FlayerSpace.xl) / (width + FlayerSpace.xl)), 1)
        return (menuCount + perRow - 1) / perRow
    }

    var body: some View {
        let menuWidth = Self.menuWidth()
        FlayerFlowLayout(spacing: FlayerSpace.xl) {
            ForEach(cases, id: \.name) { item in
                VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                    Text(item.name).flayerFont(.eyebrow).foregroundStyle(FlayerPalette.textTertiary).fixedSize(horizontal: false, vertical: true)
                    VStack(alignment: .leading, spacing: 0) {
                        let groups = HomeArt(source: item.userPoster ? .user : nil).menuGroups(for: item.title, canAddToSeries: false)
                        ForEach(Array(groups.enumerated()), id: \.offset) { index, group in
                            if index > 0 { Rectangle().fill(FlayerPalette.hairline).frame(height: 1).padding(.vertical, FlayerSpace.xs) }
                            ForEach(group) { action in
                                Text(action.title).flayerFont(.rowLabel).foregroundStyle(FlayerPalette.textPrimary)
                                    .padding(.horizontal, FlayerSpace.control).frame(height: FlayerMetrics.sidebarRowHeight - FlayerSpace.sm, alignment: .leading)
                            }
                        }
                    }
                    .padding(FlayerSpace.xs)
                    .frame(width: menuWidth, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous).fill(FlayerPalette.raised))
                    .overlay(RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous).strokeBorder(FlayerPalette.hairline))
                    .flayerShadow(.popover)
                }
                .frame(width: menuWidth, alignment: .topLeading)
            }
        }
        .padding(FlayerSpace.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(FlayerPalette.Surface.background)
    }
}

/// Twenty-four fixture titles in a six-column wall, with the generator's posters (and three drawn key-art ones among them).
@MainActor
private struct HomeGeneratedPosterWall: View {
    private struct Tile: Identifiable {
        let id: String
        let title: String
        let caption: String
        let image: NSImage?
    }

    private static func tiles() -> [Tile] {
        let rows = FlayerRenderHomeFixture.many.enumerated().map { index, spec in
            HomeMediaRow(mediaID: Int64(index + 1), url: URL(fileURLWithPath: "/fixture/\(spec.file)"), libraryTitle: (spec.file as NSString).deletingPathExtension,
                         duration: spec.duration, lastPlayed: Date(timeIntervalSince1970: 1_800_000_000 - spec.hoursAgo * 3600), resumePosition: spec.resume,
                         watched: spec.watched, identity: nil)
        }
        let titles = HomeModelBuilder(fileExists: { _ in true }, acceptsRemote: { _ in false }).build(rows: rows).allTitles.prefix(24)
        let keyArt: [Int: FlayerRenderHome.KeyArt] = [2: .tealOrange, 9: .paleCircle, 14: .sunset]
        return titles.enumerated().map { index, title in
            let image = keyArt[index]?.image(title: title.displayTitle) ?? FlayerRenderHome.poster(for: title)
            return Tile(id: title.key, title: title.displayTitle, caption: title.captionText, image: image)
        }
    }

    var body: some View {
        let width: CGFloat = 159
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(width), spacing: FlayerMetrics.homeTileGap, alignment: .top), count: 6), alignment: .leading, spacing: FlayerMetrics.homeTileGap) {
            ForEach(Self.tiles()) { tile in
                FlayerPosterTile(title: tile.title, caption: tile.caption.isEmpty ? nil : tile.caption, image: tile.image, progress: nil, isFinished: false, help: tile.title) {}
            }
        }
        .padding(FlayerMetrics.homeMargin)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(FlayerPalette.Surface.background)
    }
}

/// The stills of the sample library, drawn in code: a passive library has posters only. Every fourth film has none, as in a real one.
@MainActor
final class FlayerRenderStills: RoomPictureProviding {
    let base: any RoomPictureProviding
    private let stills: [String: NSImage]
    /// No film has a picture.
    private let bare: Bool

    private init(base: any RoomPictureProviding, stills: [String: NSImage], bare: Bool) {
        self.base = base
        self.bare = bare
        self.stills = stills
    }

    /// `prepareGround` takes it out again, so that no other picture depends on this one.
    static func install(in session: FlayerSession, whiteHero: Bool, bare: Bool) {
        let stage = session.ui.stage, model = session.home.model.model
        guard let base = stage.provider else { return }
        let drawn: [() -> NSImage?] = [{ FlayerUITestPageSeed.stillImage(.dusk) }, { FlayerUITestPageSeed.stillImage(.daylight) }, { FlayerUITestPageSeed.stillImage(.night) }, { nil }]
        var stills: [String: NSImage] = [:]
        for (index, title) in HomeView.stills(model).enumerated() { stills[title.key] = drawn[index % drawn.count]() }
        if whiteHero, let hero = model.hero { stills[hero.key] = FlayerRenderDetail.white(size: NSSize(width: 1280, height: 720)) }
        stage.provider = FlayerRenderStills(base: base, stills: stills, bare: bare)
    }

    /// As from the stills service: no stand-in.
    private static func picture(_ still: NSImage) -> RoomStagePicture? { RoomStagePicture(still).map { RoomStagePicture($0.image) } }

    func cached(_ subject: RoomSubject) -> RoomStagePicture? {
        if bare { return nil }
        if case .title(let title) = subject.source, let still = stills[title.key] { return Self.picture(still) }
        return base.cached(subject)
    }

    func updates(for subject: RoomSubject) -> AsyncStream<RoomStagePicture?> {
        if bare { return AsyncStream { $0.yield(nil); $0.finish() } }
        guard case .title(let title) = subject.source, let still = stills[title.key] else { return base.updates(for: subject) }
        return AsyncStream { $0.yield(Self.picture(still)); $0.finish() }
    }
}
