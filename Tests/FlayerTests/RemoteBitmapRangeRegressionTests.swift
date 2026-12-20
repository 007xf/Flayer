import Foundation
import Testing
@testable import Flayer

@Suite struct RemoteBitmapRangeRegressionTests {
    struct Layout: Sendable {
        var words: [Int64: UInt64]
        var blockCount: Int
        var tail: Int
    }

    private struct FixtureIndex: Encodable {
        let version = 1, key: String, sourceKey: String, validator: String
        let totalLength: Int64, blockSize: Int64, lastUse: Date, bytesPresent: Int64
        let blocks: [Int64: UInt64]
    }

    static let layouts = [
        Layout(words: [0: .max], blockCount: 64, tail: 16),
        Layout(words: [0: .max, 1: .max, 2: 0b111], blockCount: 131, tail: 1),
        Layout(words: [0: UInt64.max << 63, 1: .max, 2: 1], blockCount: 129, tail: 9),
        Layout(words: [0: .max >> 1, 1: 0x5555_5555_5555_5555, 2: 0xAAAA_AAAA_AAAA_AAAA],
               blockCount: 197, tail: 11),
        Layout(words: [1: 0b1101, 4: UInt64.max << 61, 9: 0b101], blockCount: 579, tail: 3)
    ]

    // Persist a real cold index + small sparse data file; compare against independent
    // block-by-block semantics for display, byte count, and both paths used to seek after holes.
    @Test(arguments: layouts)
    func persistedBitmapAgreesWithBlockOracle(_ layout: Layout) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("FlayerBitmap-\(UUID())", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let blockSize: Int64 = 16
        let length = Int64(layout.blockCount - 1) * blockSize + Int64(layout.tail)
        let id = RemoteCacheIdentity.drive(id: "fixture", path: "ranges", totalLength: length, validator: .etag("\"1\""))
        var expected: [Range<Int64>] = []
        for i in 0..<layout.blockCount where (layout.words[Int64(i / 64), default: 0] >> (i % 64)) & 1 != 0 {
            let lo = Int64(i) * blockSize, hi = min(lo + blockSize, length)
            if let previous = expected.last, previous.upperBound == lo {
                expected[expected.count - 1] = previous.lowerBound..<hi
            } else {
                expected.append(lo..<hi)
            }
        }
        let count = expected.reduce(Int64(0)) { $0 + ($1.upperBound - $1.lowerBound) }
        let index = FixtureIndex(key: id.key, sourceKey: id.sourceKey, validator: try #require(id.validatorDigest),
                                 totalLength: length, blockSize: blockSize, lastUse: Date(),
                                 bytesPresent: count, blocks: layout.words)
        let entry = root.appendingPathComponent(id.key, isDirectory: true)
        try fm.createDirectory(at: entry, withIntermediateDirectories: true)
        let file = entry.appendingPathComponent("data")
        try #require(fm.createFile(atPath: file.path, contents: nil))
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: UInt64(length))
        try handle.close()
        try JSONEncoder().encode(index).write(to: entry.appendingPathComponent("index.json"))

        let store = RemoteByteStore(root: root, capacity: length * 2, blockSize: blockSize, minimumFreeSpace: 0)
        #expect(store.displayRangesIfLoaded(for: id) == nil)
        #expect(await store.coveredRanges(for: id) == expected)
        #expect(store.displayRangesIfLoaded(for: id) == expected)
        #expect(await store.bytesPresent(for: id) == count)
        let lease = await store.pin(id)
        for i in 0...layout.blockCount {
            let block = Int64(i) * blockSize
            let offset = block < length ? min(block + 1, length - 1) : length
            let answer: Range<Int64>? = expected.first { $0.upperBound > block }.map { max(block, $0.lowerBound)..<$0.upperBound }
            let actual = await store.presentStretch(atOrAfter: offset, for: id, lease: lease)
            #expect(actual == answer)
            let snapshot = store.presentStretchIfLoaded(atOrAfter: offset, for: id, lease: lease)
            #expect(snapshot == (answer.map(RemoteByteStore.StretchLookup.present) ?? .absent))
        }
        await store.unpin(lease)
        #expect(store.presentStretchIfLoaded(atOrAfter: 0, for: id, lease: lease) == .absent)
        await store.remove(id)
        #expect(store.displayRangesIfLoaded(for: id) == [])
    }
}
