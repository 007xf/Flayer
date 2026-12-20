import AppKit
import SwiftUI
import Foundation
import Testing
@testable import Flayer

/// Every entry of the player chrome is absent (not disabled) unless its own switch and the master switch above it are on
/// (spec-player 1.8). Each entry is asked through the rule or the session reader its view uses, with the real preferences gate.
@Suite("Player chrome entries exist only while their switches are on", .serialized)
@MainActor struct PlayerChromeGatingTests {
    /// The entries of the table of 1.8 that this group draws, with the switch each one stands behind.
    enum Entry: String, CaseIterable, CustomTestStringConvertible {
        case reasonsItem, skipMenu, midrollItems, coolingMark, speedRows, seriesRateOSD, upgradeNotice, skipBand, adRow, adToast, endedTitle
        var testDescription: String { rawValue }

        var feature: VodFeature {
            switch self {
            case .reasonsItem: return .sourceExplanations
            case .skipMenu, .skipBand: return .skipPoints
            case .midrollItems: return .midrollSkips
            case .coolingMark: return .sourceHealth
            case .speedRows, .seriesRateOSD: return .seriesRate
            case .upgradeNotice: return .subscriptionUpgrades
            case .adRow, .adToast: return .hlsEdits
            case .endedTitle: return .autoNextEpisode
            }
        }
    }

    /// Every switch an entry can depend on (parents included).
    private static let universe: [VodFeature] = [.skipPoints, .midrollSkips, .seriesRate, .hlsEdits, .autoNextEpisode, .sourceExplanations,
                                                 .sourceHealth, .seriesSubscriptions, .subscriptionUpgrades]

    /// A session whose gate is the real one (the preferences), playing 影视 episode 5 of a title that has skip points.
    private func makeFixture() throws -> PlayerChromeFixture {
        let f = try PlayerChromeFixture()
        f.session.vodPlayerFeatureEnabled = nil
        configure(f, on: Set(Self.universe), master: true)
        f.session.model.media = FlayerMediaInfo(title: "t", sourceURL: PlayerChromeFixture.url(), isLive: false, isAudioOnly: false, engine: .mpv, renderer: "fake")
        f.play()
        try f.session.vodPlayback.profiles.setMarkers(VodSkipPoints(introEnd: 90, outroStart: 2600), for: PlayerChromeFixture.titleKey)
        f.session.refreshVodSkipMarkers()
        return f
    }

    private func configure(_ f: PlayerChromeFixture, on: Set<VodFeature>, master: Bool) {
        f.prefs.value.vodEnabled = master
        for feature in Self.universe { f.prefs.value.setVodOptIn(feature, to: on.contains(feature)) }
        f.session.refreshVodSkipMarkers()
    }

    private static let promotion = VodLinePromotion(titleKey: PlayerChromeFixture.titleKey, episode: 5, sourceID: UUID(), lineName: "线路 2", height: 1080) // l10n-ignore

    /// The entry is there, as its view decides it.
    private func isPresent(_ entry: Entry, _ f: PlayerChromeFixture) -> Bool {
        let prefs = f.prefs.value
        switch entry {
        case .reasonsItem:
            return VodLinePlayback.extras(session: f.session, hasTitle: true).showsReasons
        case .skipMenu:
            return VodLinePlayback.extras(session: f.session, hasTitle: true).skip != nil
        case .midrollItems:
            return VodLinePlayback.extras(session: f.session, hasTitle: true).skip?.showsMidroll == true
        case .coolingMark:
            let id = UUID()
            var resting = VodSourceHealth()
            let now = Date()
            for _ in 0..<3 { resting.record(.timeout, at: now) }
            return VodLinePlayback.coolingSources(session: f.session, health: [id: resting], now: now) == [id]
        case .speedRows:
            return f.session.vodRateMemory != nil
        case .seriesRateOSD:
            try? f.session.vodPlayback.profiles.setRate(1.5, for: PlayerChromeFixture.titleKey)
            f.session.ui.osd = nil
            f.play(episode: 5, identity: UInt64.random(in: 1000...UInt64.max))
            return f.session.ui.osd != nil
        case .upgradeNotice:
            f.session.ui.vodPlayback.announcedPromotion = nil
            f.session.ui.dismissActionNotice()
            f.session.announceLinePromotionIfNeeded(Self.promotion)
            return f.session.ui.actionNotice != nil
        case .skipBand:
            guard let markers = f.session.vodSkipBandMarkers else { return false }
            return !ScrubberSkipRanges.spans(markers: markers, sourceDuration: 2760, playerTime: { $0 }).isEmpty
        case .adRow:
            return VodAdStatusRules.row(allowsHLSEdits: prefs.allowsVod(.hlsEdits), status: .skipped(3)) != nil
        case .adToast:
            f.session.ui.osd = nil
            f.session.handleVodPlayerEvent(.editedPlaylist(skippedSegments: 3))
            return f.session.ui.osd != nil
        case .endedTitle:
            f.session.ui.vodPlayback.nextEpisodeNumber = 6
            let title = EndedCardRules.title(left: 5, nextTitle: "x", vodEpisode: f.session.vodEndedNextEpisodeNumber)
            return title == FL("\(5) 秒后播放下一集：第 \(6) 集")
        }
    }

    @Test(arguments: Entry.allCases) func anEntryIsThereWhenItsSwitchAndTheMasterAreOn(_ entry: Entry) throws {
        let f = try makeFixture()
        #expect(isPresent(entry, f), "\(entry.rawValue) with every switch on")
    }

    @Test(arguments: Entry.allCases) func anEntryIsAbsentWhenItsOwnSwitchIsOff(_ entry: Entry) throws {
        let f = try makeFixture()
        configure(f, on: Set(Self.universe).subtracting([entry.feature]), master: true)
        #expect(!isPresent(entry, f), "\(entry.rawValue) with \(entry.feature) off")
    }

    @Test(arguments: Entry.allCases) func anEntryIsAbsentWhenTheMasterSwitchIsOff(_ entry: Entry) throws {
        let f = try makeFixture()
        configure(f, on: Set(Self.universe), master: false)
        #expect(!isPresent(entry, f), "\(entry.rawValue) with the master switch off")
    }

    @Test func everythingOffIsTheOldMenu() throws {
        let f = try makeFixture()
        configure(f, on: [], master: true)
        #expect(VodLinePlayback.extras(session: f.session, hasTitle: true) == VodLineMenuExtras(), "no switch on: nothing beyond the lines")
        #expect(f.session.ui.vodPlayback.markers == nil && f.session.vodRateMemory == nil)
        configure(f, on: Set(Self.universe), master: false)
        #expect(VodLinePlayback.extras(session: f.session, hasTitle: false) == VodLineMenuExtras(), "the master switch off: the same")
    }

    @Test func theParentSwitchOfTheUpgradeNoticeTakesItAway() throws {
        let f = try makeFixture()
        configure(f, on: Set(Self.universe).subtracting([.seriesSubscriptions]), master: true)
        #expect(!isPresent(.upgradeNotice, f), "the subscriptions switch above 线路升级 takes the notice with it")
    }

    @Test func theSkipSwitchOffRemovesTheMidrollItemsWithIt() throws {
        let f = try makeFixture()
        configure(f, on: Set(Self.universe).subtracting([.skipPoints]), master: true)
        #expect(!isPresent(.midrollItems, f), "midroll skips stand behind skip points")
        configure(f, on: Set(Self.universe).subtracting([.midrollSkips]), master: true)
        #expect(isPresent(.skipMenu, f) && !isPresent(.midrollItems, f), "the midroll switch alone takes the two items and nothing else")
    }

    @Test func aMenuEntryDoesNotExistOutsideAVodPlayback() throws {
        let f = try makeFixture()
        f.session.model.media = FlayerMediaInfo(title: "t", sourceURL: URL(string: "file:///tmp/sample.mkv"), isLive: false, isAudioOnly: false, engine: .mpv, renderer: "fake")
        f.session.noteVodPlaybackItem(url: URL(string: "file:///tmp/sample.mkv"), identity: 2, isReady: true)
        #expect(!isPresent(.skipMenu, f) && !isPresent(.speedRows, f) && !isPresent(.skipBand, f))
    }

    @Test func theLinePanelRowsAreAbsentWithoutAStatusOrASwitch() {
        #expect(!VodAdStatusRules.shows(allowsHLSEdits: true, status: nil), "an unknown status draws no row")
        #expect(!VodAdStatusRules.shows(allowsHLSEdits: false, status: .skipped(3)))
        #expect(VodAdStatusRules.shows(allowsHLSEdits: true, status: .notApplied(.ambiguous)))
    }

    @Test func eachAdStatusHasItsSentence() {
        #expect(VodAdStatusRules.text(.skipped(3)) == FL("本集去广告：已跳过 3 个广告片段"))
        #expect(VodAdStatusRules.text(.skipped(0)) == FL("本集去广告：没有找到广告片段"))
        #expect(VodAdStatusRules.text(.notApplied(.unchanged)) == FL("本集去广告：没有找到广告片段"))
        #expect(VodAdStatusRules.text(.notApplied(.ambiguous)) == FL("本集去广告：无法确定哪些是广告，没有跳过"))
        #expect(VodAdStatusRules.text(.notApplied(.unsupported)) == FL("本集去广告：这种片源暂不支持"))
        #expect(VodAdStatusRules.text(.notApplied(.noProgramme)) == FL("本集去广告：没有找到正片，没有改动"))
        #expect(VodAdStatusRules.text(nil) == nil, "an unknown status draws no row")
    }

    @Test func theTitleCapsuleNeverDrawsEmptyGlass() {
        func state(_ title: String? = nil, chapter: String? = nil, live: Bool = false,
                   media: Bool = false, external: Bool = false) -> PlayerTitlePillState {
            PlayerTitlePillState(title: title, chapter: chapter, live: live, hasMedia: media, externalPlayback: external)
        }
        #expect(!state().isPresent)
        #expect(!state("   ", chapter: "\n").isPresent)
        #expect(state("t").isPresent && state(chapter: "1").isPresent)
        #expect(state(live: true).isPresent && state(live: true).canHideBadges)
        for badgeOnly in [state(media: true), state(external: true)] {
            #expect(badgeOnly.isPresent && !badgeOnly.canHideBadges)
        }
    }

    /// The fixtures of the pictures never build the store (and so never start a source test).
    @Test func aFixtureNeverBuildsTheStore() throws {
        let f = try PlayerChromeFixture()
        f.session.vodPendingUndo.isFixture = true
        f.session.model.media = FlayerMediaInfo(title: "t", sourceURL: PlayerChromeFixture.url(), isLive: false, isAudioOnly: false, engine: .mpv, renderer: "fake")
        let a = VodSource(name: "示例源 A", baseURL: URL(string: "https://a.example.invalid")!, enabled: true) // l10n-ignore
        let offer = VodOffer(source: a, vodID: "1", title: "时轨之门", lines: [VodPlayLine(index: 0, name: "线路 1", episodes: [  // l10n-ignore
            VodEpisode(number: 1, label: "1", streamURL: URL(string: "https://v.example.invalid/1.m3u8")!)])], detailLoaded: true)
        let title = VodTitle(id: "m:t", titleKey: "k", title: "时轨之门", offers: [offer])  // l10n-ignore
        f.session.snapshotVodDetail = VodDetailFixture(data: VodDetailData(title: title), poster: nil)
        f.session.ui.vodPlayback.adStatus = .skipped(3)
        let notice = FlayerActionNoticeData(symbol: "sparkles", text: "t", actionTitle: "a") // l10n-ignore
        for view in [AnyView(VodLinePanel(session: f.session)), AnyView(VodAdStatusRow(text: "t")), // l10n-ignore
                     AnyView(FlayerActionNoticeBody(data: notice))] {
            let host = NSHostingView(rootView: view.frame(width: 520, height: 480))
            host.frame = NSRect(x: 0, y: 0, width: 520, height: 480)
            host.layoutSubtreeIfNeeded()
        }
        #expect(!f.session.hasVodLoaded, "a picture never creates the store")
        f.session.snapshotVodDetail = nil
    }

    /// Inspect the actual AppKit scroll view behind the panel, not just the expected model. Keep the host offscreen.
    private func panelDocumentHeight(_ root: NSView, session: FlayerSession, expanded: Bool) throws -> CGFloat {
        let panel = try #require(session.snapshotVodDetail)
        let data = panel.data
        #expect(session.ui.overlay == .vodDetail && panel.reasonsExpanded == expanded)
        #expect(FlayerPreferencesStore.shared.value.allowsVod(.sourceExplanations))
        let reasons = try #require(VodLineReasonRules.model(for: data, episode: session.ui.vodPlayback.episodeNumber))
        #expect(reasons.ranked.count == 1 && reasons.excluded.count == 2)
        #expect(data.thresholds.minimumHeight == 1080)
        let decisions = try #require(data.reasons)
        #expect(Set(decisions.compactMap(\.line)) == Set(data.probes.keys))
        #expect(decisions.first?.line == data.chosen)
        for source in data.title.offers.map(\.source) {
            #expect(data.reasonSourceNames[source.id] == source.name && data.sourceHealth[source.id] != nil)
        }

        let window = NSWindow(contentRect: root.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = root
        defer { window.contentView = nil }
        root.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        func scrollViews(_ view: NSView) -> [NSScrollView] {
            var result = [NSScrollView]()
            if let scroll = view as? NSScrollView { result.append(scroll) }
            for child in view.subviews { result += scrollViews(child) }
            return result
        }
        let scroll = try #require(scrollViews(root).max { $0.contentSize.width < $1.contentSize.width })
        let document = try #require(scroll.documentView)
        let viewport = scroll.convert(scroll.bounds, to: nil)
        #expect(viewport.minY >= FlayerMetrics.transportRowHeight + 2 * FlayerSpace.sm + FlayerSpace.chromeInset)
        #expect(viewport.maxY <= root.bounds.height && viewport.height > 0)
        if expanded { #expect(document.bounds.height > scroll.contentSize.height) }
        let bottom = document.isFlipped ? max(0, document.bounds.height - scroll.contentSize.height) : 0
        scroll.contentView.scroll(to: NSPoint(x: 0, y: bottom))
        scroll.reflectScrolledClipView(scroll.contentView)
        let visible = scroll.documentVisibleRect
        if document.isFlipped {
            #expect(visible.maxY >= document.bounds.maxY - 1)
        } else {
            #expect(visible.minY <= document.bounds.minY + 1)
        }
        return document.bounds.height
    }

    /// The twelve player surfaces switch the 影视 features on to draw their parts: laying them out must not build the store, and the
    /// playback backend must never be asked a question (it would be built for the answer).
    @Test func thePlayerSurfacesBuildNoBackendObject() throws {
        final class Asked: @unchecked Sendable { var count = 0 }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-render-player-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let root = try FlayerUITestEnvironment.prepareRoot(in: work)
        try PlayerChromeFixture.withIsolatedRender(root: root) {
            let preferences = FlayerPreferencesStore(fileURL: FlayerPreferencesStore.fileURL)
            try FlayerPreferencesStore.$scopedStore.withValue(preferences) {
                let fixture = try FlayerRenderFixture(work: work)
                defer { fixture.library.close() }
                let asked = Asked()
                fixture.session.vodPlayerFeatureEnabled = { _ in asked.count += 1; return true }
                let surfaces = FlayerRenderSurfaces.vodPlayer
                #expect(surfaces.count == 12)
                var panelHeights: [String: CGFloat] = [:]
                for surface in surfaces {
                    let env = FlayerRenderEnv(fixture: fixture, options: FlayerRenderOptions(), appearance: .light, frame: nil, size: surface.size)
                    let built = try surface.build(env)
                    built.view.frame = NSRect(origin: .zero, size: built.size ?? surface.size)
                    built.view.layoutSubtreeIfNeeded()
                    switch surface.name {
                    case "player-vod-line-panel", "player-vod-line-panel-reasons":
                        panelHeights[surface.name] = try panelDocumentHeight(built.view, session: fixture.session,
                                                                           expanded: surface.name.hasSuffix("-reasons"))
                    case "player-vod-action-notice-inspector", "player-vod-action-notice-narrow", "player-vod-action-notice-upgrade":
                        let menu = try #require(fixture.session.snapshotVodLineMenu)
                        let notice = try #require(fixture.session.ui.actionNotice)
                        #expect(notice.action == .openLinePanel && notice.text == VodUpgradeNoticeRules.text(menuLabel: menu.label))
                        #expect(menu.label.contains(FL("线路 \(2)")))
                        if surface.name.hasSuffix("-inspector") {
                            let media = try #require(fixture.session.model.media)
                            let playing = try #require(fixture.playlist.currentItem)
                            #expect(playing.displayTitle == media.title && playing.url == media.sourceURL)
                        }
                    default: break
                    }
                    #expect(!fixture.session.hasVodLoaded, "\(surface.name): no 影视 store")
                    #expect(asked.count == 0, "\(surface.name): the playback backend was asked")
                }
                let collapsed = try #require(panelHeights["player-vod-line-panel"])
                let expanded = try #require(panelHeights["player-vod-line-panel-reasons"])
                #expect(expanded > collapsed, "The expanded panel actually adds the reasons to the scroll document.")
            }
        }
    }
}
