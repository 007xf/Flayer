import Foundation
import Testing
@testable import Flayer

@Suite struct VodPanSouSavePlanTests {
    private let base = URL(string: "http://127.0.0.1:9001/quark/")! // l10n-ignore
    private func folder(_ path: String) throws -> VodPanSouDestination { try .init(accountID: "account-1", folderID: "f", folderPath: path) }
    private func listed(_ address: String, size: Int64? = 1_000, kind: NetworkShareEntry.Kind = .media) -> NetworkShareEntry {
        .init(url: URL(string: base.absoluteString + address)!, name: "x", kind: kind, size: size, modified: nil)
    }

    /// The example of the contract, byte for byte.
    @Test func anAddressEncodesEachSegmentByItself() {
        #expect(VodPanSouSavePlan.address("/剧集/晴空物语/S01E01 [1080p]&1.mkv", base: base)?.absoluteString
            == "http://127.0.0.1:9001/quark/%E5%89%A7%E9%9B%86/%E6%99%B4%E7%A9%BA%E7%89%A9%E8%AF%AD/S01E01%20%5B1080p%5D&1.mkv")
        #expect(VodPanSouSavePlan.address("/a#b?c;d+e=f@g:h!$'()*,~.mkv", base: base)?.absoluteString
            == base.absoluteString + "a%23b%3Fc;d+e=f@g:h!$'()*,~.mkv")
        #expect(VodPanSouSavePlan.address("/100% 🎬.mkv", base: base)?.absoluteString == base.absoluteString + "100%25%20%F0%9F%8E%AC.mkv")
        #expect(VodPanSouSavePlan.address("/", base: base)?.absoluteString == base.absoluteString)
        for bad in ["", "a", "/../x", "/a//b", "/a%2Fb"] { #expect(VodPanSouSavePlan.address(bad, base: base) == nil) }
    }

    /// The drive browser gets its addresses from the listing. Both have to name a file alike.
    @Test func anAddressDecodesToTheSamePathAsTheListing() throws {
        for path in ["/剧集/晴空物语/01.mkv", "/a b/[x] c&d;e+f#g?h.mkv", "/100% 🎬.mkv"] {
            let made = try #require(VodPanSouSavePlan.address(path, base: base))
            let segments = path.dropFirst().split(separator: "/").map { $0.addingPercentEncoding(withAllowedCharacters: .alphanumerics)! }
            let seen = try #require(WebDAVClient.resolve("/quark/" + segments.joined(separator: "/"), relativeTo: base))
            #expect(WebDAVClient.pathComponents(made) == WebDAVClient.pathComponents(seen))
        }
    }

    @Test func theFolderOfAFileEndsWithASlash() {
        #expect(VodPanSouSavePlan.folder(of: "/01.mkv", base: base) == base)
        #expect(VodPanSouSavePlan.folder(of: "/a/b c/01.mkv", base: base)?.absoluteString == base.absoluteString + "a/b%20c/")
        #expect(VodPanSouSavePlan.folder(of: "01.mkv", base: base) == nil)
    }

    @Test func videosPlayInTheOrderPeopleCount() throws {
        let place = try folder("/剧集")
        let files = ["第二季/01.mkv", "第一季/10.mkv", "第一季/2.mkv", "片头.mkv", "第一季/2.srt", ".隐藏.mkv", ".trash/01.mkv", "列表.m3u8"]
        let saved = VodPanSouSavedShare(accountID: "account-1", destinationFolderID: "f",
                                        items: files.map { .init(path: "/剧集/" + $0, sizeBytes: 5, isVideo: !$0.hasSuffix(".srt")) },
                                        skippedItems: 0, listing: .complete, directoryRefreshed: true)
        let videos = VodPanSouSavePlan.videos(saved, in: place)
        #expect(videos.map(\.relativePath).filter { $0.hasPrefix("第一季") } == ["第一季/2.mkv", "第一季/10.mkv"])
        #expect(Set(videos.map(\.relativePath)) == ["第二季/01.mkv", "第一季/10.mkv", "第一季/2.mkv", "片头.mkv"])
        #expect(videos.first?.path == "/剧集/" + (videos.first?.relativePath ?? ""))
        let atRoot = VodPanSouSavedShare.panFixture(in: try folder("/"), ["10.mkv", "9.mkv"])
        #expect(VodPanSouSavePlan.videos(atRoot, in: try folder("/")).map(\.relativePath) == ["9.mkv", "10.mkv"])
    }

    /// Only what QuarkFS calls a video counts, whatever the name ends in.
    @Test func aFileThatIsNoVideoIsNeverListed() throws {
        let saved = VodPanSouSavedShare(accountID: "account-1", destinationFolderID: "f",
                                        items: [.init(path: "/a/1.mkv", sizeBytes: 1, isVideo: false), .init(path: "/a/2.bin", sizeBytes: 1, isVideo: true)],
                                        skippedItems: 0, listing: .complete, directoryRefreshed: true)
        #expect(VodPanSouSavePlan.videos(saved, in: try folder("/a")).isEmpty)
    }

    @Test func aVideoIsReadyOnlyWithTheSizeThatWasSaved() {
        let video = VodPanSouSavedVideo(relativePath: "a b.mkv", sizeBytes: 1_000, path: "/x/a b.mkv")
        func find(_ entries: NetworkShareEntry...) -> VodPanSouListedVideo { VodPanSouSavePlan.find(video, in: entries, base: base) }
        #expect(find(listed("x/a%20b.mkv")) == .ready(listed("x/a%20b.mkv")))
        #expect(find(listed("x/a%20b.mkv", size: nil)) == .ready(listed("x/a%20b.mkv", size: nil)))
        #expect(find(listed("x/a%20b.mkv", size: 0)) == .notReady)
        #expect(find(listed("x/a%20b.mkv", size: 999)) == .notReady)
        #expect(find(listed("x/other.mkv")) == .missing)
        #expect(find(listed("y/a%20b.mkv")) == .missing)
        #expect(find(listed("x/a%20b.mkv", kind: .folder)) == .missing)
        #expect(find() == .missing)
        // Quark did not say how large it is.
        let unknown = VodPanSouSavedVideo(relativePath: "a b.mkv", sizeBytes: 0, path: "/x/a b.mkv")
        #expect(VodPanSouSavePlan.find(unknown, in: [listed("x/a%20b.mkv", size: 5)], base: base) == .ready(listed("x/a%20b.mkv", size: 5)))
    }

    /// é as one character and as a letter with a mark: one file for the reader, and still two files when both exist.
    @Test func twoSpellingsOfOneNameMatchUnlessBothExist() {
        let video = VodPanSouSavedVideo(relativePath: "caf\u{E9}.mkv", sizeBytes: 1_000, path: "/caf\u{E9}.mkv")
        let composed = listed("caf%C3%A9.mkv"), decomposed = listed("cafe%CC%81.mkv")
        #expect(VodPanSouSavePlan.find(video, in: [decomposed], base: base) == .ready(decomposed))
        #expect(VodPanSouSavePlan.find(video, in: [decomposed, composed], base: base) == .ready(composed))
        #expect(VodPanSouSavePlan.find(video, in: [decomposed, decomposed], base: base) == .missing)
    }

    @Test func aFileOfTheServerIsKnownHoweverItWasAdded() throws {
        func isServed(_ address: String, _ drive: String?) throws -> Bool { VodPanSouSavePlan.isServed(try #require(URL(string: address)), driveID: drive, base: base) }
        #expect(try isServed("https://example.invalid/a.mkv", "quarkfs"))
        for own in ["http://127.0.0.1:9001/quark/a.mkv", "http://LOCALHOST:9001/a.mkv", "http://[::1]:9001/a.mkv"] { #expect(try isServed(own, "dav-1"), "\(own)") }
        for other in ["http://127.0.0.1:9002/a.mkv", "http://nas.invalid:9001/a.mkv", "file:///a.mkv"] { #expect(try !isServed(other, nil), "\(other)") }
        #expect(!VodPanSouSavePlan.isServed(base, driveID: nil, base: nil))
    }

    @Test func subfoldersHaveCleanPaths() throws {
        let root = try VodPanSouDestination.root(accountID: "account-1")
        #expect(root.folderPath == "/" && root.folderID == "0" && root.spoken == "夸克网盘")
        let a = try #require(root.subfolder(id: "1", name: "a")), b = try #require(a.subfolder(id: "2", name: "b c"))
        #expect(a.folderPath == "/a" && b.folderPath == "/a/b c" && b.folderID == "2" && b.accountID == "account-1" && b.spoken == "夸克网盘/a/b c")
        for bad in ["", "x/y", "..", ".", "a%2fb", "a\u{0}b", "x/\u{301}y"] { #expect(root.subfolder(id: "3", name: bad) == nil, "\(bad)") }
        #expect(root.subfolder(id: "", name: "ok") == nil)
    }

    @Test func aPasscodeIsCheckedBeforeItIsUsed() {
        for good in ["ab12", "提取", String(repeating: "x", count: 64)] { #expect(VodPanSouShare.allowsPasscode(good), "\(good)") }
        for bad in ["", "a b", "a\nb", "a\u{0}", String(repeating: "x", count: 65)] { #expect(!VodPanSouShare.allowsPasscode(bad), "\(bad)") }
    }

    @Test func aNameIsCheckedBeforeItIsSent() {
        for good in ["剧集", "S01 (2026)", "a.b", "100%"] { #expect(VodPanSouDestination.nameProblem(good) == nil, "\(good)") }
        #expect(VodPanSouDestination.nameProblem(String(repeating: "剧", count: 85)) == nil)
        #expect(VodPanSouDestination.nameProblem(String(repeating: "剧", count: 86)) == "名字太长了。")
        #expect(VodPanSouDestination.nameProblem(String(repeating: "a", count: 256)) == "名字太长了。")
        for bad in ["a/b", "a\\b", "a\nb"] { #expect(VodPanSouDestination.nameProblem(bad) == "名字里不能有斜线等特殊字符。", "\(bad)") }
        for bad in [".", "..", "a%2Fb"] { #expect(VodPanSouDestination.nameProblem(bad) == "这个名字不能用。", "\(bad)") }
    }

    @Test func aRememberedFolderComesBackOnlyWhenItIsOne() throws {
        let place = try folder("/剧集/新番")
        let data = try JSONEncoder().encode(VodPanSouSavedFolder(place))
        #expect(try JSONDecoder().decode(VodPanSouSavedFolder.self, from: data).destination == place)
        for bad in [#"{"accountID":"a","folderID":"f","folderPath":"../x"}"#, #"{"accountID":"","folderID":"f","folderPath":"/x"}"#] {
            #expect(try JSONDecoder().decode(VodPanSouSavedFolder.self, from: Data(bad.utf8)).destination == nil)
        }
    }

    @Test func printingGivesNoNameAway() throws {
        let place = try folder("/私人/晴空物语")
        for value in [VodPanSouSavedFolder(place), VodPanSouSavedVideo(relativePath: "晴空物语", sizeBytes: 1, path: "/晴空物语")] as [any VodPanSouRedacted] {
            for text in [String(describing: value), String(reflecting: value), "\(value)"] { #expect(!text.contains("晴空") && !text.contains("account-1")) }
            #expect(Mirror(reflecting: value).children.isEmpty)
        }
    }
}
