import Foundation
import Testing
@testable import Flayer

/// Magnet links, .torrent files and cloud share links: what is recognised and what is left alone. Names and hashes are invented.
@Suite("Hand-off recogniser")
struct HandoffRecogniserTests {
    static let hexHash = "0102030405060708090a0b0c0d0e0f1011121314"
    static let base32Hash = "AEBAGBAFAYDQQCIKBMGA2DQPCAIREEYU"      // the same 20 bytes as `hexHash`
    static let otherHash = "abababababababababababababababababababab"
    static let multihash = "1220" + String(repeating: "5a", count: 32)

    private func magnets(_ text: String, cloud: Bool = false) -> [HandoffMagnet] {
        HandoffRecogniser.recognise(in: text, cloudAvailable: cloud).compactMap { if case .magnet(let m) = $0 { return m }; return nil }
    }

    private func shares(_ text: String, cloud: Bool = true) -> [HandoffShareLink] {
        HandoffRecogniser.recognise(in: text, cloudAvailable: cloud).compactMap { if case .shareLink(let s) = $0 { return s }; return nil }
    }

    // MARK: Magnet links

    struct MagnetCase: Sendable, CustomTestStringConvertible {
        let name: String
        let text: String
        let link: String?
        var testDescription: String { name }
    }

    static let magnetCases: [MagnetCase] = [
        MagnetCase(name: "plain hex", text: "magnet:?xt=urn:btih:\(hexHash)", link: "magnet:?xt=urn:btih:\(hexHash)"),
        MagnetCase(name: "upper-case scheme and hex", text: "MAGNET:?xt=urn:btih:\(hexHash.uppercased())", link: "MAGNET:?xt=urn:btih:\(hexHash.uppercased())"),
        MagnetCase(name: "mixed-case scheme", text: "Magnet:?XT=URN:BTIH:\(hexHash)", link: "Magnet:?XT=URN:BTIH:\(hexHash)"),
        MagnetCase(name: "base32", text: "magnet:?xt=urn:btih:\(base32Hash)", link: "magnet:?xt=urn:btih:\(base32Hash)"),
        MagnetCase(name: "lower-case base32", text: "magnet:?xt=urn:btih:\(base32Hash.lowercased())", link: "magnet:?xt=urn:btih:\(base32Hash.lowercased())"),
        MagnetCase(name: "btmh hex multihash", text: "magnet:?xt=urn:btmh:\(multihash)", link: "magnet:?xt=urn:btmh:\(multihash)"),
        MagnetCase(name: "several xt", text: "magnet:?xt=urn:btih:\(hexHash)&xt=urn:btmh:\(multihash)&dn=a", link: "magnet:?xt=urn:btih:\(hexHash)&xt=urn:btmh:\(multihash)&dn=a"),
        MagnetCase(name: "numbered xt", text: "magnet:?xt.1=urn:btih:\(hexHash)", link: "magnet:?xt.1=urn:btih:\(hexHash)"),
        MagnetCase(name: "xt after other parameters", text: "magnet:?dn=x&tr=udp%3A%2F%2Ftracker.example.invalid%3A80&xt=urn:btih:\(hexHash)",
                   link: "magnet:?dn=x&tr=udp%3A%2F%2Ftracker.example.invalid%3A80&xt=urn:btih:\(hexHash)"),
        MagnetCase(name: "tracker URL left unencoded", text: "magnet:?xt=urn:btih:\(hexHash)&tr=http://tracker.example.invalid/announce",
                   link: "magnet:?xt=urn:btih:\(hexHash)&tr=http://tracker.example.invalid/announce"),
        MagnetCase(name: "in an English sentence", text: "Here it is: magnet:?xt=urn:btih:\(hexHash)&dn=x, enjoy.", link: "magnet:?xt=urn:btih:\(hexHash)&dn=x"),
        MagnetCase(name: "after Chinese text, before Chinese punctuation", text: "资源在这里：magnet:?xt=urn:btih:\(hexHash)&dn=%E6%99%B4%E7%A9%BA。快下载吧！", link: "magnet:?xt=urn:btih:\(hexHash)&dn=%E6%99%B4%E7%A9%BA"),
        MagnetCase(name: "right after Chinese characters", text: "下载magnet:?xt=urn:btih:\(hexHash)（请自行测试）", link: "magnet:?xt=urn:btih:\(hexHash)"),
        MagnetCase(name: "on its own line among others", text: "第一行\nmagnet:?xt=urn:btih:\(hexHash)\n第三行", link: "magnet:?xt=urn:btih:\(hexHash)"),
        MagnetCase(name: "in quotation marks", text: "\"magnet:?xt=urn:btih:\(hexHash)\"", link: "magnet:?xt=urn:btih:\(hexHash)"),
        MagnetCase(name: "in corner brackets", text: "「magnet:?xt=urn:btih:\(hexHash)」", link: "magnet:?xt=urn:btih:\(hexHash)"),
        // Near misses.
        MagnetCase(name: "39 hex digits", text: "magnet:?xt=urn:btih:\(String(hexHash.dropLast()))", link: nil),
        MagnetCase(name: "41 hex digits", text: "magnet:?xt=urn:btih:\(hexHash)0", link: nil),
        MagnetCase(name: "40 characters, one not hex", text: "magnet:?xt=urn:btih:\(String(hexHash.dropLast()))g", link: nil),
        MagnetCase(name: "31 base32 characters", text: "magnet:?xt=urn:btih:\(String(base32Hash.dropLast()))", link: nil),
        MagnetCase(name: "32 characters outside the base32 alphabet", text: "magnet:?xt=urn:btih:" + String(repeating: "1", count: 32), link: nil),
        MagnetCase(name: "no xt", text: "magnet:?dn=\(hexHash)", link: nil),
        MagnetCase(name: "no query", text: "magnet:", link: nil),
        MagnetCase(name: "xt of another urn", text: "magnet:?xt=urn:sha1:\(hexHash)", link: nil),
        MagnetCase(name: "btmh with a short multihash", text: "magnet:?xt=urn:btmh:1220abcd", link: nil),
        MagnetCase(name: "btmh with a different hash function", text: "magnet:?xt=urn:btmh:1320" + String(repeating: "5a", count: 32), link: nil),
        MagnetCase(name: "inside a longer address's query string", text: "https://example.invalid/go?u=magnet:?xt=urn:btih:\(hexHash)", link: nil),
        MagnetCase(name: "inside a path", text: "https://example.invalid/magnet:?xt=urn:btih:\(hexHash)", link: nil),
        MagnetCase(name: "percent-encoded inside a query string", text: "https://example.invalid/go?u=magnet%3A%3Fxt%3Durn%3Abtih%3A\(hexHash)", link: nil),
        MagnetCase(name: "glued to a word", text: "xmagnet:?xt=urn:btih:\(hexHash)", link: nil)
    ]

    @Test(arguments: magnetCases)
    func magnetTable(_ entry: MagnetCase) {
        let found = magnets(entry.text)
        if let link = entry.link {
            #expect(found.count == 1, "\(entry.name): expected one magnet link")
            #expect(found.first?.link == link, "\(entry.name): the link is kept exactly as received")
        } else {
            #expect(found.isEmpty, "\(entry.name): must not be recognised")
        }
    }

    @Test func theLinkIsKeptByteForByteEvenWhenItLooksOdd() {
        let link = "magnet:?xt=urn:btih:\(Self.hexHash)&dn=%E6%99%B4+%20%zz&tr=http://t.example.invalid/a?b=c&x.pe=1.2.3.4:5"
        let found = magnets("看 \(link) 好")
        #expect(found.first?.link == link)
    }

    @Test func anApostropheInsideTheLinkIsKeptButAnApostropheThatOpenedItEndsIt() {
        let link = "magnet:?xt=urn:btih:\(Self.hexHash)&dn=Don't+Stop&tr=udp%3A%2F%2Ftracker.example.invalid%3A80"
        #expect(magnets("看 \(link) 好").first?.link == link)
        let base = "magnet:?xt=urn:btih:\(Self.hexHash)&dn=a"
        #expect(magnets("'\(base)' b").first?.link == base)
    }

    @Test func aClosingBracketBelongsToTheLinkOnlyWhenItsOpeningOneDoes() {
        let withPair = "magnet:?xt=urn:btih:\(Self.hexHash)&dn=Fog(Harbor)"
        #expect(magnets("see \(withPair)").first?.link == withPair)
        #expect(magnets("(see \(withPair))").first?.link == withPair)
        let plain = "magnet:?xt=urn:btih:\(Self.hexHash)&dn=Fog"
        #expect(magnets("(\(plain))").first?.link == plain)
        #expect(magnets("(\(plain)).").first?.link == plain)
    }

    @Test func aLinkMustStartWithTheWholePrefix() {
        #expect(HandoffRecogniser.parseMagnet("magnet:Xxt=urn:btih:\(Self.hexHash)") == nil)
        #expect(HandoffRecogniser.parseMagnet("MAGNET:?xt=urn:btih:\(Self.hexHash)") != nil)
    }

    @Test func aFlayerLinkMustCarryOneLinkAndNothingElse() {
        func flayer(_ value: String) -> URL? {
            var components = URLComponents(string: "flayer://open")
            components?.queryItems = [URLQueryItem(name: "url", value: value)]
            return components?.url
        }
        let inner = "magnet:?xt=urn:btih:\(Self.hexHash)&dn=a"
        #expect(HandoffRecogniser.magnet(inFlayerLink: flayer(inner)!)?.link == inner)
        #expect(HandoffRecogniser.magnet(inFlayerLink: flayer(inner + "\nany text at all")!) == nil)
        #expect(HandoffRecogniser.magnet(inFlayerLink: flayer(inner + " x=1")!) == nil)
        #expect(HandoffRecogniser.magnet(inFlayerLink: flayer("magnet:Xxt=urn:btih:\(Self.hexHash)")!) == nil)
    }

    @Test func hashesAreNormalisedAndDeduplicatedAcrossEncodings() {
        let text = """
        magnet:?xt=urn:btih:\(Self.hexHash.uppercased())&dn=a
        magnet:?xt=urn:btih:\(Self.base32Hash)&dn=b
        magnet:?xt=urn:btih:\(Self.otherHash)
        """
        let found = magnets(text)
        #expect(found.count == 2, "the hex and the base32 spelling of one hash are one item")
        #expect(found.first?.displayName == "a", "the first spelling wins")
        #expect(found.first?.hashes == ["btih:" + Self.hexHash])
        #expect(found.last?.hashes == ["btih:" + Self.otherHash])
    }

    @Test func aHashImmediatelyFollowedByProseStopsBeforeTheFirstNonASCIICharacter() throws {
        let bare = "magnet:?xt=urn:btih:" + Self.hexHash
        #expect(magnets("磁力" + bare + "下载后再打开").map(\.link) == [bare])
        let encoded = bare + "&dn=%E6%99%B4%E7%A9%BA"
        let named = try #require(magnets(encoded + "现在下载").first)
        #expect(named.link == encoded && named.displayName == "晴空")
        let raw = try #require(magnets(bare + "&dn=晴空").first)
        #expect(raw.link == bare + "&dn=" && raw.displayName == nil, "unescaped non-ASCII terminates the URI")
    }

    @Test func severalLinksInOneTextAreAllReturnedInOrder() {
        let text = "甲 magnet:?xt=urn:btih:\(Self.hexHash)&dn=%E6%97%B6%E8%BD%A8%E4%B9%8B%E9%97%A8，乙 magnet:?xt=urn:btih:\(Self.otherHash)&dn=%E6%98%9F%E7%8E%AF%E6%88%98%E8%AE%B0。"
        let found = magnets(text)
        #expect(found.map(\.displayName) == ["时轨之门", "星环战记"])
    }

    @Test func atMostTwentyItemsAreReturned() {
        let text = (0..<30).map { index in "magnet:?xt=urn:btih:" + String(format: "%040x", index + 1) }.joined(separator: " ")
        #expect(magnets(text).count == 20)
    }

    @Test func aLinkOverTheLengthCapIsNotRecognised() {
        let long = "magnet:?xt=urn:btih:\(Self.hexHash)&dn=" + String(repeating: "a", count: HandoffRecogniser.maximumLinkBytes)
        #expect(magnets(long).isEmpty)
        let fits = "magnet:?xt=urn:btih:\(Self.hexHash)&dn=" + String(repeating: "a", count: 1000)
        #expect(magnets(fits).count == 1)
    }

    // MARK: Display name

    @Test func theNameIsPercentDecodedAndCleaned() {
        func name(_ dn: String) -> String? { magnets("magnet:?xt=urn:btih:\(Self.hexHash)&dn=\(dn)").first?.displayName }
        #expect(name("%E6%99%B4%E7%A9%BA%E7%89%A9%E8%AF%AD") == "晴空物语")
        #expect(name("Fog+Harbor%20Echo") == "Fog Harbor Echo", "+ and %20 are spaces")
        #expect(name("a%00b%07c%1Fd") == "abcd", "control characters are removed")
        #expect(name("%E2%80%AEgnp.exe%E2%80%AC") == "gnp.exe", "bidirectional override characters are removed")
        #expect(name("a%E2%80%8Bb%EF%BB%BFc%E2%81%A6d%E2%81%A9") == "abcd", "zero-width and isolate characters are removed")
        #expect(name("%20%20a%20%20%20b%20%20") == "a b", "white space is collapsed and trimmed")
        #expect(name("%00%07") == nil, "nothing left means no name")
        #expect(name("%ZZbad") == "%ZZbad", "an invalid escape keeps the raw text")
        let long = name(String(repeating: "x", count: 500))
        #expect(long?.count == HandoffRecogniser.maximumNameLength, "the name is capped")
        #expect(long?.hasSuffix("…") == true)
    }

    @Test func theFirstNameWinsAndNoNameIsNil() {
        #expect(magnets("magnet:?dn=first&xt=urn:btih:\(Self.hexHash)&dn=second").first?.displayName == "first")
        #expect(magnets("magnet:?xt=urn:btih:\(Self.hexHash)").first?.displayName == nil)
    }

    // MARK: Share links

    struct ShareCase: Sendable, CustomTestStringConvertible {
        let name: String
        let text: String
        let link: String?
        let code: String?
        var testDescription: String { name }
    }

    static let shareCases: [ShareCase] = [
        ShareCase(name: "bare link", text: "https://pan.quark.cn/s/a1b2c3d4e5f6", link: "https://pan.quark.cn/s/a1b2c3d4e5f6", code: nil),
        ShareCase(name: "pwd query item", text: "https://pan.quark.cn/s/a1b2c3d4e5f6?pwd=xY12", link: "https://pan.quark.cn/s/a1b2c3d4e5f6?pwd=xY12", code: "xY12"),
        ShareCase(name: "upper-case scheme and host", text: "HTTPS://PAN.QUARK.CN/s/a1b2c3d4e5f6", link: "HTTPS://PAN.QUARK.CN/s/a1b2c3d4e5f6", code: nil),
        ShareCase(name: "full-width colon, same line", text: "链接：https://pan.quark.cn/s/a1b2c3d4e5f6 提取码：ab12", link: "https://pan.quark.cn/s/a1b2c3d4e5f6", code: "ab12"),
        ShareCase(name: "space, same line", text: "https://pan.quark.cn/s/a1b2c3d4e5f6 提取码 ab12", link: "https://pan.quark.cn/s/a1b2c3d4e5f6", code: "ab12"),
        ShareCase(name: "ASCII colon with 密码", text: "https://pan.quark.cn/s/a1b2c3d4e5f6 密码:ab12", link: "https://pan.quark.cn/s/a1b2c3d4e5f6", code: "ab12"),
        ShareCase(name: "code on the next line", text: "https://pan.quark.cn/s/a1b2c3d4e5f6\n提取码: Zz99", link: "https://pan.quark.cn/s/a1b2c3d4e5f6", code: "Zz99"),
        ShareCase(name: "code on the next line, CRLF", text: "https://pan.quark.cn/s/a1b2c3d4e5f6\r\n提取码：Zz99", link: "https://pan.quark.cn/s/a1b2c3d4e5f6", code: "Zz99"),
        ShareCase(name: "eight-character code", text: "https://pan.quark.cn/s/a1b2c3d4e5f6 提取码：abcd1234", link: "https://pan.quark.cn/s/a1b2c3d4e5f6", code: "abcd1234"),
        ShareCase(name: "in a sentence with Chinese punctuation", text: "我分享了「时轨之门」，https://pan.quark.cn/s/a1b2c3d4e5f6，提取码：ab12。", link: "https://pan.quark.cn/s/a1b2c3d4e5f6", code: "ab12"),
        // Near misses.
        ShareCase(name: "three-character code", text: "https://pan.quark.cn/s/a1b2c3d4e5f6 提取码：abc", link: "https://pan.quark.cn/s/a1b2c3d4e5f6", code: nil),
        ShareCase(name: "nine-character code", text: "https://pan.quark.cn/s/a1b2c3d4e5f6 提取码：abcd12345", link: "https://pan.quark.cn/s/a1b2c3d4e5f6", code: nil),
        ShareCase(name: "code two lines away", text: "https://pan.quark.cn/s/a1b2c3d4e5f6\n\n提取码：ab12", link: "https://pan.quark.cn/s/a1b2c3d4e5f6", code: nil),
        ShareCase(name: "another host", text: "https://pan.example.invalid/s/a1b2c3d4e5f6", link: nil, code: nil),
        ShareCase(name: "the host as a prefix of another", text: "https://pan.quark.cn.example.invalid/s/a1b2c3d4e5f6", link: nil, code: nil),
        ShareCase(name: "plain http", text: "http://pan.quark.cn/s/a1b2c3d4e5f6", link: nil, code: nil),
        ShareCase(name: "not a share path", text: "https://pan.quark.cn/list", link: nil, code: nil),
        ShareCase(name: "empty id", text: "https://pan.quark.cn/s/", link: nil, code: nil),
        ShareCase(name: "inside another address's query", text: "https://example.invalid/go?u=https://pan.quark.cn/s/a1b2c3d4e5f6", link: nil, code: nil)
    ]

    @Test(arguments: shareCases)
    func shareTable(_ entry: ShareCase) {
        let found = shares(entry.text)
        if let link = entry.link {
            #expect(found.count == 1, "\(entry.name)")
            #expect(found.first?.link == link, "\(entry.name)")
            #expect(found.first?.extractionCode == entry.code, "\(entry.name)")
            #expect(found.first?.shareID == "a1b2c3d4e5f6", "\(entry.name)")
        } else {
            #expect(found.isEmpty, "\(entry.name)")
        }
    }

    @Test func shareLinksAreRecognisedOnlyWhenTheCloudModeIsAvailable() {
        let text = "https://pan.quark.cn/s/a1b2c3d4e5f6 提取码：ab12"
        #expect(shares(text, cloud: false).isEmpty)
        #expect(HandoffRecogniser.recognise(in: text, cloudAvailable: false).isEmpty)
        #expect(shares(text, cloud: true).count == 1)
    }

    @Test func aMagnetLinkAndAShareLinkInOneTextKeepTheirOrder() {
        let text = "https://pan.quark.cn/s/a1b2c3d4e5f6 提取码：ab12\nmagnet:?xt=urn:btih:\(Self.hexHash)"
        let kinds = HandoffRecogniser.recognise(in: text, cloudAvailable: true).map(\.kind)
        #expect(kinds == [.shareLink, .magnet])
        #expect(HandoffRecogniser.recognise(in: text, cloudAvailable: false).map(\.kind) == [.magnet])
    }

    @Test func theSameShareLinkTwiceIsOneItem() {
        let text = "https://pan.quark.cn/s/a1b2c3d4e5f6 https://pan.quark.cn/s/a1b2c3d4e5f6?pwd=ab12"
        #expect(shares(text).count == 1)
    }

    // MARK: flayer:// links

    @Test func aFlayerLinkCarriesAMagnetLink() throws {
        let inner = "magnet:?xt=urn:btih:\(Self.hexHash)&dn=x"
        let encoded = try #require(inner.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
        let link = try #require(URL(string: "flayer://open?url=" + encoded))
        #expect(HandoffRecogniser.magnet(inFlayerLink: link)?.link == inner)
        #expect(HandoffRecogniser.magnet(inFlayerLink: URL(string: "flayer://open?url=https%3A%2F%2Fexample.invalid%2Fa.mp4")!) == nil)
        #expect(HandoffRecogniser.magnet(inFlayerLink: URL(string: "https://example.invalid/?url=magnet:?xt=urn:btih:\(Self.hexHash)")!) == nil)
        #expect(HandoffRecogniser.magnet(inFlayerLink: URL(string: "flayer://open?url=magnet:?xt=urn:btih:\(String(Self.hexHash.dropLast()))")!) == nil)
    }

    // MARK: .torrent files

    private func scratch() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Flayer-handoff-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test func bencodedDictionariesAreRecognisedFromTheFirstBytes() {
        #expect(HandoffRecogniser.looksLikeBencodedDictionary(Data("d8:announce35:http://tracker.example.invalid/a".utf8)))
        #expect(HandoffRecogniser.looksLikeBencodedDictionary(Data("d4:infod4:name4:test".utf8)))
        #expect(HandoffRecogniser.looksLikeBencodedDictionary(Data("d0:".utf8)))
        #expect(!HandoffRecogniser.looksLikeBencodedDictionary(Data()))
        #expect(!HandoffRecogniser.looksLikeBencodedDictionary(Data("d".utf8)))
        #expect(!HandoffRecogniser.looksLikeBencodedDictionary(Data("de".utf8)), "an empty dictionary is not a torrent")
        #expect(!HandoffRecogniser.looksLikeBencodedDictionary(Data("d:abc".utf8)))
        #expect(!HandoffRecogniser.looksLikeBencodedDictionary(Data("d08:announce".utf8)), "no leading zero in a length")
        #expect(!HandoffRecogniser.looksLikeBencodedDictionary(Data("l4:spam".utf8)))
        #expect(!HandoffRecogniser.looksLikeBencodedDictionary(Data("i42e".utf8)))
        #expect(!HandoffRecogniser.looksLikeBencodedDictionary(Data("{\"a\":1}".utf8)))
        #expect(!HandoffRecogniser.looksLikeBencodedDictionary(Data([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70])), "an MP4 header")
    }

    @Test func aTorrentFileNeedsTheExtensionAndTheSniff() throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        func write(_ name: String, _ bytes: Data) throws -> URL {
            let url = folder.appendingPathComponent(name)
            try bytes.write(to: url)
            return url
        }
        let torrent = Data("d8:announce35:http://tracker.example.invalid/a4:infod4:name12:时轨之门ee".utf8)
        #expect(HandoffRecogniser.isTorrentFile(try write("时轨之门.torrent", torrent)))
        #expect(HandoffRecogniser.isTorrentFile(try write("星环战记.TORRENT", torrent)), "the extension in any letter case")
        #expect(HandoffRecogniser.isTorrentFile(try write("晴空物语.TorRent", torrent)))
        #expect(!HandoffRecogniser.isTorrentFile(try write("no-extension", torrent)))
        #expect(!HandoffRecogniser.isTorrentFile(try write("雾港的回声.torrent.txt", torrent)))
        #expect(!HandoffRecogniser.isTorrentFile(try write("really-a-video.torrent", Data([0, 0, 0, 0x18, 0x66, 0x74, 0x79, 0x70, 0x69, 0x73, 0x6F, 0x6D]))),
                "a .torrent that is a video takes today's path")
        #expect(!HandoffRecogniser.isTorrentFile(try write("empty.torrent", Data())))
        #expect(!HandoffRecogniser.isTorrentFile(folder.appendingPathComponent("missing.torrent")))
        let directory = folder.appendingPathComponent("folder.torrent", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #expect(!HandoffRecogniser.isTorrentFile(directory))
        #expect(!HandoffRecogniser.isTorrentFile(URL(string: "https://example.invalid/a.torrent")!), "a web address is not a file")
        #expect(HandoffRecogniser.item(forFile: try write("a.torrent", torrent)) != nil)
    }

    @Test func onlyTheFirstBytesOfAFileAreRead() throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let big = folder.appendingPathComponent("big.torrent")
        var data = Data("d4:infod".utf8)
        data.append(Data(repeating: 0x61, count: 3 * 1024 * 1024))
        try data.write(to: big)
        #expect(HandoffRecogniser.isTorrentFile(big))
        #expect(HandoffRecogniser.sniffLength == 64)
        // The bytes come only from the reader, and never more than the sniff length are asked for: the file on disk holds nothing
        // bencoded, so a version that read the file itself would say no.
        let plain = folder.appendingPathComponent("plain.torrent")
        try Data(repeating: 0x00, count: 4096).write(to: plain)
        var asked: [Int] = []
        let accepted = HandoffRecogniser.isTorrentFile(plain) { _, count in asked.append(count); return Data("d4:infod".utf8) }
        #expect(accepted)
        #expect(asked == [HandoffRecogniser.sniffLength])
        // The real reader returns no more than it is asked for.
        #expect(HandoffRecogniser.readPrefix(of: big, count: HandoffRecogniser.sniffLength)?.count == HandoffRecogniser.sniffLength)
    }

    // MARK: Links the recogniser refuses

    /// A magnet link over the length cap that carries unencoded http trackers, as a pasted link from a tracker site can.
    static var overlongMagnet: String {
        var link = "magnet:?xt=urn:btih:\(hexHash)"
        var index = 0
        while link.utf8.count <= HandoffRecogniser.maximumLinkBytes + 64 {
            link += "&tr=http://tracker\(index).example.invalid/announce"
            index += 1
        }
        return link
    }

    @Test func aLinkOverTheCapIsNotRecognisedYetStillCountsAsAMagnetMention() {
        let link = Self.overlongMagnet
        #expect(magnets(link).isEmpty)
        #expect(HandoffRecogniser.mentionsMagnet(in: link))
        #expect(HandoffRecogniser.mentionsMagnet(in: "看看这个 \(link) 好不好"))
        #expect(HandoffRecogniser.mentionsMagnet(in: "magnet:?dn=no-hash"), "no valid xt: still a magnet link, only not a usable one")
        #expect(!HandoffRecogniser.mentionsMagnet(in: "https://example.invalid/watch?next=magnet:?x"), "inside an address it is not a link of its own")
        #expect(!HandoffRecogniser.mentionsMagnet(in: "https://example.invalid/a.mp4"))
        #expect(!HandoffRecogniser.mentionsMagnet(in: ""))
    }

    @Test func manyClosingBracketsAreTrimmedInOnePass() throws {
        let text = "magnet:?xt=urn:btih:\(Self.hexHash)" + String(repeating: ")", count: 100_000)
        let clock = ContinuousClock()
        var found: [HandoffMagnet] = []
        let elapsed = clock.measure { found = magnets(text) }
        #expect(found.first?.identity == "btih:" + Self.hexHash, "the brackets are sentence punctuation, not part of the hash")
        #expect(elapsed < .seconds(2), "trimming must not be quadratic: took \(elapsed)")
        // A bracket that closes one opened inside the link stays.
        #expect(magnets("(magnet:?xt=urn:btih:\(Self.hexHash)&dn=a(b))").first?.link == "magnet:?xt=urn:btih:\(Self.hexHash)&dn=a(b)")
    }

    // MARK: Property test

    /// A small linear congruential generator, so that a failure can be replayed from its seed.
    struct Generator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state
        }
    }

    /// Generated magnet links embedded in generated prose are found exactly: the same links, in order, byte for byte. The seed
    /// is fixed; set FLAYER_PROPERTY_SEED to try another, and the seed is printed with any failure.
    @Test func generatedMagnetLinksInGeneratedProseAreFoundExactly() {
        let seed = UInt64(ProcessInfo.processInfo.environment["FLAYER_PROPERTY_SEED"] ?? "") ?? 20_261_207
        var random = Generator(state: seed)
        let words = ["看看", "下载", "link", "here", "资源", "分享", "ok", "the", "新番", "tonight", "时轨之门", "星环战记", "晴空物语", "雾港的回声", "(", ")", "-", "~", "#1", "a=b", "x/y"]
        // Each generated link starts after a character that may precede one and ends before a character that ends one.
        let before = ["，", " ", "：", "\n", "（", "「", "\"", "【"]
        let after = ["，", "。", " ", "！", "\n", "）", "」", "\"", "】", "；", "？", "、"]
        for round in 0..<300 {
            var expected: [String] = []
            var hashes = Set<String>()
            var text = ""
            let count = Int.random(in: 1...5, using: &random)
            for _ in 0..<count {
                for _ in 0..<Int.random(in: 0...4, using: &random) { text += words.randomElement(using: &random)! + " " }
                text += before.randomElement(using: &random)!
                var hash = ""
                repeat { hash = String((0..<40).map { _ in "0123456789abcdefABCDEF".randomElement(using: &random)! }) } while !hashes.insert(hash.lowercased()).inserted
                var link = ["magnet", "MAGNET", "Magnet"].randomElement(using: &random)! + ":?"
                var params = ["xt=urn:btih:" + hash]
                if Bool.random(using: &random) {
                    let name = ["%E6%97%B6%E8%BD%A8%E4%B9%8B%E9%97%A8", "Fog+Harbor+Echo", "%E6%98%9F%E7%8E%AF", "a%20b", "x"].randomElement(using: &random)!
                    params.insert("dn=" + name, at: Bool.random(using: &random) ? 0 : 1)
                }
                if Bool.random(using: &random) { params.append("tr=" + ["udp%3A%2F%2Ftracker.example.invalid%3A80", "http://tracker.example.invalid/announce"].randomElement(using: &random)!) }
                link += params.joined(separator: "&")
                expected.append(link)
                text += link + after.randomElement(using: &random)!
            }
            let found = HandoffRecogniser.recognise(in: text, cloudAvailable: false).compactMap { item -> String? in
                if case .magnet(let magnet) = item { return magnet.link }
                return nil
            }
            #expect(found == expected, "seed \(seed), round \(round), text: \(text)")
            if found != expected { return }
        }
    }

    /// Text that holds no magnet link is never turned into one, whatever it is made of.
    @Test func randomTextWithoutMagnetLinksFindsNothing() {
        let seed = UInt64(ProcessInfo.processInfo.environment["FLAYER_PROPERTY_SEED"] ?? "") ?? 20_261_207
        var random = Generator(state: seed ^ 0x5eed)
        let pieces = ["magnet", ":", "?", "xt", "=", "urn", "btih", "btmh", "&", "dn", " ", "，", "\n", "https://", "pan.quark.cn", "/s/", "0123456789abcdef", "提取码", "ab1g"]
        for round in 0..<500 {
            let text = (0..<Int.random(in: 1...30, using: &random)).map { _ in pieces.randomElement(using: &random)! }.joined()
            let found = HandoffRecogniser.recognise(in: text, cloudAvailable: false)
            // The pieces cannot spell 40 hex digits ("ab1g" is not hex and the hex piece is 16 long) and the digits of the hex piece
            // are not base32, so no valid hash can follow `urn:btih:` and nothing may be found.
            #expect(found.isEmpty, "seed \(seed), round \(round), text: \(text)")
        }
    }
}
