import AppKit
import Foundation
import Testing
import os
@testable import Flayer

@Suite("Title still sources", .serialized)
struct TitleStillSourcesTests {
    @Test func serverDTOSelectsOnlyTheAnnouncedIndexZeroOrEligibleParent() throws {
        func item(_ type: String, id: String = "item01", extra: [String: Any]) throws -> MediaServerItem {
            let fields: [String: Any] = ["Id": id, "Name": "时轨之门", "Type": type]
            let json = try JSONSerialization.data(withJSONObject: fields.merging(extra) { _, new in new })
            return try JSONDecoder().decode(MediaServerItem.self, from: json)
        }
        let parent: [String: Any] = ["ParentBackdropItemId": "series01", "ParentBackdropImageTags": ["parent01"]]
        let own = try item("Episode", extra: parent.merging(["BackdropImageTags": ["own01", "own02"]]) { _, new in new })
        #expect(own.backdropReference?.itemID == "item01")
        #expect(own.backdropReference?.tag == "own01")
        for type in ["Episode", "Season"] {
            let inherited = try item(type, extra: parent)
            #expect(inherited.backdropReference?.itemID == "series01")
            #expect(inherited.backdropReference?.tag == "parent01")
        }
        #expect(try item("Movie", extra: parent).backdropReference == nil)
        #expect(try item("Movie", extra: ["ImageTags": ["Primary": "tag01"]]).backdropReference == nil)
        #expect(try item("Movie", id: "bad/id", extra: ["BackdropImageTags": ["tag01"]]).backdropReference == nil)
        #expect(try item("Movie", extra: ["BackdropImageTags": ["bad/tag", "not-index-zero"]]).backdropReference == nil)
        #expect(try item("Episode", extra: ["SeriesId": "series01", "ParentBackdropImageTags": ["tag01"]]).backdropReference == nil)
        #expect(try item("Episode", extra: ["ParentBackdropItemId": "../parent", "ParentBackdropImageTags": ["tag01"]]).backdropReference == nil)
    }

    @Test func serverRequestsPreservePostersAndOnlyAskForAdvertisedBackdrop() async throws {
        for kind in [MediaServerKind.jellyfin, .emby] {
            let mock = try MockMediaServer(kind: kind)
            let base = try await mock.start()
            defer { mock.server.stop() }
            let (client, _) = mock.client(base: base)
            let jpg = ArtworkTestSupport.jpeg(width: 96, height: 54)
            let route = "/Items/item01/Images/Backdrop/0"
            mock.configure { $0.files[route] = jpg }
            _ = try await client.items(parentID: "lib01")
            _ = try await client.resumeItems()
            let lists = mock.requests.filter { $0.path.hasSuffix("/Items") || $0.path.hasSuffix("/Resume") }
            #expect(lists.count == 2)
            #expect(lists.allSatisfy { $0.query["enableImageTypes"] == "Primary,Backdrop" && $0.query["imageTypeLimit"] == "1" && $0.query["fields"] == "Genres" })
            let bytes = try await client.image(itemID: "item01", tag: "own01", width: 9_999, kind: .backdrop)
            #expect(bytes == jpg)
            let request = try #require(mock.requests.last)
            #expect(request.path == route)
            #expect(request.query["maxWidth"] == "2400" && request.query["quality"] == "85" && request.query["tag"] == "own01")
            #expect(mock.isAuthorized(request))
            let poster = try await client.image(itemID: "item01", tag: "poster01")
            #expect(poster == mock.settings.image)
            let primary = try #require(mock.requests.last)
            #expect(primary.path == "/Items/item01/Images/Primary")
            #expect(primary.query["maxWidth"] == "320" && primary.query["quality"] == "85" && primary.query["tag"] == "poster01")
            #expect(mock.isAuthorized(primary))
            let before = mock.requests.count
            for tag in [nil, "", "bad/tag"] as [String?] {
                await #expect(throws: FlayerError.self) { _ = try await client.image(itemID: "item01", tag: tag, kind: .backdrop) }
            }
            #expect(mock.requests.count == before)
            mock.expectNoSecretInURLs()
        }
    }

    @Test func serverTransportKeepsSeparateFourAndEightMiBResponseLimits() async throws {
        let mock = try MockMediaServer(kind: .jellyfin)
        let base = try await mock.start()
        defer { mock.server.stop() }
        let (client, _) = mock.client(base: base)
        let route = "/Items/item01/Images/Backdrop/0", mib = 1024 * 1024
        // These are transport bytes, not image-decoder fixtures. Real responses cross each cap by one.
        let mid = Data(repeating: 0x65, count: 4 * mib + 1)
        mock.configure { $0.files[route] = mid; $0.image = mid }
        let allowed = try await client.image(itemID: "item01", tag: "ok01", kind: .backdrop)
        #expect(allowed.count == mid.count)
        func expectCap(_ kind: MediaServerImageKind) async throws {
            do {
                _ = try await client.image(itemID: "item01", tag: "ok01", kind: kind)
                Issue.record("Response exceeded the selected image's limit")
            } catch let e as FlayerError {
                #expect(e.category == .network)
                #expect(e.message == FL("媒体服务器返回的数据超过允许的大小"))
            }
        }
        try await expectCap(.primary)
        mock.configure { $0.files[route] = Data(repeating: 0x65, count: 8 * mib + 1) }
        try await expectCap(.backdrop)
    }

    @Test func onlyTMDBChartRowsRetainValidatedBackdropPaths() throws {
        for kind in [VodChartKind.movies, .tvSeries, .variety] {
            let titleKey = kind == .movies ? "title" : "name"
            let rows: [[String: Any]] = [
                ["id": 1, titleKey: "时轨之门", "backdrop_path": "/bg-01.jpg", "poster_path": "/poster.jpg"],
                ["id": 2, titleKey: "晴空物语", "backdrop_path": "/../x.jpg"],
                ["id": 3, titleKey: "雾港的回声", "backdrop_path": "//external.invalid/x.jpg"],
                ["id": 4, titleKey: "星环战记"]]
            let parsed = try VodBangumiCharts.parse(JSONSerialization.data(withJSONObject: ["results": rows]), kind: kind)
            #expect(parsed.map(\.backdropPath) == ["/bg-01.jpg", nil, nil, nil])
            #expect(parsed.first?.posterURL?.path.hasSuffix("/w500/poster.jpg") == true)
        }
        let bgm: [[String: Any]] = [["id": 5, "type": 2, "name_cn": "星环战记", "backdrop_path": "/ignored.jpg"]]
        let popular = try VodBangumiCharts.parse(JSONSerialization.data(withJSONObject: ["data": bgm]), kind: .popular)
        #expect(popular.count == 1 && popular.first?.backdropPath == nil)
        let calendar = try VodBangumiCharts.parse(JSONSerialization.data(withJSONObject: [["weekday": ["id": 2], "items": bgm]]), kind: .calendar)
        #expect(calendar.count == 1 && calendar.first?.backdropPath == nil)
    }

    @MainActor @Test func onlyLocalFramesUseNewWidthWithoutWritingToTheRowCache() async throws {
        let root = try ArtworkTestSupport.scratchFolder("title-still-width")
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("rows", isDirectory: true)
        let url = root.appendingPathComponent("时轨之门.mov")
        try Data([0]).write(to: url)
        let widths = OSAllocatedUnfairLock(initialState: [Int]())
        let jpg = ArtworkTestSupport.jpeg(width: 96, height: 54)
        let cache = FlayerThumbnailCache(directory: dir, extractFrame: { _, _, width in
            widths.withLock { $0.append(width) }
            guard let image = NSImage(data: jpg) else { return nil }
            return .init(image: image, jpeg: jpg)
        })
        for width in [4_096, 640, nil, 0] as [Int?] {
            let frame = await cache.stillFrame(for: url, videoWidth: width)
            #expect(frame != nil && frame?.file == nil)
        }
        let remote = URL(string: "https://source.invalid/item.mov")!
        #expect(await cache.stillFrame(for: remote, videoWidth: 640) == nil)
        #expect(widths.withLock { $0 } == [1_920, 640, 1_280, 1_280])
        #expect(!FileManager.default.fileExists(atPath: dir.path))
        let row = await cache.image(for: url, width: 780)
        #expect(row != nil)
        #expect(widths.withLock { $0.last } == 780)
    }

    @MainActor @Test func localStillTimeFollowsAKnownDuration() async throws {
        let root = try ArtworkTestSupport.scratchFolder("title-still-time")
        defer { try? FileManager.default.removeItem(at: root) }
        let video = root.appendingPathComponent("时轨之门.mov")
        try Data([0]).write(to: video)
        let times = OSAllocatedUnfairLock(initialState: [Double]())
        let cache = FlayerThumbnailCache(directory: root.appendingPathComponent("rows"), persistsThumbnails: { false },
                                        extractFrame: { _, time, _ in
            times.withLock { $0.append(time) }
            return nil
        })
        for duration in [nil, 0, 30, 90, 7200] as [Double?] {
            _ = await cache.stillFrameResult(for: video, videoWidth: nil, duration: duration)
        }
        #expect(times.withLock { $0 } == [60, 60, 10, 30, 60])
    }

    @MainActor @Test(.enabled(if: ArtworkTestSupport.ffmpeg != nil)) func actualSmallVideoIsNotEnlargedWhenItsWidthIsUnknown() async throws {
        let root = try ArtworkTestSupport.scratchFolder("title-still-native-size")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("晴空物语.mp4")
        try await ArtworkTestSupport.makeVideo(at: file, seconds: 1, size: "96x54", extra: ["-threads", "1"])
        let cache = FlayerThumbnailCache(directory: root.appendingPathComponent("rows"), persistsThumbnails: { false })
        let still = await cache.stillFrame(for: file, videoWidth: nil)
        let rep = try #require(still?.image.representations.first)
        #expect(rep.pixelsWide == 96 && rep.pixelsHigh == 54)
        #expect(still?.file == nil)
    }
}

extension TitleStillSourcesTests {
    @MainActor @Test func passiveLocalStillNeverExtractsAndUnavailableFramesAreNotCertainAbsence() async throws {
        let root = try ArtworkTestSupport.scratchFolder("title-still-passive")
        defer { try? FileManager.default.removeItem(at: root) }
        let video = root.appendingPathComponent("时轨之门.mkv")
        let invocations = OSAllocatedUnfairLock(initialState: 0)
        let cache = FlayerThumbnailCache(directory: root.appendingPathComponent("rows"), persistsThumbnails: { false },
                                        extractFrame: { _, _, _ in
            invocations.withLock { $0 += 1 }
            return nil // The extraction's actual optional result on an unreadable/undecodable frame.
        })
        try Data([1]).write(to: video)
        if case .absent = await cache.stillFrameResult(for: video, videoWidth: nil, isPassive: true) {} else {
            Issue.record("Passive session did not stand down")
        }
        #expect(invocations.withLock { $0 } == 0)
        if case .unavailable = await cache.stillFrameResult(for: video, videoWidth: nil) {} else {
            Issue.record("A failed extraction was certified absent")
        }
        #expect(invocations.withLock { $0 } == 1)
        let missing = root.appendingPathComponent("星环战记.mkv")
        if case .unavailable = await cache.stillFrameResult(for: missing, videoWidth: nil) {} else {
            Issue.record("An unreadable video was certified absent")
        }
        #expect(invocations.withLock { $0 } == 1)
        let remote = try #require(URL(string: "https://source.invalid/item.mov"))
        if case .absent = await cache.stillFrameResult(for: remote, videoWidth: nil) {} else {
            Issue.record("Remote item enqueued local extraction")
        }
        #expect(invocations.withLock { $0 } == 1)
    }
}
