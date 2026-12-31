import AppKit
import ImageIO
import os
import Testing
@testable import Flayer

@Suite("VOD posters account for decoded bitmap bytes", .serialized)
@MainActor struct VodPosterMemoryTests {
    private final class Store: NSCache<NSURL, NSImage> {
        let charges = OSAllocatedUnfairLock(initialState: [Int]())
        override func setObject(_ obj: NSImage, forKey key: NSURL, cost value: Int) {
            charges.withLock { $0.append(value) }
            super.setObject(obj, forKey: key, cost: value)
        }
    }
    private let urls = (0..<8).map { URL(string: "https://posters.invalid/\($0).png")! }

    private func fixture(_ data: Data, count: Int = 240, bytes: Int? = nil) throws
        -> (VodPosterCache, Store, OSAllocatedUnfairLock<[URL: Int]>) {
        let requests = OSAllocatedUnfairLock(initialState: [URL: Int]())
        let store = Store()
        let fetch: VodPosterCache.DataFetcher = { request in
            guard let url = request.url else { return nil }
            requests.withLock { $0[url, default: 0] += 1 }
            return data
        }
        let cache: VodPosterCache
        if let bytes { cache = VodPosterCache(countLimit: count, totalCostLimit: bytes, images: store, fetcher: fetch) }
        else { cache = VodPosterCache(countLimit: count, images: store, fetcher: fetch) }
        return (cache, store, requests)
    }

    @Test func defaultPosterBudgetKeepsBothLimits() async throws {
        for (width, height) in [(600, 900), (675, 1000), (750, 1050)] {
            let (cache, store, _) = try fixture(ArtworkTestSupport.png(width: width, height: height))
            #expect(store.countLimit == 240)
            #expect(store.totalCostLimit == 160 * 1024 * 1024)
            _ = try #require(await cache.image(for: urls[0]))
            let cost = try #require(store.charges.withLock { $0.first })
            #expect(cost * store.countLimit <= store.totalCostLimit, "\(width)x\(height): the bytes hold as many as the count")
        }
    }

    @Test func decodedRowsSetTheCostAndEvictedOrRemovedURLsFetchAgain() async throws {
        // Odd width: decoded rows can include padding. Encoded PNG length is not its memory cost.
        let png = ArtworkTestSupport.png(width: 173, height: 251)
        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: VodPosterCache.maximumPixel]
        let cg = try #require(CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary))
        let cost = cg.bytesPerRow * cg.height
        #expect(png.count < cost)
        for budget in [2 * cost - 1, 2 * cost + 1] {
            let (cache, store, requests) = try fixture(png, bytes: budget)
            let pair = Array(urls.prefix(2))
            for url in pair { _ = try #require(await cache.image(for: url)) }
            #expect(store.charges.withLock { $0 } == [cost, cost], "charge the actual decoded row stride times height")
            let retained = pair.filter { store.object(forKey: $0 as NSURL) != nil }
            if budget < 2 * cost {
                #expect(retained.count < 2, "one byte below two decoded pictures")
                if let evicted = pair.first(where: { !retained.contains($0) }) {
                    _ = try #require(await cache.image(for: evicted))
                    #expect(requests.withLock { $0[evicted] } == 2)
                }
            } else {
                #expect(retained.count == 2, "the bitmap costs fit, regardless of the encoded size")
                cache.remove { $0 == pair[0] }
                #expect(!cache.cachedURLs.contains(pair[0]))
                for url in pair { _ = try #require(await cache.image(for: url)) }
                #expect(requests.withLock { $0[pair[0]] } == 2)
                #expect(requests.withLock { $0[pair[1]] } == 1)
            }
        }
    }

    @Test(arguments: [0, 4]) func costEvictionPrunesAddressesEvenWhenTheKeySetStopsGrowing(_ count: Int) async throws {
        let data = ArtworkTestSupport.png(width: 23, height: 29)
        let (cache, store, _) = try fixture(data, count: count, bytes: 1)
        let insertions = count == 0 ? 240 : 8
        for index in 0..<insertions {
            _ = try #require(await cache.image(for: urls[index % urls.count]))
        }
        let residents = Set(urls.filter { store.object(forKey: $0 as NSURL) != nil })
        #expect(residents.count < urls.count)
        #expect(cache.cachedURLs == residents, "prune stale addresses for cost evictions even with countLimit=0")
    }

    @Test func removalDuringFetchCannotReinsertOrPopulateTheCacheWithoutPermission() async throws {
        let data = ArtworkTestSupport.png(width: 21, height: 13)
        let requests = OSAllocatedUnfairLock(initialState: 0)
        let arrived = AsyncStream<Void>.makeStream(), release = AsyncStream<Void>.makeStream()
        defer { arrived.continuation.finish(); release.continuation.finish() }
        let store = Store(), target = urls[0]
        let cache = VodPosterCache(images: store) { _ in
            let call = requests.withLock { $0 += 1; return $0 }
            if call == 1 {
                arrived.continuation.finish()
                for await _ in release.stream {}
            }
            return data
        }
        let first = Task { await cache.image(for: target) }
        for await _ in arrived.stream {}
        cache.remove { $0 == target }
        release.continuation.finish()
        #expect(await first.value == nil)
        #expect(await cache.image(for: target, permitted: { false }) == nil)
        #expect(store.charges.withLock { $0.isEmpty } && requests.withLock { $0 } == 1)
        _ = try #require(await cache.image(for: target))
        #expect(store.charges.withLock { $0.count } == 1 && requests.withLock { $0 } == 2)
    }

    @Test func countStillEvictsAndBoundsTheAddressIndex() async throws {
        let data = ArtworkTestSupport.png(width: 20, height: 15)
        let (cache, store, requests) = try fixture(data, count: 2, bytes: 64 * 1024 * 1024)
        for url in urls {
            _ = try #require(await cache.image(for: url))
            #expect(cache.cachedURLs.count <= 4)
        }
        let evicted = try #require(urls.first { store.object(forKey: $0 as NSURL) == nil })
        #expect(urls.filter { store.object(forKey: $0 as NSURL) != nil }.count <= 2)
        _ = try #require(await cache.image(for: evicted))
        #expect(requests.withLock { $0[evicted] } == 2)
    }
}
