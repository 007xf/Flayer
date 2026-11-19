import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

/// Round 3 (R30-R36): the second real-screen check. R30 and R32 need a window with a title-bar safe area, which an offscreen
/// snapshot does not have, so they are pinned in the source.
@Suite("Screen round 3", .serialized)
@MainActor struct FlayerScreenRound3Tests {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/Flayer/Flayer")

    private static func source(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    // MARK: R30 / R32 (source pins)

    @Test func theSidebarFillRunsUnderTheTitleBar() throws {
        let text = try Self.source("DesignSystem/FlayerSidebarBackground.swift")
        #expect(text.contains("fill.ignoresSafeArea(.container, edges: .top)"))
        // Both sidebars use that background, and the settings window has a full-size content view with a transparent title bar.
        #expect(try Self.source("Chrome/HomeSidebar.swift").contains(".background(FlayerSidebarBackground())"))
        #expect(try Self.source("Settings/FlayerSettingsWindow.swift").contains(".background(FlayerSidebarBackground())"))
        let window = try Self.source("Settings/FlayerSettingsWindow.swift")
        #expect(window.contains(".fullSizeContentView") && window.contains("titlebarAppearsTransparent = true"))
        // The home sidebar's trailing hairline runs under the title bar as well, so the divider has no gap at the top.
        let sidebar = try Self.source("Chrome/HomeSidebar.swift")
        #expect(sidebar.contains(".frame(width: FlayerMetrics.outlineWidth).ignoresSafeArea(.container, edges: .top)"))
    }

    @Test func theDimCoversTheTitleBarStrip() throws {
        let text = try Self.source("Overlays/FlayerOverlayMetrics.swift")
        let dim = try #require(text.range(of: "struct FlayerOverlayDim"))
        #expect(text[dim.lowerBound...].prefix(900).contains(".ignoresSafeArea(.container, edges: .top)"))
    }

    // MARK: R31

    private struct Rig {
        let root: URL
        let library: MediaLibrary
        let artwork: ArtworkStore
        let store: FlayerPosterStore
    }

    private func rig() throws -> Rig {
        let root = try ArtworkTestSupport.scratchFolder("round3")
        let library = MediaLibrary(databaseURL: root.appendingPathComponent("library.sqlite"))
        let artwork = try #require(library.artworkStore)
        let resolver = ArtworkResolver(store: artwork, producer: ArtworkProducer(providers: [], onlineEnabled: false, sampleFrames: false))
        return Rig(root: root, library: library, artwork: artwork, store: FlayerPosterStore(artworkStore: artwork, resolver: resolver, isPassive: false))
    }

    @Test func aPosterInTheMemoryCacheIsInTheFirstFrameWithoutPlaceholderOrFade() async throws {
        let r = try rig()
        defer { r.library.close(); try? FileManager.default.removeItem(at: r.root) }
        let film = HomeFixtures.title("Quiet Salt (2020).mkv")
        // Not seen yet: the placeholder stands and the picture fades in when it arrives.
        let cold = HomeArt.start(for: film, posters: r.store, pixelWidth: 150)
        #expect(cold.art.image == nil && cold.showsPlaceholder && cold.transitions)
        // A view reads the poster once (it is decoded off the main actor into the cache) and goes away.
        let image = try ArtworkImageNormalizer.normalize(ArtworkTestSupport.png(width: 300, height: 450, seed: 4))
        try r.artwork.setUserImage(image, key: film.key)
        let first = UpdateCollector(r.store, film)
        try #require(await wait { first.updates.count == 1 })
        let shown = first.updates[0].image
        await first.finish()
        // A tile built later (the other home page) has it in its first frame.
        let warm = HomeArt.start(for: film, posters: r.store, pixelWidth: 150)
        #expect(warm.art.image === shown && warm.art.source == .user)
        #expect(!warm.showsPlaceholder && !warm.transitions)
        // Another width is another decode: not in memory, so placeholder.
        #expect(HomeArt.start(for: film, posters: r.store, pixelWidth: 99).showsPlaceholder)
        // Another title is not affected.
        #expect(HomeArt.start(for: HomeFixtures.title("Other Film.mkv"), posters: r.store, pixelWidth: 150).showsPlaceholder)
        // An invalidated title is read again: it starts with the placeholder.
        r.store.invalidate(key: film.key)
        #expect(HomeArt.start(for: film, posters: r.store, pixelWidth: 150).showsPlaceholder)
    }

    @Test func aSeededPosterIsInTheFirstFrame() {
        let store = FlayerPosterStore(artworkStore: nil, resolver: nil, isPassive: true)
        let film = HomeFixtures.title("Seeded.mkv")
        let image = NSImage(size: NSSize(width: 10, height: 15))
        store.seed(image, forKey: film.key)
        let start = HomeArt.start(for: film, posters: store, pixelWidth: 150)
        #expect(start.art.image === image && !start.showsPlaceholder && !start.transitions)
    }

    @Test func aHeroWhoseArtIsInMemoryIsNotClearedFirst() async {
        let film = HomeFixtures.title("Hero.mkv")
        let cachedArt = HomeArt(image: NSImage(size: NSSize(width: 10, height: 15)), backdrop: NSImage(size: NSSize(width: 4, height: 6)), exposure: 0.8, source: .generated)
        let art = FlayerLocal(HomeArt())
        var seenAtStart: HomeArt?
        await HomeHeroArtFollower.follow(hero: film, updates: { _ in seenAtStart = art.value; return AsyncStream { $0.finish() } },
                                         art: art, cached: { _ in cachedArt }, prepare: { _ in nil }, publish: { _ in })
        #expect(seenAtStart?.image === cachedArt.image && seenAtStart?.backdrop === cachedArt.backdrop)
    }

    @Test func aHeroWhosePosterAndGradedCopyAreInMemoryIsInTheFirstFrame() async throws {
        let store = FlayerPosterStore(artworkStore: nil, resolver: nil, isPassive: true)
        let film = HomeFixtures.title("HeroFirst.mkv")
        let image = NSImage(size: NSSize(width: 40, height: 60), flipped: false) { rect in
            NSColor.systemOrange.setFill(); rect.fill(); return true
        }
        // Nothing in memory: no first-frame art.
        #expect(HomeArt.cachedHero(film, posters: store) == nil)
        store.seed(image, forKey: film.key)
        // The poster alone is not enough: the graded copy is needed too, or the follower would still have to clear.
        #expect(HomeArt.cachedHero(film, posters: store) == nil)
        let graded = try #require(await HomeBackdrop.prepareOffMain(image))
        let art = try #require(HomeArt.cachedHero(film, posters: store))
        #expect(art.image === image && art.backdrop === graded.image && art.exposure == graded.gain)
        #expect(HomeArt.cachedHero(nil, posters: store) == nil)
    }

    // MARK: R33

    @Test func theCentrePlayButtonIsOnlyDrawnWithoutAnOverlay() {
        #expect(CenterIndicatorView.drawsPlayButton(overlay: .none))
        for overlay in [FlayerOverlay.palette, .openURL, .live, .translate, .quickSearch(.files), .subtitleBrowser,
                        .sceneBrowser(.chapters), .favorites, .properties(URL(fileURLWithPath: "/x.mkv")), .nasBrowser] {
            #expect(!CenterIndicatorView.drawsPlayButton(overlay: overlay))
        }
    }

    @Test func thePausedStateWithAnOverlayDrawsNothingNotAnErrorCard() throws {
        // The paused case decides on the overlay inside its own branch, so it never falls through to the default branch
        // (which would draw an error card while a stale error is set).
        let text = try Self.source("Chrome/PlayerChromeView.swift")
        #expect(text.contains("case .paused:\n"))
        #expect(!text.contains("case .paused where"))
    }

    // MARK: R34

    @Test func thePaletteCountIsTheResultsWhileTyping() {
        #expect(CommandPaletteView.shownCount(query: "", resultCount: 12, total: 624) == 624)
        #expect(CommandPaletteView.shownCount(query: "   ", resultCount: 12, total: 624) == 624)
        #expect(CommandPaletteView.shownCount(query: "speed", resultCount: 2, total: 624) == 2)
        #expect(CommandPaletteView.shownCount(query: "zzzz", resultCount: 0, total: 624) == 0)
    }

    // MARK: R35

    private func opened(_ run: (@escaping (URL) -> Bool, URL) -> Bool, folder: URL) -> [URL] {
        var handed: [URL] = []
        _ = run({ handed.append($0); return true }, folder)
        return handed
    }

    @Test func aBundledDocumentIsOpenedFromAPrivateCopyThatEachOpenReplaces() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer Documents Test " + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let bundled = try #require(FlayerLegalDocuments.bundledURL(for: .acknowledgements))
        let temp = FileManager.default.temporaryDirectory.standardizedFileURL.path

        let first = opened({ opener, folder in FlayerLegalDocuments.open(.acknowledgements, folder: folder, opener: opener) }, folder: folder)
        let copy = try #require(first.first)
        #expect(first.count == 1)
        #expect(copy.standardizedFileURL.path.hasPrefix(temp) && copy.standardizedFileURL.path.hasPrefix(folder.standardizedFileURL.path))
        #expect(copy != bundled && copy.lastPathComponent == bundled.lastPathComponent)
        #expect(try Data(contentsOf: copy) == Data(contentsOf: bundled))
        let permissions = try FileManager.default.attributesOfItem(atPath: copy.path)[.posixPermissions] as? Int
        #expect(permissions == 0o444, "the copy is read-only")

        // A second call replaces the copy: one file, the same name, the bytes of the bundled document.
        let second = opened({ opener, folder in FlayerLegalDocuments.open(.acknowledgements, folder: folder, opener: opener) }, folder: folder)
        #expect(second.first == copy)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [bundled.lastPathComponent])
        #expect(try Data(contentsOf: copy) == Data(contentsOf: bundled))
    }

    @Test func theLicenceIsOpenedFromAPrivateCopyToo() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer Documents Test " + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let bundled = try #require(FlayerLegalDocuments.bundledLicenseURL())
        let handed = opened({ opener, folder in FlayerLegalDocuments.openLicense(folder: folder, opener: opener) }, folder: folder)
        let copy = try #require(handed.first)
        #expect(copy.deletingLastPathComponent().standardizedFileURL.path == folder.standardizedFileURL.path)
        #expect(try Data(contentsOf: copy) == Data(contentsOf: bundled))
    }

    @Test func aReplacedCopyIsOverwrittenEvenWhenItIsReadOnlyAndEdited() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer Documents Test " + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try #require(FlayerLegalDocuments.bundledLicenseURL())
        let first = try #require(FlayerLegalDocuments.privateCopy(of: source, in: folder))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: first.path)
        try Data("changed".utf8).write(to: first)
        let second = try #require(FlayerLegalDocuments.privateCopy(of: source, in: folder))
        #expect(try Data(contentsOf: second) == Data(contentsOf: source))
    }

    @Test func theDefaultFolderIsInsideTheTemporaryDirectory() {
        #expect(FlayerLegalDocuments.documentsFolder.standardizedFileURL.path.hasPrefix(FileManager.default.temporaryDirectory.standardizedFileURL.path))
        #expect(FlayerLegalDocuments.documentsFolder.lastPathComponent == "Flayer Documents")
    }

    // MARK: R36

    @Test func aPanelHangsFromTheDialogWindowWhetherOrNotItIsKey() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer { window.close() }
        guard window.isVisible else { Issue.record("the window was not visible in this host"); return }
        // Nothing here makes the window key (the application may be in the background): it is the host all the same.
        #expect(FlayerDialog.panelHost(dialogWindow: window) === window)
        #expect(FlayerDialog.panelHost(dialogWindow: nil) == nil)
        window.orderOut(nil)
        #expect(FlayerDialog.panelHost(dialogWindow: window) == nil)
    }

    @Test func aDialogPanelIsTheFrontDialogWindowWhileItIsOnScreenAndNotAfter() async throws {
        _ = NSApplication.shared
        #expect(FlayerDialog.frontDialogWindow == nil)
        var panel: NSPanel?
        let task = Task { @MainActor in
            await FlayerDialog.run(window: nil, presented: { panel = $0 }) { finish in
                Button("done") { finish(1 as Int?) }
            }
        }
        try #require(await wait { panel != nil })
        #expect(FlayerDialog.frontDialogWindow === panel)
        panel?.close()
        _ = await task.value
        #expect(FlayerDialog.frontDialogWindow == nil)
    }

    @Test func noCallSiteAsksForTheKeyWindow() throws {
        let host = try Self.source("Dialogs/FlayerDialogHost.swift")
        let forms = try Self.source("Dialogs/FlayerDialogForms.swift")
        #expect(!host.contains("NSApp.keyWindow") && !forms.contains("NSApp.keyWindow"))
        #expect(host.contains("FlayerDialog.present(panel, from: host.window)") && forms.contains("FlayerDialog.present(panel, from: host.window)"))
        #expect(host.contains("beginSheetModal(for: host)"))
    }
}
