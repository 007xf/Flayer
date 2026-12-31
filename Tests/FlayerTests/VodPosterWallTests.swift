import AppKit
import os
import SwiftUI
import Testing
@testable import Flayer

/// The posters of the 影视 wall while it is scrolled to and fro. SwiftUI throws a card far out of sight away and makes it anew on the way back.
@Suite("The wall of posters keeps what it has", .serialized)
@MainActor struct VodPosterWallTests {
    private static func title(_ number: Int, poster: Int? = nil) -> VodTitle {
        VodTitle(id: "m:\(number)", titleKey: "k-\(number)", title: "Film \(number)", year: 2024,
                 posterURL: URL(string: "https://img.invalid/\(poster ?? number).png"), offers: [])
    }

    private static func card(_ title: VodTitle, loads: Bool = true) -> VodPosterCard {
        VodPosterCard(title: title, card: VodPageRules.card(for: title, watch: .empty), loadsPicture: loads) {}
    }

    private static func scrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView, (scroll.documentView?.frame.height ?? 0) > scroll.contentSize.height + 200 { return scroll }
        for child in view.subviews { if let found = scrollView(in: child) { return found } }
        return nil
    }

    /// Tells when a poster that was asked for has arrived.
    private final class Store: NSCache<NSURL, NSImage> {
        private(set) var arrived = 0
        override func setObject(_ obj: NSImage, forKey key: NSURL, cost value: Int) { arrived += 1; super.setObject(obj, forKey: key, cost: value) }
    }

    /// Down, up and down again, in steps of half a window. Each step waits for its posters: a card that leaves before that has none.
    private func walk(films: Int, cache: VodPosterCache, store: Store, asked: OSAllocatedUnfairLock<[URL: Int]>) async throws {
        let data = VodPageData(enabledSourceCount: 1, query: "Film", phase: .loaded, results: (0..<films).map { Self.title($0) })
        let stage = await RoomPageStage(VodPageBody(data: data, draft: .constant(""), visibleLimit: films, actions: VodPageActions())
            .environment(\.vodPosterCache, cache), size: CGSize(width: 1180, height: 760))
        defer { stage.close() }
        #expect(await stage.until { asked.withLock { !$0.isEmpty } })
        let scroll = try #require(Self.scrollView(in: stage.host))
        for down in [true, false, true] {
            let end = (scroll.documentView?.frame.height ?? 0) - scroll.contentSize.height
            var at = down ? 0 : end
            while down ? at < end : at > 0 {
                at = down ? min(end, at + 380) : max(0, at - 380)
                scroll.contentView.scroll(to: NSPoint(x: 0, y: at))
                scroll.reflectScrolledClipView(scroll.contentView)
                await stage.settle(4)
                // Also for what comes into sight meanwhile.
                repeat { try #require(await stage.until { !cache.isLoading }) } while cache.isLoading
                #expect(asked.withLock { $0.values.reduce(0, +) } == store.arrived, "each poster that was asked for has come")
            }
        }
        #expect(await stage.until { asked.withLock { $0.count } == films }, "the whole wall came into sight")
    }

    private func cache(count: Int? = nil) -> (VodPosterCache, Store, OSAllocatedUnfairLock<[URL: Int]>) {
        let asked = OSAllocatedUnfairLock(initialState: [URL: Int]()), store = Store(), png = ArtworkTestSupport.png(width: 400, height: 600)
        let fetch: VodPosterCache.DataFetcher = { request in
            if let url = request.url { asked.withLock { $0[url, default: 0] += 1 } }
            return png
        }
        return (count.map { VodPosterCache(countLimit: $0, images: store, fetcher: fetch) } ?? VodPosterCache(images: store, fetcher: fetch), store, asked)
    }

    /// Four pages of the wall, as many posters as the cache may hold.
    @Test func aWallOfFourPagesAsksForEachPosterOnce() async throws {
        let (cache, store, asked) = cache()
        try await walk(films: 240, cache: cache, store: store, asked: asked)
        #expect(asked.withLock { $0.values.filter { $0 > 1 }.count } == 0)
    }

    /// A wall that is short enough for its cards to stay: what they show is not asked for again, though the cache has long let go of it.
    @Test func aCardWithItsPosterDoesNotAskAgain() async throws {
        let (cache, store, asked) = cache(count: 1)
        try await walk(films: 30, cache: cache, store: store, asked: asked)
        #expect(asked.withLock { $0.values.filter { $0 > 1 }.count } == 0)
    }

    /// Two drawings of the same view may differ by the last bit of a colour.
    private struct Drawing {
        let bytes: [UInt8]

        init(_ image: CGImage) throws {
            var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
            let context = try #require(CGContext(data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                                 space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            self.bytes = bytes
        }

        func shows(_ other: Drawing) -> Bool {
            bytes.count == other.bytes.count && zip(bytes, other.bytes).allSatisfy { abs(Int($0) - Int($1)) <= 3 }
        }
    }

    private final class Shown: ObservableObject { @Published var title: VodTitle?; init(_ title: VodTitle?) { self.title = title } }
    private struct Holder: View {
        @ObservedObject var shown: Shown
        var loads = true
        var body: some View { ZStack { if let title = shown.title { VodPosterWallTests.card(title, loads: loads) } }.frame(width: 160) }
    }

    private func drawn(_ stage: RoomPageStage) throws -> Drawing {
        let rep = try #require(stage.host.bitmapImageRepForCachingDisplay(in: stage.host.bounds))
        stage.host.cacheDisplay(in: stage.host.bounds, to: rep)
        return try Drawing(#require(rep.cgImage))
    }

    /// With the motion on: a card that is made anew has the poster that is here from its first drawing, and does not fade it in once more.
    @Test func aPosterThatIsHereStandsOnANewCardAtOnce() async throws {
        let (cache, _, _) = cache(), title = Self.title(1), url = try #require(title.posterURL)
        _ = try #require(await cache.image(for: url))
        var last: [Drawing] = []
        for loads in [true, false] {
            let shown = Shown(nil)
            let stage = await RoomPageStage(Holder(shown: shown, loads: loads).environment(\.vodPosterCache, cache)
                .environment(\.flayerAccessibility, FlayerAccessibilityOverride(reduceMotion: false)), size: CGSize(width: 200, height: 320))
            defer { stage.close() }
            shown.title = title
            await stage.settle(1)
            let first = try drawn(stage)
            try await Task.sleep(for: .seconds(FlayerMotion.standard.seconds * 2))
            await stage.settle(20)
            last.append(try drawn(stage))
            #expect(first.shows(last[last.count - 1]), "may load: \(loads)")
        }
        #expect(!last[0].shows(last[1]), "a card that may not load shows no poster")
    }

    /// The same film with another address: the old poster goes at once, while the new one is still on its way (8) and also when none comes (9).
    @Test func aNewAddressTakesTheOldPosterOff() async throws {
        let first = ArtworkTestSupport.png(width: 40, height: 60, seed: 1), second = ArtworkTestSupport.png(width: 40, height: 60, seed: 2)
        let cache = VodPosterCache { request in
            switch request.url?.lastPathComponent {
            case "1.png": return first
            case "2.png": return second
            case "8.png": try? await Task.sleep(for: .seconds(600)); return nil
            default: return nil
            }
        }
        defer { cache.removeAll() }
        let shown = Shown(Self.title(1, poster: 9))
        let stage = await RoomPageStage(Holder(shown: shown).environment(\.vodPosterCache, cache), size: CGSize(width: 200, height: 320))
        defer { stage.close() }
        await stage.settle(30)
        let none = try drawn(stage)
        var seen: [Drawing] = []
        for poster in [1, 8, 2, 9, 1] {
            shown.title = Self.title(1, poster: poster)
            #expect(await stage.until {
                guard let now = try? drawn(stage) else { return false }
                return now.shows(none) == (poster > 2) && seen.last.map { !now.shows($0) } != false
            }, "\(poster)")
            await stage.settle(30)
            seen.append(try drawn(stage))
        }
        #expect(!seen[0].shows(seen[2]) && seen[1].shows(none) && seen[3].shows(none) && seen[4].shows(seen[0]))
    }
}
