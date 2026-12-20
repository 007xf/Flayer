import Foundation
import Testing
@testable import Flayer

@Suite("VOD play-list parser and HTML stripping")
struct VodPlaylistParserTests {
    @Test func singleEpisodeFilmParsesWithoutGroupOrEpisodeSeparators() {
        let lines = VodPlaylistParser.parse(
            playFrom: "hls_m3u8",
            playURL: "正片$https://cdn.example.invalid/film/index.m3u8"
        )
        #expect(lines.count == 1)
        #expect(lines[0].name == "hls_m3u8")
        #expect(lines[0].episodes.count == 1)
        #expect(lines[0].episodes[0].number == 1)
        #expect(lines[0].episodes[0].label == "正片")
        #expect(lines[0].episodes[0].streamURL.absoluteString == "https://cdn.example.invalid/film/index.m3u8")
    }

    @Test func missingEpisodeNamesSynthesizeLocalizedSequentialLabels() {
        let raw = "https://cdn.example.invalid/1.m3u8#$https://cdn.example.invalid/2.m3u8#https://cdn.example.invalid/3.m3u8$#https://cdn.example.invalid/4.m3u8$hls_m3u8"
        let lines = VodPlaylistParser.parse(playFrom: "hls_m3u8", playURL: raw)
        #expect(lines.count == 1)
        #expect(lines[0].episodes.map(\.number) == [1, 2, 3, 4])
        #expect(lines[0].episodes.map(\.label) == ["第 1 集", "第 2 集", "第 3 集", "第 4 集"])
        #expect(lines[0].episodes.map(\.streamURL.absoluteString) == [
            "https://cdn.example.invalid/1.m3u8",
            "https://cdn.example.invalid/2.m3u8",
            "https://cdn.example.invalid/3.m3u8",
            "https://cdn.example.invalid/4.m3u8",
        ])

        // Under English localization, fallback labels localize via FL("第 \(number) 集").
        FlayerL10n.$override.withValue(.en) {
            let englishLines = VodPlaylistParser.parse(playFrom: "hls_m3u8", playURL: raw)
            #expect(englishLines.first?.episodes.map(\.label) == ["Episode 1", "Episode 2", "Episode 3", "Episode 4"])
        }
    }

    @Test func omittedOrBlankPlayFromStillParsesAllPlayableGroups() {
        let multiGroup = "第01集$https://cdn.example.invalid/a1.m3u8$$$第01集$https://cdn.example.invalid/b1.mp4"
        for blankFrom in [nil, "", "   ", "$$$"] as [String?] {
            let lines = VodPlaylistParser.parse(playFrom: blankFrom, playURL: multiGroup)
            #expect(lines.count == 2, "playFrom=\(String(describing: blankFrom))")
            #expect(lines.map(\.name) == ["#1", "#2"])
            #expect(lines[0].episodes[0].streamURL.absoluteString == "https://cdn.example.invalid/a1.m3u8")
            #expect(lines[1].episodes[0].streamURL.absoluteString == "https://cdn.example.invalid/b1.mp4")

            // Round-trip serialize -> parse preserves the assigned names.
            let serialized = VodPlaylistParser.serialize(lines)
            let reparsed = VodPlaylistParser.parse(playFrom: serialized.playFrom, playURL: serialized.playURL)
            #expect(reparsed == lines)
        }
    }

    @Test func trailingAndEmptySeparatorsAreDropped() {
        let lines = VodPlaylistParser.parse(
            playFrom: "line1$$$line2$$$",
            playURL: "第01集$https://cdn.example.invalid/1.m3u8##第02集$https://cdn.example.invalid/2.m3u8#$$$#第01集$https://cdn.example.invalid/b1.mp4#$$$"
        )
        #expect(lines.count == 2)
        #expect(lines[0].name == "line1" && lines[0].episodes.count == 2)
        #expect(lines[1].name == "line2" && lines[1].episodes.count == 1)
    }

    @Test func countMismatchBetweenPlayFromAndPlayURLKeepsShorter() {
        let moreFrom = VodPlaylistParser.parse(
            playFrom: "line1$$$line2$$$line3",
            playURL: "第01集$https://cdn.example.invalid/1.m3u8$$$第01集$https://cdn.example.invalid/2.m3u8"
        )
        #expect(moreFrom.map(\.name) == ["line1", "line2"])

        let moreURL = VodPlaylistParser.parse(
            playFrom: "line1",
            playURL: "第01集$https://cdn.example.invalid/1.m3u8$$$第01集$https://cdn.example.invalid/2.m3u8"
        )
        #expect(moreURL.map(\.name) == ["line1"])
        #expect(moreURL[0].episodes[0].streamURL.absoluteString == "https://cdn.example.invalid/1.m3u8")
    }

    @Test func dollarSignsInsideURLArePreservedWhileThreePartFlagsAreStripped() {
        let lines = VodPlaylistParser.parse(
            playFrom: "hls_m3u8$$$directmp4",
            playURL: [
                [
                    "第01集$https://cdn.example.invalid/a$b/ep1.m3u8",
                    "第02集$https://cdn.example.invalid/play.m3u8?sig=foo$bar&k=1",
                    "第03集$https://cdn.example.invalid/ep3.m3u8$hls_m3u8",
                    "第04集$https://cdn.example.invalid/ep4.m3u8?k=1$hls_m3u8",
                    "https://cdn.example.invalid/bare$path/ep5.m3u8",
                ].joined(separator: "#"),
                [
                    "第01集$https://cdn.example.invalid/ep1.mp4$mp4flag",
                    "第02集$https://cdn.example.invalid/file$2.mp4",
                ].joined(separator: "#"),
            ].joined(separator: "$$$")
        )
        #expect(lines.count == 2)
        #expect(lines[0].episodes.map(\.streamURL.absoluteString) == [
            "https://cdn.example.invalid/a$b/ep1.m3u8",
            "https://cdn.example.invalid/play.m3u8?sig=foo$bar&k=1",
            "https://cdn.example.invalid/ep3.m3u8",
            "https://cdn.example.invalid/ep4.m3u8?k=1",
            "https://cdn.example.invalid/bare$path/ep5.m3u8",
        ])
        #expect(lines[1].episodes.map(\.streamURL.absoluteString) == [
            "https://cdn.example.invalid/ep1.mp4",
            "https://cdn.example.invalid/file$2.mp4",
        ])
    }

    @Test func lineBreaksCountAsEpisodeSeparators() {
        let lines = VodPlaylistParser.parse(
            playFrom: "line1",
            playURL: "第01集$https://cdn.example.invalid/1.m3u8\r\n第02集$https://cdn.example.invalid/2.m3u8\n\n第03集$https://cdn.example.invalid/3.m3u8\r第04集$https://cdn.example.invalid/4.m3u8"
        )
        #expect(lines.count == 1)
        #expect(lines[0].episodes.map(\.number) == [1, 2, 3, 4])
        #expect(lines[0].episodes.map(\.label) == ["第01集", "第02集", "第03集", "第04集"])
    }

    @Test func webPlayerPagesNonHttpSchemesAndMalformedURLsAreDropped() {
        let lines = VodPlaylistParser.parse(
            playFrom: "webplayer$$$hls_m3u8$$$direct",
            playURL: [
                "第01集$https://share.example.invalid/play/123.html#第02集$https://share.example.invalid/embed.php?id=2#第03集$qvod://12345|abc|movie.rmvb",
                [
                    "网页$https://share.example.invalid/view.html",
                    "第01集$https://cdn.example.invalid/stream/101",
                    "第02集$rtmp://live.example.invalid/app/1",
                    "坏端口$https://cdn.example.invalid:99999/ep.m3u8",
                    "含控制符$https://cdn.example.invalid/ep.m3u8\u{0000}",
                    "含空格$https://cdn.example.invalid/ep.m3u8 extra",
                    "含凭据$https://user:pass@cdn.example.invalid/ep.m3u8",
                ].joined(separator: "#"),
                "MP4$https://cdn.example.invalid/a.mp4#MKV$https://cdn.example.invalid/b.mkv#FLV$https://cdn.example.invalid/c.flv#TS$https://cdn.example.invalid/d.ts#NoExt$https://share.example.invalid/watch/9#JS$javascript:void(0)",
            ].joined(separator: "$$$")
        )
        // `webplayer` had no directly playable episodes and is dropped.
        #expect(lines.map(\.name) == ["hls_m3u8", "direct"])
        // `hls_m3u8` drops `.html`, `rtmp://`, invalid port, NUL, spaces, and userinfo; keeps clean extensionless http URL.
        #expect(lines[0].episodes.map(\.streamURL.absoluteString) == ["https://cdn.example.invalid/stream/101"])
        // `direct` keeps mp4, mkv, flv, ts and drops extensionless page URL and javascript:.
        #expect(lines[1].episodes.map(\.streamURL.absoluteString) == [
            "https://cdn.example.invalid/a.mp4",
            "https://cdn.example.invalid/b.mkv",
            "https://cdn.example.invalid/c.flv",
            "https://cdn.example.invalid/d.ts",
        ])
    }

    @Test func additionalMediaFormatsAndExplicitHLSHintsExcludeWebAndImageDisguises() throws {
        let host = "https://media.example.invalid"
        let accepted = ["/media.m3u", "/movie.mov", "/movie.WEBM", "/movie.m4v",
                        "/hls/stream", "/stream?format=m3u8", "/stream?type=HLS"]
        let rejected = ["/watch", "/not-hls/123", "/watch?ad=hls", "/play?url=/file.m3u8",
                        "/cover.jpg?format=hls", "/embed.php?format=hls", "/file%5cname.m3u8",
                        "/play?format=hls" + String(repeating: "&k=v", count: 20)]
        let input = (accepted + rejected).map { host + $0 }.joined(separator: "#")
        let lines = VodPlaylistParser.parse(playFrom: "archive", playURL: input)
        #expect(lines.first?.episodes.map(\.streamURL.absoluteString) == accepted.map { host + $0 })
        let image = try #require(URL(string: host + "/cover.png"))
        #expect(!VodPlaylistParser.isDirectlyPlayable(image, lineName: "hls_m3u8"))
        let login = try #require(URL(string: "https://user@media.example.invalid/hls/stream"))
        #expect(!VodPlaylistParser.isDirectlyPlayable(login))
    }

    @Test func htmlOverviewIsStrippedToPlainText() {
        let raw = "<p>故事发生在<strong>雾港</strong>&nbsp;&amp;&nbsp;星环。</p><br /><p>&#39;第1章&#39; &lt;开始&gt;&#x2014;完。</p>"
        let plain = VodPlaylistParser.stripHTML(raw)
        #expect(plain == "故事发生在雾港 & 星环。\n'第1章' <开始>—完。")

        #expect(VodPlaylistParser.stripHTML(nil) == "")
        #expect(VodPlaylistParser.stripHTML("") == "")
        #expect(VodPlaylistParser.stripHTML("纯文本简介") == "纯文本简介")
        #expect(VodPlaylistParser.stripHTML("<div><p>&ldquo;星环&rdquo;&hellip;&mdash;&ndash;</p>\r\n<p>   </p><div>第二段</div></div>") == "\u{201C}星环\u{2026}\u{2014}\u{2013}\n第二段".replacingOccurrences(of: "\u{201C}星环\u{2026}", with: "\u{201C}星环\u{201D}\u{2026}"))
    }

    @Test func serializeAndParseRoundTripPropertyTest() {
        let seed: UInt64 = ProcessInfo.processInfo.environment["FLAYER_PROP_SEED"].flatMap(UInt64.init) ?? 0x564F_4450_4C59
        var rng = VodTestLCG(seed: seed)
        let lineNames = ["hls_m3u8", "line_m3u8", "direct", "hdline", "线路A", "线路B"]
        let extensions = ["m3u8", "M3U8", "mp4", "mkv", "flv", "ts"]
        let labels = ["第01集", "第02集", "第10集", "HD中字", "正片", "番外", "EP05"]

        var comboCounts = [0, 0, 0, 0] // (hasQuery << 1) | hasPathDollar
        var httpCount = 0
        var httpsCount = 0

        for iteration in 0..<250 {
            let lineCount = 1 + rng.nextInt(upperBound: 4)
            var generated: [VodPlayLine] = []
            for lineIdx in 0..<lineCount {
                let name = lineNames[rng.nextInt(upperBound: lineNames.count)]
                let epCount = 1 + rng.nextInt(upperBound: 8)
                var episodes: [VodEpisode] = []
                for epNum in 1...epCount {
                    let ext = extensions[rng.nextInt(upperBound: extensions.count)]
                    let label = labels[rng.nextInt(upperBound: labels.count)] + "-\(epNum)"
                    let hasQuery = rng.nextBool()
                    let hasPathDollar = rng.nextBool()
                    let useHTTP = rng.nextBool()
                    comboCounts[(hasQuery ? 2 : 0) | (hasPathDollar ? 1 : 0)] += 1
                    if useHTTP { httpCount += 1 } else { httpsCount += 1 }

                    let scheme = useHTTP ? "http" : "https"
                    let pathSeg = hasPathDollar ? "seg$\(epNum)" : "seg\(epNum)"
                    let query = hasQuery ? "?v=\(epNum)&t=a$b" : ""
                    let url = URL(string: "\(scheme)://cdn\(lineIdx).example.invalid/\(pathSeg)/ep\(epNum).\(ext)\(query)")!
                    episodes.append(VodEpisode(number: epNum, label: label, streamURL: url))
                }
                generated.append(VodPlayLine(index: lineIdx, name: name, episodes: episodes))
            }

            let serialized = VodPlaylistParser.serialize(generated)
            let reparsed = VodPlaylistParser.parse(playFrom: serialized.playFrom, playURL: serialized.playURL)
            // The generated names never contain a suffix. A non-unique source name gains
            // exactly its original slot; every other field must still round-trip verbatim.
            let expected = generated.map { line in
                var result = line
                if generated.contains(where: { $0.index != line.index && $0.name == line.name }) {
                    result.name += " #\(line.index + 1)"
                }
                return result
            }
            #expect(reparsed == expected, "seed=\(seed) iter=\(iteration) playFrom=\(serialized.playFrom) playURL=\(serialized.playURL)")
            let again = VodPlaylistParser.serialize(reparsed)
            #expect(VodPlaylistParser.parse(playFrom: again.playFrom, playURL: again.playURL) == reparsed)
        }

        // Guard against PRNG correlation leaving combinations untested.
        #expect(comboCounts.allSatisfy { $0 > 0 }, "seed=\(seed) comboCounts=\(comboCounts)")
        #expect(httpCount > 0 && httpsCount > 0, "seed=\(seed) http=\(httpCount) https=\(httpsCount)")
    }
}
