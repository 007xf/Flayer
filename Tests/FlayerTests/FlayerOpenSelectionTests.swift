import Foundation
import Testing
@testable import Flayer

/// The home sidebar's merged 打开… and 直播 entries, and the live browser's address bar.
@Suite("Flayer sidebar open and live entries")
@MainActor
struct FlayerOpenSelectionTests {
    private func file(_ name: String) -> URL { URL(fileURLWithPath: "/media/" + name) }
    private func folder(_ name: String) -> URL { URL(fileURLWithPath: "/media/" + name, isDirectory: true) }

    @Test func panelSelectionDecidesWhatOpens() {
        let a = file("a.mkv"), b = file("b.mp4")
        let f1 = folder("Season 1"), f2 = folder("Season 2")
        let table: [(name: String, input: [URL], plan: FlayerOpenPlan)] = [
            ("empty", [], .nothing),
            ("one file", [a], .files([a])),
            ("several files", [a, b], .files([a, b])),
            ("one folder", [f1], .folder(f1)),
            ("several folders", [f1, f2], .queue([.folder(f1), .folder(f2)])),
            ("file then folder", [a, f1], .queue([.file(a), .folder(f1)])),
            ("folder between files keeps the panel's order", [a, f1, b], .queue([.file(a), .folder(f1), .file(b)])),
            ("folder then file", [f1, a], .queue([.folder(f1), .file(a)])),
        ]
        for row in table {
            #expect(FlayerOpenPlan.make(from: row.input) == row.plan, "\(row.name)")
        }
    }

    @Test func aQueueListsEachFolderInPlaceAndKeepsFilesWhereTheyAre() {
        let a = file("a.mkv"), b = file("b.mp4")
        let f1 = folder("S1"), f2 = folder("S2")
        let listing: [URL: [URL]] = [f1: [file("S1/1.mkv"), file("S1/2.mkv")], f2: []]
        guard case .queue(let entries) = FlayerOpenPlan.make(from: [a, f1, b, f2]) else { Issue.record("expected a queue"); return }
        let files = FlayerOpenPlan.flatten(entries) { listing[$0] ?? [] }
        #expect(files == [a, file("S1/1.mkv"), file("S1/2.mkv"), b])
    }

    @Test func theSidebarListsFourEntriesInOrder() {
        let kinds = HomeView.QuickActionKind.allCases
        #expect(kinds.map(\.rawValue) == ["open", "url", "live", "nas"])
        #expect(kinds.map(\.title) == ["文件或文件夹…", "网址…", "直播", "NAS 与媒体库"])
        #expect(Set(kinds.map(\.symbol)).count == 4)
    }

    @Test func addressBarRule() throws {
        let registry = LiveSiteRegistry.standard
        let detect: (URL) -> FlayerLivePlatformMatch? = { registry.detect($0) }
        func resolve(_ text: String) -> LiveBrowserAddress { LiveBrowserAddress.resolve(text, detect: detect) }

        #expect(resolve("   ") == .ignore)
        #expect(resolve("") == .ignore)
        #expect(resolve("ftp://example.com/x") == .invalid)
        // A recognised room starts native playback, with or without the scheme and with stray whitespace.
        for text in ["https://live.bilibili.com/21452505", "live.bilibili.com/21452505", "  https://live.bilibili.com/21452505\n"] {
            guard case .playNative(let match) = resolve(text) else { Issue.record("\(text) should play natively"); continue }
            #expect(match.platform.id == "bilibili" && match.roomID == "21452505")
        }
        // A platform's home page, a search page or a plain site is a page to browse.
        #expect(resolve("https://live.bilibili.com") == .load(URL(string: "https://live.bilibili.com")!))
        #expect(resolve("example.com/news") == .load(URL(string: "https://example.com/news")!))
    }

    @Test func loadingLineWidthStaysWithinTheBar() {
        #expect(LiveBrowserLoadingLine.fraction(progress: 0) == 0.04)
        #expect(LiveBrowserLoadingLine.fraction(progress: 0.4) == 0.4)
        #expect(LiveBrowserLoadingLine.fraction(progress: 1.3) == 1)
    }
}
