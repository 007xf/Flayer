import Foundation
import Testing
@testable import Flayer

/// Realistic share formats, with invented ids.
@Suite("Address extraction from pasted text")
struct LinkExtractorTests {
    private func address(_ text: String) -> String? { LinkExtractor.extract(from: text).url?.absoluteString }

    @Test func shareSentencesGiveTheirFirstAddress() {
        let table: [(String, String)] = [
            // Bilibili app share: title in 【】, short link at the end.
            ("【【4K】示例视频的标题-哔哩哔哩】 https://b23.tv/Ab12CdE", "https://b23.tv/Ab12CdE"),
            // Bilibili web share with tracking parameters.
            ("【示例视频】 https://www.bilibili.com/video/BV1Ab4y1c7De/?share_source=copy_web&vd_source=0123456789abcdef0123456789abcdef",
             "https://www.bilibili.com/video/BV1Ab4y1c7De/"),
            // Douyin app share: code, words, hashtags, the address, a trailing code.
            ("4.64 复制打开抖音，看看【示例用户的作品】示例标题 #话题 #另一个话题 https://v.douyin.com/AbCdEfG/ aBc:/ 05/12 g@p.Ee",
             "https://v.douyin.com/AbCdEfG/"),
            ("7.12 05/22 Xyz:/ C@a.Bb 示例标题 # 标签  https://v.douyin.com/iAbCdEf/ 复制此链接，打开Dou音搜索，直接观看视频！",
             "https://v.douyin.com/iAbCdEf/"),
            // YouTube mobile share: English words, tracking parameter si, start time t kept.
            ("Watch \"Example title\" on YouTube https://youtu.be/dQw4w9WgXcQ?si=AbCdEf123&t=42", "https://youtu.be/dQw4w9WgXcQ?t=42"),
            // Text after the address without a space.
            ("看看https://www.bilibili.com/video/BV1Ab4y1c7De?p=3&spm_id_from=333.999.0.0很好看", "https://www.bilibili.com/video/BV1Ab4y1c7De?p=3"),
            // Quotes and brackets that were not opened inside the address.
            ("「https://example.com/watch/abc」", "https://example.com/watch/abc"),
            ("(https://example.com/a)", "https://example.com/a"),
            ("[https://example.com/a]", "https://example.com/a"),
            ("<https://example.com/a>", "https://example.com/a"),
            ("\"https://example.com/a\"", "https://example.com/a"),
            ("《https://example.com/a》", "https://example.com/a"),
            ("【https://example.com/a】", "https://example.com/a"),
            // Sentence punctuation after the address.
            ("see https://example.com/page.", "https://example.com/page"),
            ("see https://example.com/page, then", "https://example.com/page"),
            ("really? https://example.com/page!", "https://example.com/page"),
            ("https://example.com/page；", "https://example.com/page"),
            ("https://example.com/page。后面还有字", "https://example.com/page"),
            ("（https://example.com/page）", "https://example.com/page"),
            ("https://example.com/page，很好看", "https://example.com/page"),
            // A bracket opened inside the address stays.
            ("https://en.example.org/wiki/Foo_(bar)", "https://en.example.org/wiki/Foo_(bar)"),
            ("(see https://en.example.org/wiki/Foo_(bar))", "https://en.example.org/wiki/Foo_(bar)"),
            // Several addresses: the first.
            ("https://example.com/first and https://example.com/second", "https://example.com/first"),
            ("http://example.com/a.m3u8", "http://example.com/a.m3u8"),
            ("HTTPS://Example.com/Path", "https://example.com/Path"),
        ]
        for (text, expected) in table {
            #expect(address(text) == expected, "\(text) -> \(String(describing: address(text)))")
        }
    }

    @Test func aKnownPlatformAddressWithoutSchemeGetsHTTPS() {
        let table: [(String, String)] = [
            ("www.bilibili.com/video/BV1Ab4y1c7De?p=2", "https://www.bilibili.com/video/BV1Ab4y1c7De?p=2"),
            ("b23.tv/Ab12CdE", "https://b23.tv/Ab12CdE"),
            ("复制链接 v.douyin.com/AbCdEfG/ 打开", "https://v.douyin.com/AbCdEfG/"),
            ("youtu.be/dQw4w9WgXcQ", "https://youtu.be/dQw4w9WgXcQ"),
            ("m.bilibili.com/video/BV1Ab4y1c7De", "https://m.bilibili.com/video/BV1Ab4y1c7De"),
        ]
        for (text, expected) in table { #expect(address(text) == expected, "\(text)") }
        // An unknown site without a scheme is not an address in running text.
        #expect(LinkExtractor.extract(from: "example.com/news") == .noAddress)
        #expect(LinkExtractor.extract(from: "go to example.com/news now") == .noAddress)
        // A platform's name inside a word is not its host.
        #expect(LinkExtractor.extract(from: "notbilibili.org/video/x") == .noAddress)
    }

    @Test func trackingParametersAreRemovedForKnownPlatformsOnly() {
        // Bilibili: the keep list survives, the tracking list goes, every utm_ goes.
        #expect(address("https://www.bilibili.com/video/BV1Ab4y1c7De?p=2&t=95&start_progress=1000&bvid=BV1Ab4y1c7De&aid=170001&cid=1234&season_id=1&ep_id=2&vd_source=x&spm_id_from=y&from_spmid=z&from_source=a&share_source=b&share_medium=c&share_plat=d&share_session_id=e&share_tag=f&share_from=g&share_times=1&unique_k=h&bbid=i&ts=1&timestamp=2&buvid=j&mid=3&up_id=4&plat_id=5&is_story_h5=1&launch_id=6&session_id=7&msource=8&si=9&feature=10&pp=11&utm_source=12&UTM_Medium=13")
                == "https://www.bilibili.com/video/BV1Ab4y1c7De?p=2&t=95&start_progress=1000&bvid=BV1Ab4y1c7De&aid=170001&cid=1234&season_id=1&ep_id=2")
        // YouTube.
        #expect(address("https://www.youtube.com/watch?v=dQw4w9WgXcQ&list=PL0123&index=2&t=10s&start=5&feature=shared&pp=abc&si=q&utm_campaign=z")
                == "https://www.youtube.com/watch?v=dQw4w9WgXcQ&list=PL0123&index=2&t=10s&start=5")
        // Other platforms: the tracking list applies, other parameters stay.
        #expect(address("https://www.douyin.com/user/MS4wLjABAAAAfixture?modal_id=7300000000000000001&mid=5&previous_page=app_code_link")
                == "https://www.douyin.com/user/MS4wLjABAAAAfixture?modal_id=7300000000000000001&previous_page=app_code_link")
        // Nothing is left: no dangling question mark.
        #expect(address("https://b23.tv/Ab12CdE?share_source=copy_web") == "https://b23.tv/Ab12CdE")
        // An unknown site keeps its query as it is.
        #expect(address("https://example.com/watch?utm_source=x&spm_id_from=1&vd_source=2&t=3") == "https://example.com/watch?utm_source=x&spm_id_from=1&vd_source=2&t=3")
    }

    @Test func aServerPathWithChineseNameStaysWhenTheAddressIsTheWholeInput() {
        let whole = address("https://nas.example.com/影片/第一集.mkv")
        #expect(whole == "https://nas.example.com/%E5%BD%B1%E7%89%87/%E7%AC%AC%E4%B8%80%E9%9B%86.mkv")
        // Inside a sentence the first CJK character ends the address.
        #expect(address("https://nas.example.com/影片 第一集") == "https://nas.example.com/")
        #expect(address("https://v.douyin.com/AbCdEfG/复制此链接") == "https://v.douyin.com/AbCdEfG/")
    }

    @Test func noAddressWhenThereIsNone() {
        for text in ["", "   ", "没有网址的一段话", "输入 http:// 开头的地址", "https://", "ftp://example.com/a.mp4", "/Volumes/fixture/a.mp4", "just words"] {
            #expect(LinkExtractor.extract(from: text) == .noAddress, "\(text)")
        }
    }

    @Test func theResultStillPassesTheURLPolicy() {
        #expect(LinkExtractor.extract(from: "http://127.0.0.1/a.m3u8") == .rejected(.privateHostNotAllowed))
        #expect(LinkExtractor.extract(from: "see http://192.168.0.5/a and https://example.com/b") == .rejected(.privateHostNotAllowed))
        #expect(LinkExtractor.extract(from: "https://localhost/a") == .rejected(.privateHostNotAllowed))
        #expect(LinkExtractor.extract(from: "https://user:secret@example.com/a") == .rejected(.credentialsNotAllowed))
        // Control characters end the address; what follows is not part of it.
        #expect(address("https://example.com/a\n--exec=evil") == "https://example.com/a")
        #expect(LinkExtractor.extract(from: "https://example.com/a%0d%0aCookie:evil") == .noAddress, "An encoded line break is refused, never passed on")
        for result in [LinkExtractor.extract(from: "【x】 https://www.bilibili.com/video/BV1Ab4y1c7De?p=1&vd_source=q")] {
            if case .address(let url) = result { #expect((try? LiveURLPolicy.validatedURL(url.absoluteString)) == url) } else { Issue.record("no address") }
        }
    }

    @Test func hostileInputIsBoundedInLengthAndTime() {
        let clock = ContinuousClock()
        let inputs: [String] = [
            String(repeating: "http://", count: 400_000),
            String(repeating: "a.", count: 1_000_000),
            "https://example.com/" + String(repeating: "a", count: 3_000_000),
            String(repeating: "(", count: 2_000_000) + "https://example.com/a",
            String(repeating: "b23.tv", count: 300_000),
            String(repeating: "https://example.com/a ", count: 200_000),
        ]
        for input in inputs {
            var result: LinkExtractor.Result = .noAddress
            let elapsed = clock.measure { result = LinkExtractor.extract(from: input) }
            #expect(elapsed < .seconds(3), "took \(elapsed)")
            if case .address(let url) = result { #expect(url.absoluteString.utf8.count <= 16_384) }
        }
        // A very long address is cut, never passed on unbounded.
        if case .address(let url) = LinkExtractor.extract(from: "https://example.com/" + String(repeating: "a", count: 40_000)) {
            #expect(url.absoluteString.utf8.count <= 16_384)
        }
    }

    @Test func textTargetsSeparateAddressesFromPathsAndOtherSchemes() {
        #expect(LinkExtractor.target(of: "【x】 https://example.com/a") == .address(URL(string: "https://example.com/a")!))
        #expect(LinkExtractor.target(of: "/Volumes/fixture/My Movies/a b.mp4") == .other)
        #expect(LinkExtractor.target(of: "~/Movies/a.mp4") == .other)
        #expect(LinkExtractor.target(of: "rtsp://camera.example.com/stream") == .other)
        #expect(LinkExtractor.target(of: "ftp://nas.example.com/a.mkv") == .other)
        #expect(LinkExtractor.target(of: "file:///fixture/a.mp4") == .other)
        #expect(LinkExtractor.target(of: "http://localhost/a") == .refused(.privateHostNotAllowed))
        #expect(LinkExtractor.looksLikeLocation("/a/b") && LinkExtractor.looksLikeLocation("rtsp://x/y") && !LinkExtractor.looksLikeLocation("some words"))
    }
}
