import Foundation
import os
import Testing
@testable import Flayer

/// The table in `DownloadedSubtitleContent`, row by row.
struct Osub073Content: CustomTestStringConvertible, Sendable {
    /// What the libmpv loaded by the test does with the file, where that is part of the reason for the verdict.
    enum Player { case plays, refuses }
    let testDescription: String, bytes: Data, accepted: Bool, player: Player?

    init(_ name: String, _ text: String, accepted: Bool, player: Player? = nil) {
        self.init(name, Data(text.utf8), accepted: accepted, player: player)
    }
    init(_ name: String, _ bytes: Data, accepted: Bool, player: Player? = nil) {
        testDescription = name; self.bytes = bytes; self.accepted = accepted; self.player = player
    }

    private static let srt = "1\n00:00:01,000 --> 00:00:03,000\nHello\n\n2\n00:00:04,000 --> 00:00:05,000\nWorld\n"
    private static let ass = """
        [Script Info]
        ScriptType: v4.00+
        [V4+ Styles]
        Format: Name, Fontname, Fontsize
        Style: Default,Arial,20
        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text

        """
    private static let page = "<body><p>Too many requests</p></body></html>"

    static let subtitles: [Self] = [
        .init("SubRip", srt, accepted: true, player: .plays),
        .init("SubRip, CRLF", srt.replacingOccurrences(of: "\n", with: "\r\n"), accepted: true, player: .plays),
        .init("SubRip, byte order mark", Data([0xEF, 0xBB, 0xBF]) + Data(srt.utf8), accepted: true, player: .plays),
        .init("SubRip, UTF-16", Data([0xFF, 0xFE]) + srt.data(using: .utf16LittleEndian)!, accepted: true, player: .plays),
        .init("SubRip, Windows-1251", srt.replacingOccurrences(of: "Hello", with: "Привет, как дела").data(using: .windowsCP1251)!,
              accepted: true, player: .plays),
        .init("SubRip that names other formats", srt.replacingOccurrences(of: "Hello", with: "<sync> <text start=\"1\">\n[Events] [Script Info]"),
              accepted: true, player: .plays),
        .init("SubRip, line breaks converted twice", srt.replacingOccurrences(of: "\n", with: "\r\r\n"), accepted: true, player: .plays),
        .init("SubRip, a blank line after every line", srt.replacingOccurrences(of: "\n", with: "\n\n"), accepted: true, player: .plays),
        .init("SubRip, short and long times", "1\n-0:0:1,0 --> 100:00:03,000\nHello\n", accepted: true, player: .plays),
        .init("SubRip, spaces inside the times", "1\n00: 00: 01, 000 --> 00: 00: 03, 000\nHello\n", accepted: true, player: .plays),
        // The player refuses the next four. They stay cached all the same: the service would send the same bytes again.
        .init("SubRip without numbers", "00:00:01,000 --> 00:00:03,000\nHello\n", accepted: true, player: .refuses),
        .init("SubRip, indented and without fractions", "1\n  00:00:01 --> 00:00:03\nHello\n", accepted: true, player: .refuses),
        .init("ASS after a remark", "; x\n" + ass + "Dialogue: 0,0:00:01.00,0:00:03.00,Default,,0,0,0,,Hello\n", accepted: true, player: .refuses),
        .init("WebVTT without its signature", "00:01.000 --> 00:03.000\nHello\n", accepted: true, player: .refuses),
        .init("WebVTT", "WEBVTT\n\n00:01.000 --> 00:03.000\nHello\n", accepted: true, player: .plays),
        .init("WebVTT header", "WEBVTT\n\n", accepted: true, player: .plays),
        .init("ASS", ass + "Dialogue: 0,0:00:01.00,0:00:03.00,Default,,0,0,0,,Hello\n", accepted: true, player: .plays),
        .init("ASS without a line", ass, accepted: true),
        .init("ASS, remark after its header", ass.replacingOccurrences(of: "[Script Info]", with: "[Script Info] ; x")
                + "Dialogue: 0,0:00:01.00,0:00:03.00,Default,,0,0,0,,Hello\n", accepted: true, player: .plays),
        .init("SubViewer, indented", "[INFORMATION]\n[SUBTITLE]\n  00:00:01.00,00:00:03.00\nHello\n\n", accepted: true, player: .plays),
        .init("SubViewer", "[INFORMATION]\n[TITLE]x\n[SUBTITLE]\n00:00:01.00,00:00:03.00\nHello\n\n", accepted: true, player: .plays),
        .init("WebVTT with a title", "WEBVTT - x\n\n00:01.000 --> 00:03.000\nHello\n", accepted: true, player: .plays),
        .init("SSA, spaces after its header", "[Script Info]  \n; x\n[Events]\nDialogue: Marked=0,0:00:01.00,0:00:03.00,Default,,0,0,0,,Hello\n",
              accepted: true, player: .plays),
        .init("SubViewer 1", "******** START SCRIPT ********\n[00:00:01]\nHello\n[00:00:03]\n\n[00:00:04]\nWorld\n[00:00:06]\n",
              accepted: true, player: .plays),
        .init("SAMI", "<SAMI><BODY><SYNC Start=1000><P Class=ENCC>Hello<SYNC Start=3000><P Class=ENCC>&nbsp;</BODY></SAMI>",
              accepted: true, player: .plays),
        .init("SAMI without a line", "<SAMI><HEAD></HEAD><BODY></BODY></SAMI>", accepted: true),
        .init("TTML", "<?xml version=\"1.0\"?>\n<tt\nxmlns=\"http://www.w3.org/ns/ttml\"><body><div><p begin=\"00:00:01.000\" end=\"00:00:03.000\">Hello</p></div></body></tt>",
              accepted: true),
        .init("TTML with a long head", "<tt><head>" + String(repeating: "<style/>", count: 1_100) + "</head><body><p begin=\"1s\">Hello</p></body></tt>",
              accepted: true),
        .init("TTML, other attributes first", "<tt><body><p xml:id=\"a\"\nBegin='1s'>Hello</p></body></tt>", accepted: true),
        .init("YouTube, format 3", "<timedtext format=\"3\"><body><p t=\"0\" d=\"1000\">Hello</p></body></timedtext>", accepted: true),
        .init("timed text", "<transcript><text start=\"1.0\" dur=\"2.0\">Hello</text></transcript>", accepted: true),
        .init("RealText", "<window type=\"generic\">\n<time begin=\"1\"/>Hello\n<time begin=\"3\"/>World\n</window>\n", accepted: true, player: .plays),
        .init("MicroDVD", "{25}{75}Hello\n{100}{150}World\n{200}{250}x\n", accepted: true, player: .plays),
        .init("MicroDVD, open end", "{25}{}Hello\n{100}{}World\n{200}{}x\n", accepted: true, player: .plays),
        .init("MPL2", "[10][30]Hello\n[40][50]World\n[60][70]x\n", accepted: true, player: .plays),
        .init("MPL2, open end", "[10][]Hello\n[40][]World\n[60][]x\n", accepted: true, player: .plays),
        .init("LRC", "[ti:x]\n[00:01.00]Hello\n[00:04.00]World\n", accepted: true, player: .plays),
        .init("TMPlayer", "00:00:01:Hello\n00:00:04:World\n00:00:08:x\n", accepted: true, player: .plays),
        .init("VPlayer, space", "00:00:01 Hello\n00:00:04 World\n00:00:08 x\n", accepted: true, player: .plays),
        .init("VPlayer, equals sign", "00:00:01=Hello\n00:00:04=World\n00:00:08=x\n", accepted: true, player: .plays),
        .init("VPlayer, short fractions", "0:00:01.5 Hello\n0:00:04.5 World\n0:00:08.5 x\n", accepted: true, player: .plays),
        .init("VPlayer, fractions", "0:00:01.50 Hello\n0:00:04.50 World\n0:00:08.50 x\n", accepted: true, player: .plays),
        .init("Spruce STL", "00:00:01:00 , 00:00:03:00 , Hello\n00:00:04:00 , 00:00:05:00 , World\n", accepted: true),
        .init("SBV", "0:00:01.000,0:00:03.000\nHello\n\n0:00:04.000,0:00:05.000\nWorld\n", accepted: true, player: .plays),
        .init("JACOsub", "# JACOsub\n0:00:01.00 0:00:03.00 D Hello\n0:00:04.00 0:00:05.00 D World\n", accepted: true, player: .plays),
        .init("JACOsub, one line", "# JACOsub\n0:00:01.00 0:00:03.00 D Hello\n", accepted: true, player: .plays),
        .init("JACOsub in frames", "@100 @200 D Hello\n@300 @400 D World\n", accepted: true, player: .plays),
        .init("AQTitle", "-->> 25\nHello\n\n-->> 75\n\n-->> 100\nWorld\n", accepted: true, player: .plays),
        .init("AQTitle, no space", "-->>25\nHello\n\n-->>75\n\n-->>100\nWorld\n", accepted: true, player: .plays),
        .init("MPSub", "FORMAT=TIME\n\n1 2\nHello\n\n1 2\nWorld\n", accepted: true, player: .plays),
        .init("PJS", "10,30,\"Hello\"\n40,50,\"World\"\n60,70,\"x\"\n", accepted: true, player: .plays),
        .init("PJS with spaces", "10, 30, \"Hello\"\n  40, 50, \"World\"\n  60, 70, \"x\"\n", accepted: true, player: .plays),
        .init("VobSub index", "# VobSub index file, v7 (do not modify this line!)\nsize: 720x480\nid: en, index: 0\n", accepted: true),
        .init("VobSub pack", Osub073Payload.vobSub, accepted: true),
        .init("PGS segment", Data([0x50, 0x47, 0, 0, 0, 1, 0, 0, 0, 0, 0x16, 0, 0x13]) + Data(repeating: 1, count: 19), accepted: true)
    ]

    static let answers: [Self] = [
        .init("nothing", Data(), accepted: false),
        .init("line breaks", "\r\n \r\n", accepted: false, player: .refuses),
        .init("byte order mark alone", Data([0xEF, 0xBB, 0xBF]), accepted: false, player: .refuses),
        .init("JSON object", Osub073Payload.json, accepted: false, player: .refuses),
        .init("JSON over several lines", "{\n  \"message\": \"You have downloaded your allowed 5 subtitles\",\n  \"remaining\": -1\n}", accepted: false),
        .init("JSON array", "[1, 2, 3]", accepted: false),
        .init("JSON that quotes a subtitle", "{\"text\": \"1\\n00:00:01,000 --> 00:00:03,000\\nHello\"}", accepted: false),
        .init("JSON that quotes a frame", "[\n\"{25}{75}Hello\",\n\"00:00:01:Hello\",\n\"00:00:04:World\"\n]", accepted: false),
        .init("JSON with a line of another format", "[\n1,2,\"x\"\n]", accepted: false),
        .init("JSON with a line of another format after a word", "[true,\n1,2,\"x\"\n]", accepted: false),
        .init("JSON that breaks off", "{\n\"text\": [\n1,2,\"x\"\n", accepted: false),
        .init("JSON, a thousand levels", String(repeating: "{\"a\":", count: 1_000), accepted: false),
        .init("SubRip after a JSON line", "{\"by\":\"x\"}\n\n" + srt, accepted: false, player: .refuses),
        .init("JSON lines", "{\"a\":1}\n{\"a\":2}\n", accepted: false),
        .init("page", "<!DOCTYPE html><html>" + page, accepted: false, player: .refuses),
        .init("page after a byte order mark", Data([0xEF, 0xBB, 0xBF]) + Data(("<html>" + page).utf8), accepted: false),
        .init("page, attribute on the next line", "<html\nlang=en>" + page, accepted: false),
        .init("page that starts with its head", "<head><title>429</title></head>" + page, accepted: false),
        .init("page that starts with a comment", "<!-- 00:00:01 --><html>" + page, accepted: false),
        .init("page after a line break, with times", "\n<html><pre>\n12:30:45: a\n12:30:46: b\n</pre></html>", accepted: false),
        .init("page with a time in a tag", "<html><ol><p start=\"3\">Too many requests</p></ol></html>", accepted: false, player: .refuses),
        .init("page that names a RealText tag", "<html><pre><window></pre></html>", accepted: false, player: .refuses),
        .init("page with times", "<html><pre>\n12:30:45: server busy\n12:30:46: retry\n</pre></html>", accepted: false, player: .refuses),
        .init("page after a warning", "Warning: db failed in x.php on line 3\n<html><body>\n10:00:00, start\n</body></html>", accepted: false),
        .init("timed text without a time", "<transcript><text>Hello</text></transcript>", accepted: false),
        .init("XML error", "<?xml version=\"1.0\"?><Error><Code>AccessDenied</Code></Error>", accepted: false),
        .init("SubRip after a tag", "<font color=\"#ffff00\">x</font>\n\n" + srt, accepted: false, player: .refuses),
        .init("sentence", "Too many requests", accepted: false, player: .refuses),
        .init("sentence with a time", "12:30:00, the server is down for maintenance\n", accepted: false),
        .init("times inside two lines", "ERROR at 10:00:00 x\nERROR at 10:00:01 y\n", accepted: false),
        .init("a frame number inside a line", "See {1}{2} for details\n", accepted: false),
        .init("sentence about events", "Error 503: see [Events] in the status page.\n", accepted: false, player: .refuses),
        .init("sentence that starts with an ASS header", "[Events] are not available for this account\n", accepted: false, player: .refuses),
        .init("settings in lines", "status=429\nformat=timeout\n", accepted: false, player: .refuses),
        .init("sentence that names a signature", "Cannot convert to WEBVTT\n", accepted: false, player: .refuses),
        .init("sentence that starts with a format", "WebVTT subtitles are unavailable\n", accepted: false, player: .refuses),
        .init("one log line, colon", "12:30:45: server busy\n", accepted: false),
        .init("one log line, space", "10:22:31 ERROR upstream timeout\n", accepted: false),
        .init("one log line, milliseconds", "10:22:31,123 ERROR upstream timeout\n", accepted: false),
        .init("two log lines, millisecond precision", "10:22:31.123 ERROR upstream timeout\n10:22:32.456 ERROR upstream timeout\n", accepted: false),
        .init("one log line, brackets", "[10:22:31] ERROR upstream timeout\n", accepted: false),
        .init("SubRip without text", "1\n00:00:01,000 --> 00:00:03,000\n\n", accepted: false),
        .init("broken SubRip time", "1\n00:00:01,000 --> 00:0", accepted: false),
        .init("ZIP that stores a subtitle", Data([0x50, 0x4B, 3, 4]) + Data(repeating: 0, count: 26) + Data(("a.srt" + srt).utf8), accepted: false,
              player: .refuses),
        .init("RAR that stores a subtitle", Data([0x52, 0x61, 0x72, 0x21, 0x1A, 7, 0]) + Data(("a.srt\n" + srt).utf8), accepted: false, player: .refuses),
        .init("7z that stores a subtitle", Data([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]) + Data(("\n" + srt).utf8), accepted: false, player: .refuses),
        .init("tar that stores a subtitle", Data("a.srt".utf8) + Data(repeating: 0, count: 252) + Data("ustar".utf8) + Data(repeating: 0, count: 250)
                + Data(srt.utf8), accepted: false, player: .refuses),
        .init("gzip", Data([0x1F, 0x8B, 8, 0, 0, 0, 0, 0]) + Data(repeating: 0x5A, count: 50), accepted: false),
        .init("binary", Data((0..<200).map { UInt8(($0 * 73 + 41) % 256) }), accepted: false),
        .init("two letters of a PGS segment", "PG-13 titles are not available here", accepted: false)
    ]

    /// A few hundred kilobytes that open something again and again and never close it. The parsers for playback need more than a minute for each row.
    static let floods: [Self] = [
        .init("timed text", "<transcript>" + String(repeating: "<text a>", count: 80_000), accepted: false),
        .init("TTML", "<tt>" + String(repeating: "<p ", count: 80_000), accepted: false),
        .init("SAMI tags", "x " + String(repeating: "<sync ", count: 80_000), accepted: false),
        .init("SubRip, tags", srt + String(repeating: "a < b ", count: 80_000), accepted: true),
        .init("SubRip, entities", srt + String(repeating: "a&b ", count: 80_000), accepted: true)
    ]
}

@Suite struct OpenSubtitlesAppKey073ContentTests {
    @Test(arguments: Osub073Content.subtitles + Osub073Content.answers)
    func contentDecides(_ row: Osub073Content) async {
        let readOffMain = OSAllocatedUnfairLock(initialState: false)
        let verdict = await DownloadedSubtitleContent.isSubtitle {
            readOffMain.withLock { $0 = !Thread.isMainThread }
            return row.bytes
        }
        #expect(verdict == row.accepted && readOffMain.withLock { $0 })
    }

    @Test(.timeLimit(.minutes(1)), arguments: Osub073Content.floods)
    func aFloodDoesNotStall(_ row: Osub073Content) async {
        #expect(await DownloadedSubtitleContent.isSubtitle { row.bytes } == row.accepted)
    }

    @Test func bytesThatCannotBeReadAreNotASubtitle() async {
        #expect(await DownloadedSubtitleContent.isSubtitle { nil } == false)
    }

    /// The reason for leaving the name out: a row that names the player's answer gets that answer from the libmpv loaded by the test under any name.
    @Test func playerDecidesByContentToo() async throws {
        let folder = try ArtworkTestSupport.scratchFolder("osub-player-content")
        defer { try? FileManager.default.removeItem(at: folder) }
        let media = folder.appendingPathComponent("tone.wav")
        try Data(SurroundFixtures.wav(channels: 1, rate: 16_000, data: [UInt8](repeating: 0, count: 64_000))).write(to: media)
        let player = try MPVBackend(configuration: .init(audioEnabled: false))
        do {
            try await player.load(url: media, autoplay: false)
            try await player.waitUntilReady()
            for (index, row) in (Osub073Content.subtitles + Osub073Content.answers).enumerated() {
                guard let expected = row.player else { continue }
                for name in ["\(index).srt", "\(index).ass", "Movie.2019.\(index).x264"] {
                    let file = folder.appendingPathComponent(name)
                    try row.bytes.write(to: file)
                    var plays = true
                    do { _ = try await player.loadSubtitle(url: file) } catch { plays = false }
                    #expect(plays == (expected == .plays), "\(row.testDescription) as \(name)")
                }
            }
        } catch {
            await player.close()
            throw error
        }
        await player.close()
    }
}

/// The panel's download with real files: what is in the cache before, what the server sends, what the player answers.
@Suite @MainActor struct OpenSubtitlesAppKey073CacheFlowTests {
    typealias Target = OnlineSubtitleState.Target

    @MainActor final class Panel {
        let state = OnlineSubtitleState(defaults: nil), hit: OnlineSubtitleHit, file: URL
        let target = Target(url: Osub073.media, generation: 5, cacheGeneration: nil)
        var answer = Osub073Payload.srt(), failure: (any Error)?
        private(set) var fetches = 0, writes = 0, attached: [URL] = []

        init(format: String, folder: URL) async {
            hit = OnlineSubtitleHit(id: "42", language: "en", fileName: "Movie." + format, release: "", rating: 0, downloads: 0,
                                    format: format, downloadID: "42")
            file = folder.appendingPathComponent(OnlineSubtitleState.cacheFileName(target, hit: hit))
            state.announce = { _ in }
            let hit = hit, target = target
            await state.search(for: target, current: { target }, using: { _, _ in [hit] }).value
        }

        func click(current: (@MainActor () -> Target?)? = nil,
                   inspect: @escaping @MainActor (OnlineSubtitleCacheEntry) async -> Bool = { await $0.contentIsUsable() }) async throws {
            let job = try #require(state.download(hit, current: current ?? { self.target },
                fetchDetails: { _, _ in self.fetches += 1; return .init(data: self.answer) },
                persist: { data, _ in self.writes += 1; try data.write(to: self.file, options: .atomic); return self.file },
                lookup: { _ in self.file }, inspectCache: inspect,
                attach: { url, generation in
                    self.attached.append(url)
                    if let failure = self.failure { throw failure }
                    return generation
                }, didAttach: {}))
            await job.value
        }
        var cached: Data? { try? Data(contentsOf: file) }
    }

    private static let formats = ["srt", "ass", "sub", "sup", "txt", "x264", ""]
    private let refused = FL("下载失败：\(OpenSubtitlesRESTError.invalidResponse.localizedDescription)")

    private func withFolder(_ body: (URL) async throws -> Void) async throws {
        let folder = try ArtworkTestSupport.scratchFolder("osub-cache-flow")
        defer { try? FileManager.default.removeItem(at: folder) }
        try await body(folder)
    }

    @Test(arguments: formats) func aSubtitleIsDownloadedOnceWhateverItsNameSays(_ format: String) async throws {
        try await withFolder { folder in
            let panel = await Panel(format: format, folder: folder)
            for _ in 0..<2 {
                try await panel.click()
                #expect(panel.state.message == FL("已加载 \(panel.hit.fileName)") && panel.cached == panel.answer)
            }
            #expect(panel.fetches == 1 && panel.writes == 1 && panel.attached == [panel.file, panel.file])
        }
    }

    @Test(arguments: formats) func aServerAnswerNeverReachesTheCacheWhateverItsNameSays(_ format: String) async throws {
        try await withFolder { folder in
            let panel = await Panel(format: format, folder: folder)
            for answer in [Osub073Payload.json, Osub073Payload.html, Data("<head></head>".utf8), Data("\n".utf8), Data("Too many requests".utf8)] {
                panel.answer = answer
                try await panel.click()
                #expect(panel.state.message == refused && panel.cached == nil && panel.state.downloading == nil)
            }
            #expect(panel.fetches == 5 && panel.writes == 0 && panel.attached.isEmpty)
            panel.answer = Osub073Payload.srt()
            try await panel.click()
            #expect(panel.cached == panel.answer && panel.attached == [panel.file])
        }
    }

    @Test(arguments: formats) func aBadCachedFileIsReplacedInTheSameClick(_ format: String) async throws {
        try await withFolder { folder in
            for old in [Osub073Payload.json, Osub073Payload.html, Data("\n".utf8)] {
                let panel = await Panel(format: format, folder: folder)
                try old.write(to: panel.file)
                try await panel.click()
                #expect(panel.fetches == 1 && panel.cached == panel.answer && panel.attached == [panel.file])
                try await panel.click()
                #expect(panel.fetches == 1 && panel.attached.count == 2)
            }
        }
    }

    @Test func aBadCachedFileGoesEvenIfTheNewAnswerIsBadToo() async throws {
        try await withFolder { folder in
            let panel = await Panel(format: "x264", folder: folder)
            try Osub073Payload.html.write(to: panel.file)
            panel.answer = Osub073Payload.json
            try await panel.click()
            #expect(panel.fetches == 1 && panel.cached == nil && panel.attached.isEmpty && panel.state.message == refused)
        }
    }

    @Test func aCachedFileThatCannotBeReadIsReplacedByOneDownload() async throws {
        try await withFolder { folder in
            let panel = await Panel(format: "srt", folder: folder)
            try Osub073Payload.srt("old").write(to: panel.file)
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: panel.file.path)
            try #require(panel.cached == nil)
            for _ in 0..<2 { try await panel.click() }
            #expect(panel.fetches == 1 && panel.cached == panel.answer && panel.attached == [panel.file, panel.file])
        }
    }

    @Test func aFileWrittenWhileTheOldOneIsCheckedIsLeftAlone() async throws {
        try await withFolder { folder in
            let panel = await Panel(format: "srt", folder: folder), other = Osub073Payload.json
            try Osub073Payload.srt("old").write(to: panel.file)
            try await panel.click(inspect: { entry in
                let usable = await entry.contentIsUsable()
                #expect(usable)
                do { try other.write(to: panel.file, options: .atomic) } catch { Issue.record(error) }
                return usable
            })
            #expect(panel.cached == other && panel.attached.isEmpty && panel.fetches == 0)
            try await panel.click()
            #expect(panel.cached == panel.answer && panel.attached == [panel.file] && panel.fetches == 1)
        }
    }

    /// The server would send the same bytes again, so a file that the player does not take costs no second download.
    @Test func noFailureOfThePlayerRemovesTheCachedFile() async throws {
        let failures: [any Error] = [
            MPVBackendError.operation("fixture"), MPVBackendError.timedOut, OpenSubtitlesRESTError.invalidResponse,
            FlayerError(category: .fileNotFound, message: FL("外部轨道文件不存在")),
            FlayerError(category: .unsupportedFormat, message: FL("字幕文件过大"))
        ]
        try await withFolder { folder in
            for (index, failure) in failures.enumerated() {
                let panel = await Panel(format: "f\(index)", folder: folder)
                panel.failure = failure
                for _ in 0..<2 {
                    try await panel.click()
                    #expect(panel.cached == panel.answer && panel.state.message == FL("下载失败：\(OnlineSubtitleRules.failureReason(failure))"))
                }
                #expect(panel.fetches == 1 && panel.attached == [panel.file, panel.file])
            }
        }
    }

    @Test func playingAnotherItemWhileTheDownloadIsCheckedWritesNothing() async throws {
        try await withFolder { folder in
            let panel = await Panel(format: "srt", folder: folder)
            let other = Target(url: Osub073.media, generation: 6, cacheGeneration: nil)
            var asked = 0
            try await panel.click(current: {
                // Asked once when the answer arrives; the next time the check of its content is over.
                if panel.fetches > 0 { asked += 1 }
                return asked > 1 ? other : panel.target
            })
            #expect(asked > 1 && panel.fetches == 1 && panel.writes == 0 && panel.cached == nil && panel.attached.isEmpty)
            #expect(panel.state.message == nil && panel.state.downloading == nil)
        }
    }
}
