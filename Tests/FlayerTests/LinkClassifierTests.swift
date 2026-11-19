import Foundation
import Testing
@testable import Flayer

@Suite("Address classification")
struct LinkClassifierTests {
    private func kind(_ text: String) -> LinkKind { LinkClassifier.classify(URL(string: text)!) }

    @Test func theTableOfAddressKinds() {
        let table: [(String, LinkKind)] = [
            // Bilibili
            ("https://live.bilibili.com/1234567", .liveRoom("bilibili")),
            ("https://live.bilibili.com/h5/1234567", .liveRoom("bilibili")),
            ("https://live.bilibili.com/", .webPage("bilibili")),
            ("https://live.bilibili.com/p/eden/area-tags", .webPage("bilibili")),
            ("https://www.bilibili.com/video/BV1Ab4y1c7De", .videoPage("bilibili")),
            ("https://www.bilibili.com/video/BV1Ab4y1c7De/?p=2", .videoPage("bilibili")),
            ("https://www.bilibili.com/video/av170001", .videoPage("bilibili")),
            ("https://m.bilibili.com/video/BV1Ab4y1c7De", .videoPage("bilibili")),
            ("https://www.bilibili.com/s/video/BV1Ab4y1c7De", .videoPage("bilibili")),
            ("https://www.bilibili.com/bangumi/play/ep123456", .videoPage("bilibili")),
            ("https://www.bilibili.com/bangumi/play/ss12345", .videoPage("bilibili")),
            ("https://m.bilibili.com/bangumi/play/ep123456", .videoPage("bilibili")),
            ("https://www.bilibili.com/list/watchlater", .videoPage("bilibili")),
            ("https://www.bilibili.com/list/ml123456", .videoPage("bilibili")),
            ("https://www.bilibili.com/medialist/play/ml123456", .videoPage("bilibili")),
            ("https://b23.tv/Ab12CdE", .shortLink("bilibili")),
            ("https://bili2233.cn/Ab12CdE", .shortLink("bilibili")),
            ("https://b23.tv/", .webPage("bilibili")),
            ("https://space.bilibili.com/123456", .webPage("bilibili")),
            ("https://www.bilibili.com/", .webPage("bilibili")),
            ("https://www.bilibili.com/read/cv123", .webPage("bilibili")),
            // Douyin
            ("https://live.douyin.com/123456789", .liveRoom("douyin")),
            ("https://www.douyin.com/root/live/123456789", .liveRoom("douyin")),
            ("https://www.douyin.com/video/7300000000000000001", .videoPage("douyin")),
            ("https://www.iesdouyin.com/share/video/7300000000000000001/?region=CN&mid=1", .videoPage("douyin")),
            ("https://www.douyin.com/user/MS4wLjABAAAAfixture?modal_id=7300000000000000001", .videoPage("douyin")),
            ("https://www.douyin.com/discover?modal_id=7300000000000000001", .videoPage("douyin")),
            ("https://v.douyin.com/AbCdEfG/", .shortLink("douyin")),
            ("https://www.douyin.com/note/7300000000000000001", .webPage("douyin")),
            ("https://www.douyin.com/user/MS4wLjABAAAAfixture", .webPage("douyin")),
            ("https://www.douyin.com/", .webPage("douyin")),
            // YouTube
            ("https://www.youtube.com/watch?v=dQw4w9WgXcQ", .videoPage("youtube")),
            ("https://m.youtube.com/watch?v=dQw4w9WgXcQ&t=5", .videoPage("youtube")),
            ("https://music.youtube.com/watch?v=dQw4w9WgXcQ", .videoPage("youtube")),
            ("https://www.youtube.com/shorts/dQw4w9WgXcQ", .videoPage("youtube")),
            ("https://youtu.be/dQw4w9WgXcQ?t=42", .videoPage("youtube")),
            ("https://www.youtube.com/embed/dQw4w9WgXcQ", .videoPage("youtube")),
            ("https://www.youtube.com/live/dQw4w9WgXcQ", .liveRoom("youtube")),
            ("https://www.youtube.com/@fixturechannel/live", .liveRoom("youtube")),
            ("https://www.youtube.com/playlist?list=PL0123", .webPage("youtube")),
            ("https://www.youtube.com/watch", .webPage("youtube")),
            ("https://www.youtube.com/", .webPage("youtube")),
            // The other catalogue platforms, as their patterns allow.
            ("https://www.twitch.tv/fixtureroom", .liveRoom("twitch")),
            ("https://www.twitch.tv/videos/123456789", .videoPage("twitch")),
            ("https://clips.twitch.tv/FixtureClipSlug", .videoPage("twitch")),
            ("https://www.twitch.tv/fixtureroom/clip/FixtureClipSlug", .videoPage("twitch")),
            ("https://kick.com/fixtureroom", .liveRoom("kick")),
            ("https://kick.com/video/0123abcd", .videoPage("kick")),
            ("https://www.huya.com/660000", .liveRoom("huya")),
            ("https://www.huya.com/video/play/12345.html", .videoPage("huya")),
            ("https://www.douyu.com/9999", .liveRoom("douyu")),
            ("https://v.douyu.com/show/AbCdEf", .videoPage("douyu")),
            ("https://www.nicovideo.jp/watch/sm9", .videoPage("niconico")),
            ("https://live.nicovideo.jp/watch/lv123", .liveRoom("niconico")),
            ("https://vimeo.com/76979871", .videoPage("vimeo")),
            ("https://www.dailymotion.com/video/x7tgad0", .videoPage("dailymotion")),
            ("https://www.tiktok.com/@fixtureuser/video/7300000000000000001", .videoPage("tiktok")),
            ("https://www.tiktok.com/@fixtureuser/live", .liveRoom("tiktok")),
            ("https://vm.tiktok.com/ZMfixture/", .shortLink("tiktok")),
            ("https://www.acfun.cn/v/ac123456", .videoPage("acfun")),
            ("https://live.acfun.cn/live/123456", .liveRoom("acfun")),
            ("https://v.kuaishou.com/AbCdEf", .shortLink("kuaishou")),
            ("https://www.kuaishou.com/short-video/3xfixture", .videoPage("kuaishou")),
            ("https://live.kuaishou.com/u/fixtureuser", .liveRoom("kuaishou")),
            ("https://x.com/fixtureuser/status/1234567890", .videoPage("x")),
            ("https://x.com/i/broadcasts/1abcDEF", .liveRoom("x")),
            ("https://fb.watch/fixture/", .shortLink("facebook")),
            ("https://chzzk.naver.com/video/123456", .videoPage("chzzk")),
            ("https://chzzk.naver.com/live/abcdef", .liveRoom("chzzk")),
            // Direct media wins over the host.
            ("https://cdn.example.com/live.M3U8?token=x", .directMedia),
            ("https://www.bilibili.com/some/clip.mp4", .directMedia),
            ("https://example.com/a.mkv", .directMedia),
            // Any other site.
            ("https://example.com/watch?v=1", .webPage(nil)),
            // Suffix tricks are not the platform.
            ("https://bilibili.com.evil.example/video/BV1Ab4y1c7De", .webPage(nil)),
            ("https://notbilibili.com/video/BV1Ab4y1c7De", .webPage(nil)),
            ("https://youtu.be.evil.example/abc", .webPage(nil)),
        ]
        for (text, expected) in table {
            #expect(kind(text) == expected, "\(text)")
        }
    }

    @Test func helperAddressesCarryTheSameVideoToTheFormTheHelperTakes() {
        func helper(_ text: String) -> String? { LinkClassifier.helperAddress(for: URL(string: text)!, kind: kind(text))?.absoluteString }
        // Bilibili: a mobile page and the /s/ form become the desktop page; the part stays.
        #expect(helper("https://m.bilibili.com/video/BV1Ab4y1c7De?p=2") == "https://www.bilibili.com/video/BV1Ab4y1c7De?p=2")
        #expect(helper("https://www.bilibili.com/s/video/BV1Ab4y1c7De") == "https://www.bilibili.com/video/BV1Ab4y1c7De")
        #expect(helper("https://m.bilibili.com/bangumi/play/ep123456") == "https://www.bilibili.com/bangumi/play/ep123456")
        #expect(helper("https://www.bilibili.com/video/BV1Ab4y1c7De") == nil)
        // Douyin: the share page and the modal link become the video page with the same id.
        #expect(helper("https://www.iesdouyin.com/share/video/7300000000000000001/?region=CN") == "https://www.douyin.com/video/7300000000000000001")
        #expect(helper("https://www.douyin.com/user/MS4wLjABAAAAfixture?modal_id=7300000000000000001") == "https://www.douyin.com/video/7300000000000000001")
        #expect(helper("https://www.douyin.com/video/7300000000000000001") == nil)
        #expect(helper("https://www.douyin.com/discover?modal_id=notanumber") == nil)
        // Others are left as they are.
        #expect(helper("https://www.youtube.com/watch?v=dQw4w9WgXcQ") == nil)
        #expect(helper("https://live.bilibili.com/1234567") == nil)
    }

    @Test func theOldPolicyAcceptsEveryPageOfAPlatformAndStillRefusesLookalikes() throws {
        for text in ["https://www.bilibili.com/video/BV1Ab4y1c7De", "https://b23.tv/Ab12CdE", "https://m.bilibili.com/video/BV1Ab4y1c7De"] {
            guard case .webpage(_, let platform) = try LiveURLPolicy.classify(text) else { Issue.record("\(text)"); continue }
            #expect(platform == .bilibili)
        }
        guard case .webpage(_, let douyin) = try LiveURLPolicy.classify("https://www.iesdouyin.com/share/video/7300000000000000001/") else { Issue.record("iesdouyin"); return }
        #expect(douyin == .douyin)
        #expect(throws: LiveResolverError.unsupportedPlatform) { try LiveURLPolicy.classify("https://bilibili.com.evil.example/video/BV1Ab4y1c7De") }
    }

    @Test func persistedVideoPagesKeepTheContentAndDropTheTracking() throws {
        func saved(_ text: String) -> String? { MediaPersistence.source(MediaSource(url: URL(string: text)!, kind: .url))?.url.absoluteString }
        #expect(saved("https://www.bilibili.com/video/BV1Ab4y1c7De?p=3&share_source=copy_web&t=20") == "https://www.bilibili.com/video/BV1Ab4y1c7De?p=3")
        #expect(saved("https://www.bilibili.com/video/BV1Ab4y1c7De?vd_source=q") == "https://www.bilibili.com/video/BV1Ab4y1c7De")
        #expect(saved("https://m.bilibili.com/video/BV1Ab4y1c7De?p=2") == "https://www.bilibili.com/video/BV1Ab4y1c7De?p=2")
        #expect(saved("https://www.bilibili.com/bangumi/play/ep123456") == "https://www.bilibili.com/bangumi/play/ep123456")
        #expect(saved("https://www.douyin.com/video/7300000000000000001?previous_page=app") == "https://www.douyin.com/video/7300000000000000001")
        #expect(saved("https://www.douyin.com/user/MS4wLjABAAAAfixture?modal_id=7300000000000000001") == "https://www.douyin.com/video/7300000000000000001")
        #expect(saved("https://www.youtube.com/watch?v=dQw4w9WgXcQ&token=SECRET") == "https://www.youtube.com/watch?v=dQw4w9WgXcQ")
        // A short link persists as before (the open flow resolves it first, so the queue holds the page); an unknown site is not a platform page.
        #expect(saved("https://b23.tv/Ab12CdE?share_source=x") == "https://b23.tv/Ab12CdE")
        #expect(saved("https://example.com/watch?v=1") == nil)
        #expect(MediaPersistence.isVideoPage(URL(string: "https://www.bilibili.com/video/BV1Ab4y1c7De")!))
        #expect(!MediaPersistence.isVideoPage(URL(string: "https://live.bilibili.com/1234567")!))
    }

    @MainActor @Test func aBilibiliVideoIsRememberedInTheHistoryWithItsPart() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-link-history-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        let page = MediaSource(url: URL(string: "https://www.bilibili.com/video/BV1Ab4y1c7De?p=2&vd_source=q")!, kind: .url)
        library.noteOpened(source: page)
        let saved = try #require(MediaPersistence.source(page))
        library.saveResumePosition(url: saved.url, seconds: 123)
        #expect(library.resumePosition(for: saved.url) == 123)
        #expect(library.history.contains { $0.url.absoluteString == "https://www.bilibili.com/video/BV1Ab4y1c7De?p=2" })
        // Part 1 of the same video is another entry.
        #expect(library.resumePosition(for: URL(string: "https://www.bilibili.com/video/BV1Ab4y1c7De")!) == nil)
    }
}
