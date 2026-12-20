import Foundation

/// Suggest repeated bounded audio regions across user-selected, chapterless local editions.
public enum LocalEpisodePatterns {
    public struct Episode: Sendable {
        public let episodeID: String, seriesID: String, editionID: String, file: URL
        public let audioOrdinal: Int, hasChapters: Bool
        public init(episodeID: String, seriesID: String, editionID: String, file: URL,
                    audioOrdinal: Int = 0, hasChapters: Bool) {
            self.episodeID = episodeID; self.seriesID = seriesID; self.editionID = editionID
            self.file = file; self.audioOrdinal = audioOrdinal; self.hasChapters = hasChapters
        }
    }
    public enum Region: String, Sendable { case nearBeginning, nearEnd }
    public struct Candidate: Sendable {
        public let region: Region
        /// This is repeated sound, not proof that anything is a credit sequence.
        /// Each episode has its OWN bounded interval; no title-wide introEnd/outroStart.
        public let intervals: [String: VodMarkerInterval]
        public let agreement: Double
    }
    /// Empty means no adequately distinctive common stretch. Does not change skip markers, playback or auto-next.
    public static func suggest(_ episodes: [Episode]) async throws -> [Candidate] {
        try Task.checkCancellation()
        guard (3...6).contains(episodes.count), let first = episodes.first else { throw LocalSignalError.invalidEpisodeGroup }
        func validID(_ id: String) -> Bool { id.utf8.count <= 200 && !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard validID(first.seriesID), validID(first.editionID), episodes.allSatisfy({
            validID($0.episodeID) && $0.seriesID == first.seriesID && $0.editionID == first.editionID
                && $0.audioOrdinal == first.audioOrdinal && !$0.hasChapters
        }), Set(episodes.map(\.episodeID)).count == episodes.count else { throw LocalSignalError.invalidEpisodeGroup }
        let decoder = try LocalSignalDecoder()
        var assets = [LocalSignalDecoder.Asset](), physical = Set<String>()
        for e in episodes {
            let a = try await decoder.inspect(e.file, audioOrdinal: e.audioOrdinal)
            guard !a.hasChapters else { throw LocalSignalError.invalidEpisodeGroup }
            guard physical.insert("\(a.stamp.device):\(a.stamp.inode)").inserted else { throw LocalSignalError.invalidEpisodeGroup }
            guard a.durationTicks >= 1400 else { return [] } // Keep opening, story, and closing windows distinct.
            assets.append(a)
        }
        var result = [Candidate]()
        for region in [Region.nearBeginning, .nearEnd] {
            var bands = [Band]()
            for asset in assets {
                let count = min(2400, (asset.durationTicks/4)/5*5)
                let start = region == .nearBeginning ? 0 : asset.durationTicks - count
                let window = try await decoder.window(asset, startTick: start, count: count)
                bands.append(Band(window: window, duration: asset.durationTicks))
            }
            if let candidate = try common(bands: bands, ids: episodes.map(\.episodeID), region: region) { result.append(candidate) }
        }
        for asset in assets { try asset.stamp.check(asset.file) }
        try Task.checkCancellation()
        return result
    }

    struct Mark {
        let z: Float, p: Float, q: Float, db: Float
        func similar(_ b: Mark) -> Bool {
            // Silence is never matching evidence, even when repeated identically.
            min(db,b.db) > -55 && abs(z-b.z) <= 0.060 && abs(p-b.p) <= 0.22 && abs(q-b.q) <= 0.23 && abs(db-b.db) <= 13
        }
        var bin: Int {
            let a = min(8, max(0, Int(z*12)))
            let b = min(8, max(0, Int((p+1)*4)))
            let c = min(8, max(0, Int((q+1)*4)))
            return a*81+b*9+c
        }
    }
    struct Grid { let start: Int, duration: Int, marks: [Mark] }
    struct Band {
        let grids: [Grid]
        init(window: SignalWindow, duration: Int) {
            // Two staggered 500 ms grids reduce sensitivity to different cut positions between copies.
            grids = [0,2].map { phase in
                var marks = [Mark]()
                for i in stride(from: phase, to: max(phase,window.frames.count-4), by: 5) {
                    var z: Float = 0, p: Float = 0, q: Float = 0, db: Float = 0
                    for f in window.frames[i..<(i+5)] { z += f.zcr; p += f.lag3; q += f.lag7; db += f.db }
                    marks.append(.init(z: z/5, p: p/5, q: q/5, db: db/5))
                }
                return Grid(start: window.startTick + phase, duration: duration, marks: marks)
            }
        }
    }

    private struct Hit { let a: Int, b: Int, n: Int, accuracy: Double, grid: Int }
    private static let minimum = 48 // 24 s distinct consecutive passage, before trimming the edges.
    static func common(bands: [Band], ids: [String], region: Region) throws -> Candidate? {
        guard (3...6).contains(bands.count), bands.count == ids.count else { return nil }
        let anchor = bands[0].grids[0]
        var hits = [Hit]()
        for band in bands.dropFirst() {
            var found = [Hit]()
            for (idx, grid) in band.grids.enumerated() {
                try matches(anchor, grid, phase: idx, into: &found)
                if found.count > 96 { return nil }
            }
            guard let best = found.max(by: { $0.n == $1.n ? $0.accuracy < $1.accuracy : $0.n < $1.n }) else { return nil }
            // Likewise refuse to choose between similarly strong reprises or two distinct copies in one region.
            let second = found.contains { other in
                let offsetDifference = abs((other.b-other.a)*5 + band.grids[other.grid].start
                                           - ((best.b-best.a)*5 + band.grids[best.grid].start))
                let disjoint = min(best.a+best.n, other.a+other.n) - max(best.a,other.a) < minimum/2
                return other.n >= max(minimum, best.n*4/5) && (offsetDifference > 8 || disjoint)
            }
            guard !second else { return nil }
            hits.append(best)
        }
        guard let start = hits.map(\.a).max(), let end = hits.map({ $0.a+$0.n }).min(), end-start >= minimum else { return nil }
        // Retain half a second at each edge. No range is ever extended to file start or EOF.
        let low = start+1, high = end-1
        func range(_ t: Int, _ u: Int) -> VodMarkerInterval { .init(start: Double(t)/10, end: Double(u)/10) }
        var ranges = [ids[0]: range(anchor.start + low*5, anchor.start + high*5)]
        for i in hits.indices {
            let h = hits[i], g = bands[i+1].grids[h.grid], offset = h.b-h.a
            let lo = g.start + (low+offset)*5, hi = g.start + (high+offset)*5
            guard lo >= 0 && lo < hi && hi <= g.duration else { return nil }
            ranges[ids[i+1]] = range(lo,hi)
        }
        return Candidate(region: region, intervals: ranges, agreement: hits.map(\.accuracy).min() ?? 0)
    }

    private static func matches(_ a: Grid, _ b: Grid, phase: Int, into found: inout [Hit]) throws {
        guard a.marks.count >= minimum && b.marks.count >= minimum else { return }
        // Compare diagonals, not the entire show or every frame against every episode in the library.
        for offset in (minimum-a.marks.count)...(b.marks.count-minimum) {
            if offset % 16 == 0 { try Task.checkCancellation() }
            if found.count > 96 { return }
            let lo = max(0, -offset), hi = min(a.marks.count, b.marks.count-offset)
            var first = -1, last = -1, equal = 0
            func finish() {
                guard first >= 0, last >= first else { return }
                let n = last-first+1, other = first+offset
                guard n >= minimum, n <= 420, equal*10 >= n*9 else { return }
                var bins = Set<Int>(), changes = 0, prior: Int?
                for m in a.marks[first...last] where m.db > -55 {
                    let bin = m.bin; bins.insert(bin)
                    if let prior, prior != bin { changes += 1 }; prior = bin
                }
                guard bins.count >= 7, changes >= n/6 else { return }
                func flank(_ step: Int) -> (difference: Bool, edge: Bool) {
                    let ai = step < 0 ? first : last, bi = ai+offset
                    var differing = 0, available = 0
                    for d in 1...12 {
                        let x = ai+step*d, y = bi+step*d
                        guard a.marks.indices.contains(x), b.marks.indices.contains(y) else { break }
                        let m = a.marks[x], k = b.marks[y]
                        if (max(m.db,k.db) > -52 && !m.similar(k)) { differing += 1 }
                        available += 1
                    }
                    let ta = a.start + (ai + (step < 0 ? 0 : 1))*5
                    let tb = b.start + (bi + (step < 0 ? 0 : 1))*5
                    let realEdge = step < 0 ? min(ta,tb) <= 5 : min(a.duration-ta,b.duration-tb) <= 6
                    return (differing >= 3 && available >= 3, realEdge)
                }
                let left = flank(-1), right = flank(1)
                guard (left.difference || left.edge), (right.difference || right.edge), left.difference || right.difference else { return }
                found.append(.init(a: first,b: other,n: n,accuracy: Double(equal)/Double(n),grid: phase))
            }
            for i in lo..<hi {
                if a.marks[i].similar(b.marks[i+offset]) {
                    if first < 0 { first = i }; last = i; equal += 1
                } else if last >= 0 && i - last >= 2 {
                    finish(); first = -1; last = -1; equal = 0
                }
            }
            finish()
        }
    }
}
