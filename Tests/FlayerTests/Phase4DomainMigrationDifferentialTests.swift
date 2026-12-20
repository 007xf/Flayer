import Foundation
import Testing
import FlayerDomainRules
@testable import Flayer

@Suite("Phase 4A: Production VodHLSRendition & VodTVBoxImport migration differential tests")
struct Phase4DomainMigrationDifferentialTests {
    /// Deterministic seeded LCG (Knuth MMIX constants, CLAUDE.md 2.2) with optional `FLAYER_FUZZ_SEED`.
    private struct SeededLCG: RandomNumberGenerator {
        private(set) var state: UInt64

        init(seed: UInt64) { self.state = seed }

        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state
        }

        mutating func nextInt(in range: ClosedRange<Int>) -> Int {
            Int.random(in: range, using: &self)
        }

        mutating func nextBool(probability: Double = 0.5) -> Bool {
            Double.random(in: 0...1, using: &self) < probability
        }
    }

    private static func resolveSeed(default defaultSeed: UInt64) -> UInt64 {
        guard let raw = ProcessInfo.processInfo.environment["FLAYER_FUZZ_SEED"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty
        else { return defaultSeed }
        if raw.hasPrefix("0x") || raw.hasPrefix("0X"),
           let parsed = UInt64(raw.dropFirst(2), radix: 16)
        { return parsed }
        return UInt64(raw, radix: 10) ?? defaultSeed
    }

    private static func hex(_ seed: UInt64) -> String {
        "0x" + String(seed, radix: 16)
    }

    /// Clean pre-migration linear reference oracle matching the original `VodHLSRendition` contract.
    private struct LegacyRenditionOracle {
        let parts: [VodHLSPart]
        let sourceDuration: Double

        func playerTime(for source: Double) -> Double {
            guard !parts.isEmpty, source.isFinite else { return source }
            var offset = 0.0
            for part in parts {
                if source < part.sourceStart + part.duration {
                    return offset + max(0, source - part.sourceStart)
                }
                offset += part.duration
            }
            return offset
        }

        func sourceTime(for player: Double) -> Double {
            guard !parts.isEmpty, player.isFinite else { return player }
            var offset = 0.0
            for part in parts {
                if player < offset + part.duration {
                    return part.sourceStart + max(0, player - offset)
                }
                offset += part.duration
            }
            return sourceDuration
        }
    }

    @Test func emptyRenditionPreservesIdentityIncludingNegativeAndNonFiniteInputs() {
        let rendition = VodHLSRendition(disposition: .unchanged, parts: [], skippedSegments: 0, sourceDuration: 0)
        #expect(rendition.clockRules.adBreaks.isEmpty)

        for value in [-10.0, -0.0, 0.0, 42.5, Double.infinity, -Double.infinity] {
            #expect(rendition.playerTime(for: value) == value)
            #expect(rendition.sourceTime(for: value) == value)
        }
        #expect(rendition.playerTime(for: .nan).isNaN)
        #expect(rendition.sourceTime(for: .nan).isNaN)
    }

    @Test func editedRenditionPreservesNonFiniteNegativeAndPostRollBoundaries() throws {
        // Pre-roll [0, 12), mid-roll [72, 90), post-roll [150, 175).
        let parts: [VodHLSPart] = [
            VodHLSPart(playlist: Data(), duration: 60, sourceStart: 12, firstSequence: 3),
            VodHLSPart(playlist: Data(), duration: 60, sourceStart: 90, firstSequence: 10),
        ]
        let rendition = VodHLSRendition(disposition: .edited, parts: parts, skippedSegments: 7, sourceDuration: 175)
        let oracle = LegacyRenditionOracle(parts: parts, sourceDuration: 175)

        #expect(rendition.clockRules.adBreaks == [
            try #require(VodAdBreakRange(start: 0, end: 12)),
            try #require(VodAdBreakRange(start: 72, end: 90)),
            try #require(VodAdBreakRange(start: 150, end: 175)),
        ])

        // Non-finite values pass through unchanged, matching original VodHLSRendition contract.
        #expect(rendition.playerTime(for: .nan).isNaN)
        #expect(rendition.sourceTime(for: .nan).isNaN)
        #expect(rendition.playerTime(for: .infinity) == .infinity)
        #expect(rendition.playerTime(for: -.infinity) == -.infinity)
        #expect(rendition.sourceTime(for: .infinity) == .infinity)
        #expect(rendition.sourceTime(for: -.infinity) == -.infinity)

        let probes: [Double] = [
            -25, -0.0, 0, 6, 11.999, 12, 42, 71.999, 72, 81, 89.999, 90,
            119.999, 120, 149.999, 150, 160, 175, 250
        ]
        for t in probes {
            #expect(rendition.playerTime(for: t) == oracle.playerTime(for: t), "playerTime mismatch at t=\(t)")
            #expect(rendition.sourceTime(for: t) == oracle.sourceTime(for: t), "sourceTime mismatch at t=\(t)")
        }
    }

    @Test func seededDifferentialComparisonAgainstLegacyOracleAcrossRandomBreakLayouts() {
        let seed = Self.resolveSeed(default: 0x5048_3441_4449_4646)
        var rng = SeededLCG(seed: seed)

        for iter in 0..<400 {
            let partCount = rng.nextInt(in: 1...24)
            var parts: [VodHLSPart] = []
            parts.reserveCapacity(partCount)
            var cursor = rng.nextBool(probability: 0.45) ? Double(rng.nextInt(in: 1...120)) / 4.0 : 0.0
            var seq: Int64 = 1

            for idx in 0..<partCount {
                let dur = Double(rng.nextInt(in: 1...400)) / 4.0
                parts.append(VodHLSPart(playlist: Data(), duration: dur, sourceStart: cursor, firstSequence: seq))
                cursor += dur
                seq += Int64(rng.nextInt(in: 1...6))
                if idx + 1 < partCount {
                    // Mix genuine mid-roll gaps with occasional adjacent (zero-gap) parts.
                    let gap = rng.nextBool(probability: 0.85) ? Double(rng.nextInt(in: 1...160)) / 4.0 : 0.0
                    cursor += gap
                }
            }
            let postRoll = rng.nextBool(probability: 0.4) ? Double(rng.nextInt(in: 1...120)) / 4.0 : 0.0
            let sourceDuration = cursor + postRoll

            let rendition = VodHLSRendition(
                disposition: .edited,
                parts: parts,
                skippedSegments: partCount,
                sourceDuration: sourceDuration
            )
            let oracle = LegacyRenditionOracle(parts: parts, sourceDuration: sourceDuration)

            // Collect exact boundary probes around every part, break, negative, and tail overshoot.
            var probes: [Double] = [-10.0, -0.0, 0.0, sourceDuration, sourceDuration + 25.0]
            var progOffset = 0.0
            for part in parts {
                probes.append(max(0, part.sourceStart - 0.125))
                probes.append(part.sourceStart)
                probes.append(part.sourceStart + part.duration * 0.5)
                probes.append(part.sourceStart + part.duration)
                probes.append(progOffset)
                probes.append(max(0, progOffset - 0.125))
                progOffset += part.duration
                probes.append(progOffset)
            }
            for _ in 0..<15 {
                let randomProbe = Double(rng.nextInt(in: -20...Int(ceil(sourceDuration + 40)) * 4)) / 4.0
                probes.append(randomProbe)
            }

            for probe in probes {
                let actualPlayer = rendition.playerTime(for: probe)
                let expectedPlayer = oracle.playerTime(for: probe)
                #expect(
                    abs(actualPlayer - expectedPlayer) <= 1e-12,
                    "seed=\(Self.hex(seed)) iter=\(iter) probe=\(probe) playerTime actual=\(actualPlayer) expected=\(expectedPlayer)"
                )

                let actualSource = rendition.sourceTime(for: probe)
                let expectedSource = oracle.sourceTime(for: probe)
                #expect(
                    abs(actualSource - expectedSource) <= 1e-12,
                    "seed=\(Self.hex(seed)) iter=\(iter) probe=\(probe) sourceTime actual=\(actualSource) expected=\(expectedSource)"
                )
            }
        }
    }

    @Test func renderedHLSManifestsWithCuesAndExactPathsMatchOracleAndClockRules() throws {
        let origin = try #require(URL(string: "https://stream.example.invalid"))
        let playlistURL = origin.appendingPathComponent("episode/index.m3u8")

        // Build a synthetic HLS VOD manifest with pre-roll ad path, mid-roll CUE-OUT/CUE-IN, and post-roll ad path.
        let manifest = """
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-PLAYLIST-TYPE:VOD
        #EXT-X-TARGETDURATION:10
        #EXT-X-INDEPENDENT-SEGMENTS
        #EXT-X-MEDIA-SEQUENCE:10
        #EXTINF:5.5,
        /ad/pre.ts
        #EXTINF:10.0,
        /prog/01.ts
        #EXTINF:10.0,
        /prog/02.ts
        #EXT-X-CUE-OUT:DURATION=12.5
        #EXTINF:6.0,
        /cue/01.ts
        #EXTINF:6.5,
        /cue/02.ts
        #EXT-X-CUE-IN
        #EXTINF:8.0,
        /prog/03.ts
        #EXTINF:4.0,
        /ad/post.ts
        #EXT-X-ENDLIST
        """

        let rules = try VodHLSRules(
            authorizedOrigin: origin,
            honorTimedCuePairs: true,
            exactAdSegmentPaths: ["/ad/pre.ts", "/ad/post.ts"]
        )
        let rendition = VodHLSEditor.render(Data(manifest.utf8), finalURL: playlistURL, rules: rules)
        #expect(rendition.disposition == .edited)
        #expect(rendition.skippedSegments == 4)
        #expect(rendition.sourceDuration == 50.0)
        #expect(rendition.parts.count == 2)
        #expect(rendition.clockRules.adBreaks == [
            try #require(VodAdBreakRange(start: 0.0, end: 5.5)),
            try #require(VodAdBreakRange(start: 25.5, end: 38.0)),
            try #require(VodAdBreakRange(start: 46.0, end: 50.0)),
        ])

        let oracle = LegacyRenditionOracle(parts: rendition.parts, sourceDuration: rendition.sourceDuration)
        for sample in stride(from: -2.0, through: 55.0, by: 0.5) {
            #expect(abs(rendition.playerTime(for: sample) - oracle.playerTime(for: sample)) <= 1e-12, "playerTime at \(sample)")
            #expect(abs(rendition.sourceTime(for: sample) - oracle.sourceTime(for: sample)) <= 1e-12, "sourceTime at \(sample)")
        }
    }

    @Test func vodTVBoxImportLimitsMatchVodExportRulesExactly() throws {
        #expect(VodTVBoxImport.siteLimit == VodExportRules.siteLimit)
        #expect(VodTVBoxImport.byteLimit == VodExportRules.byteLimit)

        let overBytes = Data(repeating: 0x20, count: VodExportRules.byteLimit + 1)
        #expect(throws: VodSupplyError.tooLarge) {
            _ = try VodTVBoxImport.parse(overBytes)
        }
        #expect(!VodExportRules.isValidSerializedByteCount(overBytes.count))

        let overSites = try JSONSerialization.data(
            withJSONObject: ["sites": Array(repeating: 0, count: VodExportRules.siteLimit + 1)]
        )
        #expect(throws: VodSupplyError.tooManySources) {
            _ = try VodTVBoxImport.parse(overSites)
        }
        #expect(!VodExportRules.isValidSiteCount(VodExportRules.siteLimit + 1))
    }

    @Test func fractionalEXTINFExactCutPointsMatchLegacyOracleBitForBit() {
        // Regression for binary64 (30.0 + 6.2) - 30.0 == 6.200000000000003 cut-point drift:
        // 30.0s pre-roll + 6.2s feature + 30.0s mid-roll + 10.0s feature.
        let parts: [VodHLSPart] = [
            VodHLSPart(playlist: Data(), duration: 6.2, sourceStart: 30.0, firstSequence: 1),
            VodHLSPart(playlist: Data(), duration: 10.0, sourceStart: 66.2, firstSequence: 4),
        ]
        let rendition = VodHLSRendition(disposition: .edited, parts: parts, skippedSegments: 2, sourceDuration: 76.2)
        let oracle = LegacyRenditionOracle(parts: parts, sourceDuration: 76.2)

        #expect(rendition.sourceTime(for: 6.2) == 66.2)
        #expect(oracle.sourceTime(for: 6.2) == 66.2)

        let criticalProbes: [Double] = [
            0.0, 6.2.nextDown, 6.2, 6.2.nextUp,
            16.2.nextDown, 16.2, 16.2.nextUp,
            30.0.nextDown, 30.0, 30.0.nextUp,
            36.2.nextDown, 36.2, 36.2.nextUp,
            66.2.nextDown, 66.2, 66.2.nextUp,
            76.2.nextDown, 76.2, 76.2.nextUp,
        ]
        for probe in criticalProbes {
            #expect(
                rendition.sourceTime(for: probe) == oracle.sourceTime(for: probe),
                "sourceTime bit mismatch at probe=\(probe): got \(rendition.sourceTime(for: probe)), expected \(oracle.sourceTime(for: probe))"
            )
            #expect(
                rendition.playerTime(for: probe) == oracle.playerTime(for: probe),
                "playerTime bit mismatch at probe=\(probe): got \(rendition.playerTime(for: probe)), expected \(oracle.playerTime(for: probe))"
            )
        }

        // Seeded non-dyadic fractional EXTINF durations (0.1, 0.3, 1.2, 2.997, 3.333, 6.2, etc.).
        let seed = Self.resolveSeed(default: 0x4652_4143_4558_5431)
        var rng = SeededLCG(seed: seed)
        let fractionalPool: [Double] = [0.1, 0.2, 0.3, 1.2, 2.997, 3.333, 6.2, 7.1, 10.01, 30.0]

        for iter in 0..<250 {
            let partCount = rng.nextInt(in: 1...12)
            var randParts: [VodHLSPart] = []
            randParts.reserveCapacity(partCount)
            var cursor = rng.nextBool(probability: 0.6) ? fractionalPool[rng.nextInt(in: 0...(fractionalPool.count - 1))] : 0.0
            for idx in 0..<partCount {
                let dur = fractionalPool[rng.nextInt(in: 0...(fractionalPool.count - 1))]
                randParts.append(VodHLSPart(playlist: Data(), duration: dur, sourceStart: cursor, firstSequence: Int64(idx * 3 + 1)))
                cursor = cursor + dur
                if idx + 1 < partCount {
                    let gap = fractionalPool[rng.nextInt(in: 0...(fractionalPool.count - 1))]
                    cursor = cursor + gap
                }
            }
            let postRoll = rng.nextBool(probability: 0.5) ? fractionalPool[rng.nextInt(in: 0...(fractionalPool.count - 1))] : 0.0
            let totalSource = cursor + postRoll

            let randRendition = VodHLSRendition(
                disposition: .edited,
                parts: randParts,
                skippedSegments: partCount,
                sourceDuration: totalSource
            )
            let randOracle = LegacyRenditionOracle(parts: randParts, sourceDuration: totalSource)

            var progOffset = 0.0
            var cutProbes: [Double] = [0.0, totalSource.nextDown, totalSource, totalSource.nextUp]
            for part in randParts {
                let end = part.sourceStart + part.duration
                cutProbes.append(contentsOf: [
                    part.sourceStart.nextDown, part.sourceStart, part.sourceStart.nextUp,
                    end.nextDown, end, end.nextUp,
                    progOffset.nextDown, progOffset, progOffset.nextUp,
                ])
                progOffset += part.duration
                cutProbes.append(contentsOf: [progOffset.nextDown, progOffset, progOffset.nextUp])
            }

            for probe in cutProbes {
                let actualSrc = randRendition.sourceTime(for: probe)
                let expectedSrc = randOracle.sourceTime(for: probe)
                #expect(
                    actualSrc == expectedSrc,
                    "seed=\(Self.hex(seed)) iter=\(iter) probe=\(probe) sourceTime actual=\(actualSrc) expected=\(expectedSrc)"
                )

                let actualPl = randRendition.playerTime(for: probe)
                let expectedPl = randOracle.playerTime(for: probe)
                #expect(
                    actualPl == expectedPl,
                    "seed=\(Self.hex(seed)) iter=\(iter) probe=\(probe) playerTime actual=\(actualPl) expected=\(expectedPl)"
                )
            }
        }
    }

    @Test func realRenderedFractionalPlaylistsMatchLegacyOracleBitForBit() throws {
        let origin = try #require(URL(string: "https://hls-fractional.example.invalid"))
        let playlistURL = origin.appendingPathComponent("show/index.m3u8")

        // Build a real multi-segment fractional HLS VOD manifest:
        // - 30.0s pre-roll ad
        // - 100 x 0.1s + 6.2s feature segments (Part 0)
        // - 30.0s mid-roll ad (CUE-OUT/CUE-IN)
        // - 3.333333s + 0.3s + 2.997s feature segments (Part 1)
        // - 0.3s mid-roll ad (exact path)
        // - 10.0s + 0.1s feature segments (Part 2)
        // - 1.2s post-roll ad
        var lines: [String] = [
            "#EXTM3U",
            "#EXT-X-VERSION:3",
            "#EXT-X-PLAYLIST-TYPE:VOD",
            "#EXT-X-TARGETDURATION:30",
            "#EXT-X-INDEPENDENT-SEGMENTS",
            "#EXT-X-MEDIA-SEQUENCE:1",
            "#EXTINF:30.0,",
            "/ad/pre.ts",
        ]
        for idx in 0..<100 {
            lines.append("#EXTINF:0.1,")
            lines.append("/prog/p0_\(idx).ts")
        }
        lines.append("#EXTINF:6.2,")
        lines.append("/prog/p0_tail.ts")
        lines.append("#EXT-X-CUE-OUT:DURATION=30.0")
        lines.append("#EXTINF:15.0,")
        lines.append("/cue/mid_a.ts")
        lines.append("#EXTINF:15.0,")
        lines.append("/cue/mid_b.ts")
        lines.append("#EXT-X-CUE-IN")
        lines.append("#EXTINF:3.333333,")
        lines.append("/prog/p1_a.ts")
        lines.append("#EXTINF:0.3,")
        lines.append("/prog/p1_b.ts")
        lines.append("#EXTINF:2.997,")
        lines.append("/prog/p1_c.ts")
        lines.append("#EXTINF:0.3,")
        lines.append("/ad/mid_tiny.ts")
        lines.append("#EXTINF:10.0,")
        lines.append("/prog/p2_a.ts")
        lines.append("#EXTINF:0.1,")
        lines.append("/prog/p2_b.ts")
        lines.append("#EXTINF:1.2,")
        lines.append("/ad/post.ts")
        lines.append("#EXT-X-ENDLIST")

        let rules = try VodHLSRules(
            authorizedOrigin: origin,
            honorTimedCuePairs: true,
            exactAdSegmentPaths: ["/ad/pre.ts", "/ad/mid_tiny.ts", "/ad/post.ts"]
        )
        let manifest = lines.joined(separator: "\n")
        let rendition = VodHLSEditor.render(Data(manifest.utf8), finalURL: playlistURL, rules: rules)
        #expect(rendition.disposition == .edited)
        #expect(rendition.parts.count == 3)
        #expect(rendition.skippedSegments == 5)

        let oracle = LegacyRenditionOracle(parts: rendition.parts, sourceDuration: rendition.sourceDuration)

        var probes: [Double] = [
            -10.0, -0.0, 0.0,
            rendition.sourceDuration.nextDown, rendition.sourceDuration, rendition.sourceDuration.nextUp,
            rendition.sourceDuration + 15.0,
        ]
        var progOffset = 0.0
        for part in rendition.parts {
            let end = part.sourceStart + part.duration
            let midSource = part.sourceStart + part.duration * 0.5
            let midProg = progOffset + part.duration * 0.5
            probes.append(contentsOf: [
                part.sourceStart.nextDown, part.sourceStart, part.sourceStart.nextUp,
                midSource,
                end.nextDown, end, end.nextUp,
                progOffset.nextDown, progOffset, progOffset.nextUp,
                midProg,
            ])
            progOffset += part.duration
            probes.append(contentsOf: [progOffset.nextDown, progOffset, progOffset.nextUp])
        }
        probes.append(progOffset + 5.0)

        for probe in probes {
            #expect(
                rendition.playerTime(for: probe) == oracle.playerTime(for: probe),
                "rendered fractional playerTime bit mismatch at probe=\(probe): got \(rendition.playerTime(for: probe)), expected \(oracle.playerTime(for: probe))"
            )
            #expect(
                rendition.sourceTime(for: probe) == oracle.sourceTime(for: probe),
                "rendered fractional sourceTime bit mismatch at probe=\(probe): got \(rendition.sourceTime(for: probe)), expected \(oracle.sourceTime(for: probe))"
            )
        }
    }

    @Test func renderedPlaylistWithNonResolvableBinary64CutGapFailsClosedAsAmbiguous() throws {
        let origin = try #require(URL(string: "https://hls-drift.example.invalid"))
        let playlistURL = origin.appendingPathComponent("drift/index.m3u8")

        // Cumulative 0.1s addition starting at 50000.0 drifts ~2.91e-10s below (50000.0 + sum(0.1)),
        // so an excluded 1e-11s ad between Part 0 and Part 1 yields prev.sourceStart + prev.duration >= next.sourceStart.
        // VodHLSEditor.render must reject this non-resolvable cut boundary as `.ambiguous` (fail-closed).
        var lines: [String] = [
            "#EXTM3U",
            "#EXT-X-VERSION:3",
            "#EXT-X-PLAYLIST-TYPE:VOD",
            "#EXT-X-TARGETDURATION:50000",
            "#EXT-X-INDEPENDENT-SEGMENTS",
            "#EXT-X-MEDIA-SEQUENCE:1",
            "#EXTINF:50000.0,",
            "/ad/pre_large.ts",
        ]
        for idx in 0..<200 {
            lines.append("#EXTINF:0.1,")
            lines.append("/prog/a_\(idx).ts")
        }
        lines.append("#EXTINF:0.00000000001,")
        lines.append("/ad/unresolvable_gap.ts")
        lines.append("#EXTINF:5.0,")
        lines.append("/prog/b_0.ts")
        lines.append("#EXT-X-ENDLIST")

        let rules = try VodHLSRules(
            authorizedOrigin: origin,
            honorTimedCuePairs: false,
            exactAdSegmentPaths: ["/ad/pre_large.ts", "/ad/unresolvable_gap.ts"]
        )
        let rendition = VodHLSEditor.render(Data(lines.joined(separator: "\n").utf8), finalURL: playlistURL, rules: rules)
        #expect(rendition.disposition == .ambiguous)
        #expect(rendition.parts.isEmpty)
        #expect(rendition.skippedSegments == 0)
    }
}
