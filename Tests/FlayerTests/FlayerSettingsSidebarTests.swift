import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Flayer

@Suite("Settings sidebar and About")
@MainActor
struct FlayerSettingsSidebarTests {
    private let pages = FlayerSettingsPage.all

    @Test func arrowKeysMoveAndStopAtTheEnds() {
        let nav = FlayerSettingsSidebarNavigation.self
        #expect(nav.target(from: pages[3], in: pages, move: .next) == pages[4])
        #expect(nav.target(from: pages[3], in: pages, move: .previous) == pages[2])
        #expect(nav.target(from: pages.first, in: pages, move: .previous) == pages.first)
        #expect(nav.target(from: pages.last, in: pages, move: .next) == pages.last)
        #expect(nav.target(from: pages[5], in: pages, move: .first) == pages.first)
        #expect(nav.target(from: pages[5], in: pages, move: .last) == pages.last)
    }

    @Test func movesWorkOnTheSearchResultsAndHandleAHiddenSelection() {
        let nav = FlayerSettingsSidebarNavigation.self
        let shown = FlayerSettingsPage.matching("字幕")
        #expect(shown.count >= 2 && shown.count < pages.count)
        #expect(nav.target(from: .pane(.general), in: shown, move: .next) == shown.first)
        #expect(nav.target(from: .pane(.general), in: shown, move: .previous) == shown.last)
        #expect(nav.target(from: shown[0], in: shown, move: .next) == shown[1])
        #expect(nav.target(from: nil, in: [], move: .next) == nil)
    }

    @Test func keysMapToMoves() {
        let nav = FlayerSettingsSidebarNavigation.self
        #expect(nav.move(for: .upArrow) == .previous && nav.move(for: .downArrow) == .next)
        #expect(nav.move(for: .home) == .first && nav.move(for: .end) == .last)
        #expect(nav.move(for: .leftArrow) == nil)
    }

    @Test func buttonRolesMapToCapsuleStyles() {
        #expect(SettingsButton.style(role: .destructive, prominent: false) == .destructive)
        #expect(SettingsButton.style(role: nil, prominent: true) == .prominent)
        #expect(SettingsButton.style(role: nil, prominent: false) == .secondary)
    }

    @Test func aboutShowsEverythingTheGPLNoticeNeeds() {
        let texts = FlayerAboutView.requiredTexts().joined(separator: "\n")
        #expect(texts.contains("Copyright © 2026 Flayer contributors"))
        #expect(texts.contains("GNU General Public License, version 3 or later"))
        #expect(texts.contains(FlayerLegalDocuments.repositoryURL.absoluteString))
        FlayerL10n.$override.withValue(.en) {
            #expect(FlayerAboutView.requiredTexts().joined().contains("no warranty"))
        }
        #expect(FlayerAboutView.versionLine(info: ["CFBundleShortVersionString": "1.2.3", "CFBundleVersion": "9"]).hasSuffix("1.2.3 (9)"))
        #expect(FlayerLegalDocuments.licenseURL.absoluteString == "https://github.com/007xf/Flayer/blob/main/LICENSE")
    }
}

@Suite("Settings sidebar scroll into view")
@MainActor
struct FlayerSettingsSidebarScrollTests {
    @Test func theSelectedRowIsTheScrollTargetWheneverTheListHasIt() {
        let all = FlayerSettingsPage.matching("")
        for page in all {
            #expect(FlayerSettingsSidebarNavigation.scrollTarget(selection: page, in: all) == page)
        }
        // show(pane:) on the last row, a search that still lists it, and a search that hides it.
        let last = all.last!
        #expect(FlayerSettingsSidebarNavigation.scrollTarget(selection: last, in: [last]) == last)
        #expect(FlayerSettingsSidebarNavigation.scrollTarget(selection: last, in: Array(all.dropLast())) == nil)
        #expect(FlayerSettingsSidebarNavigation.scrollTarget(selection: last, in: []) == nil)
    }

    @Test func extensionsIsListedAndHasARowToScrollTo() {
        let all = FlayerSettingsPage.matching("")
        #expect(all.contains(.pane(.extensions)))
        #expect(FlayerSettingsSidebarNavigation.scrollTarget(selection: .pane(.extensions), in: all) == .pane(.extensions))
    }

    @Test func sidebarDependsOnlyOnSearchSwitchesAndComputesPagesOncePerBody() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("settings-sidebar-scope")
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        defer { library.close() }
        let controller = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                             playlist: PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json")),
                                             library: library)
        let session = FlayerSession(controller: controller)
        let prefs = FlayerPreferencesStore(fileURL: folder.appendingPathComponent("prefs.json"))
        prefs.attach(to: session)
        let state = FlayerSettingsState(session: session)

        func drain(_ host: NSView) async {
            for _ in 0..<3 {
                host.layoutSubtreeIfNeeded()
                await withCheckedContinuation { cont in DispatchQueue.main.async { cont.resume() } }
            }
            host.layoutSubtreeIfNeeded()
        }

        final class Spy: @unchecked Sendable {
            var count = 0
            var lastScope: FlayerSettingsSearchScope?
        }
        let spy = Spy()
        let sidebar = FlayerSettingsSidebar(state: state) { query, scope in
            spy.count += 1
            spy.lastScope = scope
            return FlayerSettingsPage.matching(query, scope: scope)
        }
        let host = NSHostingView(rootView: sidebar.frame(width: 240, height: 500).flayerTextScaleRoot().flayerHostedRoot())
        host.frame = NSRect(origin: .zero, size: CGSize(width: 240, height: 500))
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        await drain(host)
        let settled = spy.count
        #expect(settled == 1, "initial sidebar body must compute pages exactly once (got \(settled))")
        #expect(spy.lastScope?.vodEnabled == false)

        // Mutating preferences that settings search does not read must not invalidate the sidebar.
        prefs.value.resumePlayback.toggle()
        prefs.value.httpProxy = "http://127.0.0.1:8888"
        prefs.value.subtitleStyle.fontSize = 52
        await drain(host)
        #expect(spy.count == settled, "unrelated preference writes must not re-evaluate FlayerSettingsSidebar.body (got \(spy.count), expected \(settled))")

        // Mutating a switch that settings search reads updates the sidebar once and computes pages once for that body.
        prefs.value.vodEnabled = true
        await drain(host)
        #expect(spy.count == settled + 1, "search-relevant switch change must re-evaluate sidebar body once (got \(spy.count), expected \(settled + 1))")
        #expect(spy.lastScope?.vodEnabled == true)

        // Turning a search query change updates the sidebar and computes pages exactly once for that body.
        state.search = "TVBox"
        await drain(host)
        #expect(spy.count == settled + 2, "search query change must compute pages once per body (got \(spy.count), expected \(settled + 2))")
    }
}
