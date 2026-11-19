import AppKit
import Foundation
import Testing
@testable import Flayer

/// R39: the live browser's 常用 group and the small local store behind it (platform id -> last-opened date, nothing else).
@Suite("Live browser recents", .serialized)
@MainActor struct LiveBrowserRecentsTests {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-recents-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private let allowed: Set<String> = ["bilibili", "huya", "twitch", "youtube", "douyu", "17live"]

    // MARK: Store

    @Test func theStoreKeepsMostRecentFirstAndOnlyAllowedIds() throws {
        let dir = try folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = LivePlatformRecents(url: dir.appendingPathComponent(LivePlatformRecents.fileName))
        #expect(store.ids().isEmpty, "a missing file is empty")
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(store.note(id: "huya", allowed: allowed, at: t))
        #expect(store.note(id: "twitch", allowed: allowed, at: t.addingTimeInterval(10)))
        #expect(store.note(id: "huya", allowed: allowed, at: t.addingTimeInterval(20)))
        #expect(!store.note(id: "evil.example", allowed: allowed), "an id outside the supported list is refused")
        #expect(!store.note(id: "Bilibili", allowed: ["Bilibili"]), "an id the catalogue would not spell is refused")
        #expect(store.ids() == ["huya", "twitch"])
    }

    @Test func theStoreIsBoundedToThirtyTwoIds() throws {
        let dir = try folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = LivePlatformRecents(url: dir.appendingPathComponent(LivePlatformRecents.fileName))
        let many = Set((0..<50).map { "p\($0)" })
        for (index, id) in (0..<50).map({ "p\($0)" }).enumerated() {
            store.note(id: id, allowed: many, at: Date(timeIntervalSince1970: 1_800_000_000 + Double(index)))
        }
        let ids = store.ids()
        #expect(ids.count == LivePlatformRecents.capacity && LivePlatformRecents.capacity == 32)
        #expect(ids.first == "p49" && !ids.contains("p0") && !ids.contains("p17") && ids.contains("p18"))
    }

    @Test func aCorruptOrOversizedFileReadsAsEmptyAndIsReplacedOnTheNextWrite() throws {
        let dir = try folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent(LivePlatformRecents.fileName)
        let store = LivePlatformRecents(url: url)
        for garbage in [Data("not json".utf8), Data("{\"recents\":[{\"id\":1}]}".utf8), Data(repeating: 0x7B, count: 200_000), Data()] {
            try garbage.write(to: url)
            #expect(store.ids().isEmpty)
        }
        try Data("{\"recents\":[{\"id\":\"../x\",\"date\":\"2026-01-01T00:00:00Z\"}]}".utf8).write(to: url)
        #expect(store.ids().isEmpty, "an implausible id in the file is dropped")
        #expect(store.note(id: "huya", allowed: allowed))
        #expect(store.ids() == ["huya"])
    }

    @Test func theFileIsOwnerOnlyAndHoldsOnlyIdsAndDates() throws {
        let dir = try folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent(LivePlatformRecents.fileName)
        let store = LivePlatformRecents(url: url)
        // "Opening" a platform and navigating to a room: the navigation maps the host to an id; nothing of the address reaches the store.
        let room = try #require(URL(string: "https://live.bilibili.com/21452505?session_id=abc&title=secret"))
        let id = try #require(LiveBrowserWindowController.openedPlatformID(for: room, offered: allowed))
        #expect(id == "bilibili")
        store.note(id: id, allowed: allowed)
        store.note(id: "twitch", allowed: allowed)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let text = try #require(String(data: Data(contentsOf: url), encoding: .utf8))
        for forbidden in ["21452505", "secret", "session_id", "http", "live.bilibili.com", "cookie"] { #expect(!text.contains(forbidden), "\(forbidden)") }
        let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let entries = try #require(json["recents"] as? [[String: Any]])
        #expect(Set(entries.flatMap { $0.keys }) == ["id", "date"])
        #expect(Set(entries.compactMap { $0["id"] as? String }).isSubset(of: allowed))
        let formatter = ISO8601DateFormatter()
        #expect(entries.allSatisfy { formatter.date(from: $0["date"] as? String ?? "") != nil })
    }

    @Test func aMainFrameHostMapsToItsPlatformOnlyWhenTheStartPageOffersIt() throws {
        let offered = allowed
        func id(_ text: String) -> String? { URL(string: text).flatMap { LiveBrowserWindowController.openedPlatformID(for: $0, offered: offered) } }
        #expect(id("https://www.huya.com/123") == "huya")
        #expect(id("https://m.twitch.tv/somebody") == "twitch")
        #expect(id("https://example.com/huya.com") == nil)
        #expect(id("https://huya.com.evil.example/") == nil, "a suffix match on a registered domain, never a substring")
        #expect(id("https://kick.com/x") == nil, "a platform the page does not offer")
        #expect(id("file:///Volumes/x/huya.com") == nil)
    }

    // MARK: Clear history paths

    private func library(_ dir: URL) -> MediaLibrary { MediaLibrary(databaseURL: dir.appendingPathComponent("library.sqlite")) }

    @Test func theStoreSitsBesideThePlayHistoryDatabase() throws {
        let dir = try folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let lib = library(dir); defer { lib.close() }
        #expect(lib.liveRecents.url == dir.appendingPathComponent("live-recents.json"))
    }

    @Test func clearHistoryEmptiesTheStore() throws {
        let dir = try folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let lib = library(dir); defer { lib.close() }
        lib.liveRecents.note(id: "huya", allowed: allowed)
        #expect(lib.liveRecents.ids() == ["huya"])
        lib.clearHistory()   // settings › 清除播放历史…, the Recent Files menu's Clear Menu and FlayerHomeService all end here
        #expect(lib.liveRecents.ids().isEmpty && !FileManager.default.fileExists(atPath: lib.liveRecents.url.path))
    }

    @Test func clearingTheUrlHistoryCommandEmptiesTheStore() throws {
        let dir = try folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let lib = library(dir); defer { lib.close() }
        lib.liveRecents.note(id: "twitch", allowed: allowed)
        lib.clearURLHistory()   // the system.clearURLHistory command
        #expect(lib.liveRecents.ids().isEmpty)
    }

    @Test func theSettingsPathClearPlayHistoryEmptiesTheStore() throws {
        let dir = try folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let lib = library(dir)
        let service = FlayerHomeService(library: lib, preferences: FlayerPreferencesStore(fileURL: dir.appendingPathComponent("preferences.json")),
                                        online: nil, isPassive: false, thumbnailCacheClearer: {})
        defer { service.model.reader.close(); lib.close() }
        lib.liveRecents.note(id: "douyu", allowed: allowed)
        service.clearPlayHistory()
        #expect(lib.liveRecents.ids().isEmpty)
    }

    // MARK: The window

    private func browser(persistHistory: Bool, in dir: URL) -> (LiveBrowserWindowController, FlayerSession, MediaLibrary) {
        _ = NSApplication.shared
        let lib = library(dir)
        let c = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: persistHistory),
                                    playlist: PlaylistStore(fileURL: dir.appendingPathComponent("playlist.json")), library: lib)
        let session = FlayerSession(controller: c)
        return (LiveBrowserWindowController.makeForSnapshot(session: session), session, lib)
    }

    @Test func openingAPlatformIsRecordedOnlyWhileHistoryRecordingIsOn() throws {
        let dir = try folder(); defer { try? FileManager.default.removeItem(at: dir) }
        let (on, onSession, onLibrary) = browser(persistHistory: true, in: dir)
        defer { onLibrary.close(); _ = onSession }
        on.recordOpened("huya")
        on.recordOpened("not-a-platform")
        #expect(onLibrary.liveRecents.ids() == ["huya"])
        on.reloadRecents()
        let off = try folder(); defer { try? FileManager.default.removeItem(at: off) }
        let (muted, mutedSession, mutedLibrary) = browser(persistHistory: false, in: off)
        defer { mutedLibrary.close(); _ = mutedSession }
        muted.recordOpened("huya")
        #expect(!FileManager.default.fileExists(atPath: mutedLibrary.liveRecents.url.path), "nothing is written while 记录播放历史与媒体库 is off")
    }

    @Test func theStartPageShowsRecentsFoldedAndNoneMeansTheOldPage() throws {
        let names = FlayerRenderSurfaces.all.map(\.name)
        for name in ["live-browser-start", "live-browser-start-recents", "live-browser-start-recents-expanded"] { #expect(names.contains(name)) }
        #expect(FlayerMetrics.liveRecentTileMinimum == 160 && FlayerMetrics.liveRecentTileHeight == 84 && FlayerMetrics.liveRecentDot == 34)
        #expect(FlayerMetrics.liveDisclosureRowHeight == 34 && FlayerMetrics.liveRecentLimit == 8)
    }

    @Test func theStartPageFoldsOnlyWhileThereAreRecents() {
        typealias L = LiveBrowserStartPage.Layout
        #expect(LiveBrowserStartPage.layout(recentCount: 0, expandedOverride: nil) == L(showsRecents: false, showsDisclosureRow: false, showsAllPlatforms: true))
        #expect(LiveBrowserStartPage.layout(recentCount: 0, expandedOverride: false) == L(showsRecents: false, showsDisclosureRow: false, showsAllPlatforms: true),
                "no recents: always the old page, whatever the window remembered")
        #expect(LiveBrowserStartPage.layout(recentCount: 3, expandedOverride: nil) == L(showsRecents: true, showsDisclosureRow: true, showsAllPlatforms: false))
        #expect(LiveBrowserStartPage.layout(recentCount: 1, expandedOverride: true) == L(showsRecents: true, showsDisclosureRow: true, showsAllPlatforms: true))
        #expect(LiveBrowserStartPage.layout(recentCount: 8, expandedOverride: false).showsAllPlatforms == false)
    }
}
