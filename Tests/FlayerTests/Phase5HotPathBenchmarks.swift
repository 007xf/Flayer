import Foundation
import Testing
import FlayerDomainRules
@testable import Flayer

@Suite("Phase 5: Deterministic hot-path micro-benchmarks")
struct Phase5HotPathBenchmarks {
    private static func milliseconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) * 1_000.0 + Double(components.attoseconds) / 1e15
    }

    private static func formatReport(name: String, iterations: Int, elapsed: Duration) -> String {
        let totalMs = milliseconds(elapsed)
        let perIterMs = totalMs / Double(max(1, iterations))
        let perIterUs = perIterMs * 1_000.0
        return String(
            format: "[BENCH] %-48s iters=%-5d total=%8.3f ms  per_iter=%8.5f ms (%7.2f us)",
            (name as NSString).utf8String ?? "",
            iterations,
            totalMs,
            perIterMs,
            perIterUs
        )
    }

    private static func withTempDirectory(_ body: (URL) throws -> Void) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("Flayer-bench-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        try body(root)
    }

    @Test func mediaTitleParserAcross500DiverseAndAdversarialFilenames() {
        let longAdversarialBrackets = String(repeating: "[TAG]", count: 60) + " Long.Archive.Show.S02E14.2160p.WEB-DL.DDP5.1.H265.mkv"
        let longAdversarialDots = String(repeating: "segment.", count: 120) + "2025.1080p.BluRay.x264.mp4"
        let templates: [String] = [
            "/media/library/Films/Dune.Part.Two.2024.2160p.BluRay.REMUX.HEVC.DTS-HD.MA.mkv",
            "/media/library/Series/Severance/Season 02/Severance.S02E05.1080p.WEB-DL.DDP5.1.H264.mkv",
            "/nas/anime/【字幕組】進擊的巨人 第 01 集 [1080p][HEVC][CHS_JPN].mp4",
            "/nas/drama/庆余年.第二季.EP12.4K.HDR.60fps.mkv",
            "/archive/movies/Spirited.Away.(2001).[1080p.BD.FLAC].mkv",
            "/archive/specials/Show.Name.S00E08.5.OVA.1080p.mkv",
            "/media/audio/Album.2023/01 - Opening Theme (Remastered).flac",
            "/media/misc/IMG_20260412_193011.mov",
            "/media/adversarial/" + longAdversarialBrackets,
            "/media/adversarial/" + longAdversarialDots,
        ]

        var corpus: [String] = []
        corpus.reserveCapacity(500)
        for index in 0..<500 {
            let base = templates[index % templates.count]
            if index < templates.count {
                corpus.append(base)
            } else {
                corpus.append(base.replacingOccurrences(of: "01", with: String(format: "%02d", (index % 99) + 1)))
            }
        }

        // Warm one pass before timing so one-time static tables are initialized.
        _ = MediaTitleParser.parse(path: corpus[0], maxYear: 2026)

        let clock = ContinuousClock()
        var nonEmptyCount = 0
        let elapsed = clock.measure {
            for path in corpus {
                let parsed = MediaTitleParser.parse(path: path, maxYear: 2026)
                if !parsed.title.isEmpty {
                    nonEmptyCount += 1
                }
            }
        }

        #expect(nonEmptyCount > 400)
        print(Self.formatReport(name: "MediaTitleParser.parse(500 diverse+adversarial)", iterations: corpus.count, elapsed: elapsed))
    }

    @Test func flayerDomainRulesVodClockAndTitleNormalization5000Iterations() throws {
        var breaks: [VodAdBreakRange] = []
        breaks.reserveCapacity(12)
        for index in 0..<12 {
            let start = Double(index * 180 + 120)
            let end = Double(index * 180 + 135)
            breaks.append(try #require(VodAdBreakRange(start: start, end: end)))
        }
        let clockRules = VodClockRules(adBreaks: breaks)
        let sampleTitles = [
            "  【官方字幕組】　進擊的巨人 （ ２０２４ ） ［ 1080P ］  ",
            "  -  第 ０１ 集  -  ",
            "../../etc/passwd\u{202E}hidden..clip:2025.mkv",
            "[Fansub] Café Amélie (2001) [BluRay][HEVC]",
            String(repeating: "[", count: 64) + "Nested" + String(repeating: "]", count: 64) + " Final Title",
        ]

        let clock = ContinuousClock()
        let iterations = 5_000

        var checksum = 0.0
        let clockElapsed = clock.measure {
            for idx in 0..<iterations {
                let source = Double(idx % 2_400) + 0.25
                let prog = clockRules.programmeTime(forSourceTime: source)
                let back = clockRules.sourceTime(forProgrammeTime: prog)
                checksum += back - prog
            }
        }
        #expect(checksum.isFinite && checksum >= 0)

        var normalizedBytes = 0
        let titleElapsed = clock.measure {
            for idx in 0..<iterations {
                let raw = sampleTitles[idx % sampleTitles.count]
                let key = TitleNormalizationRules.canonicalMatchingKey(raw)
                let seg = TitleNormalizationRules.sanitizePathSegment(raw)
                normalizedBytes += key.utf8.count + seg.utf8.count
            }
        }
        #expect(normalizedBytes > 0)

        print(Self.formatReport(name: "VodClockRules(bidirectional pair)", iterations: iterations, elapsed: clockElapsed))
        print(Self.formatReport(name: "TitleNormalizationRules(key+pathSegment)", iterations: iterations, elapsed: titleElapsed))
    }

    @Test func sqliteDatabaseBatchInsertAndIndexedLookup1000Rows() throws {
        try Self.withTempDirectory { root in
            let dbPath = root.appendingPathComponent("bench.sqlite").path
            let db = try SQLiteDatabase(path: dbPath)
            defer { db.close() }

            try db.execute("""
                CREATE TABLE media_items (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    path TEXT NOT NULL UNIQUE,
                    title TEXT NOT NULL,
                    position REAL NOT NULL,
                    duration REAL NOT NULL,
                    updated_at REAL NOT NULL
                );
                CREATE INDEX idx_media_items_title ON media_items(title);
                """)

            let rowCount = 1_000
            let clock = ContinuousClock()

            let insertElapsed = try clock.measure {
                try db.transaction {
                    let stmt = try db.prepare(
                        "INSERT INTO media_items (path, title, position, duration, updated_at) VALUES (?, ?, ?, ?, ?);"
                    )
                    for idx in 0..<rowCount {
                        try stmt.bind([
                            .text("/media/archive/series-\(idx / 20)/ep-\(idx).mkv"),
                            .text("Archive Series \(idx / 20)"),
                            .real(Double(idx % 1_800)),
                            .real(2_400.0),
                            .real(1_700_000_000.0 + Double(idx)),
                        ])
                        _ = try stmt.step()
                    }
                }
            }

            let count = try db.scalarInt("SELECT COUNT(*) FROM media_items;")
            #expect(count == Int64(rowCount))

            var hits = 0
            let lookupStmt = try db.prepare("SELECT id, position FROM media_items WHERE path = ?;")
            let preparedLookupElapsed = try clock.measure {
                for idx in 0..<rowCount {
                    try lookupStmt.bind([.text("/media/archive/series-\(idx / 20)/ep-\(idx).mkv")])
                    if try lookupStmt.step() {
                        if lookupStmt.value(at: 0).intValue != nil {
                            hits += 1
                        }
                    }
                }
            }
            #expect(hits == rowCount)

            var queryHits = 0
            let queryLookupElapsed = try clock.measure {
                for idx in 0..<rowCount {
                    let rows = try db.query(
                        "SELECT id, position FROM media_items WHERE path = ?;",
                        [.text("/media/archive/series-\(idx / 20)/ep-\(idx).mkv")]
                    )
                    if rows.count == 1 {
                        queryHits += 1
                    }
                }
            }
            #expect(queryHits == rowCount)

            print(Self.formatReport(name: "SQLiteDatabase batch insert (1000 rows, tx)", iterations: rowCount, elapsed: insertElapsed))
            print(Self.formatReport(name: "SQLiteDatabase indexed lookup (prepared)", iterations: rowCount, elapsed: preparedLookupElapsed))
            print(Self.formatReport(name: "SQLiteDatabase indexed lookup (db.query)", iterations: rowCount, elapsed: queryLookupElapsed))
        }
    }

    @MainActor
    @Test func flayerPreferencesStoreAtomicSaveAndLoadCycle() throws {
        try Self.withTempDirectory { root in
            let fileURL = root.appendingPathComponent("preferences.json")
            let store = FlayerPreferencesStore(
                fileURL: fileURL,
                mediaServerTokens: MemoryMediaServerTokenStore([:]),
                endMediaServerSession: { _, _, _ in }
            )

            let cycles = 50
            let clock = ContinuousClock()
            var loadedCount = 0

            let elapsed = clock.measure {
                for idx in 0..<cycles {
                    store.value.autoplay = (idx % 2 == 0)
                    let reloaded = FlayerPreferencesPersistence.load(at: fileURL)
                    if reloaded.autoplay == (idx % 2 == 0) {
                        loadedCount += 1
                    }
                }
            }

            #expect(loadedCount == cycles)
            print(Self.formatReport(name: "FlayerPreferencesStore atomic save+load cycle", iterations: cycles, elapsed: elapsed))
        }
    }
}
