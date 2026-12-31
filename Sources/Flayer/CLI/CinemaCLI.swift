import Foundation

/// Headless CLI for offline verification and scripting of Private Cinema (`Flayer backend cinema <action> ...`).
/// Always operates on an explicit `--db <sqlite-path>` and never touches the user's real history or preferences.
@MainActor
enum CinemaCommand {
    enum Error: LocalizedError {
        case usage(String)
        var errorDescription: String? {
            switch self { case .usage(let text): return text }
        }
    }

    /// Distinct non-zero exit code returned for partial scans (distinct from 0 ok, 1 error, 2 usage, 130 cancelled).
    static let partialScanExitCode: Int32 = 3

    static func run(_ args: [String], resolver: CinemaVolumeResolver = .init()) async throws -> [String: Any] {
        try await execute(args, resolver: resolver).output
    }

    static func execute(_ args: [String], resolver: CinemaVolumeResolver = .init()) async throws -> (output: [String: Any], exitCode: Int32) {
        guard let action = args.first else {
            throw Error.usage("Missing cinema subcommand. Expected: sources | add-folder | remove-source | scan | shelves | exclude | restore | summary")
        }
        let options = try parse(Array(args.dropFirst()))
        try validate(action, options)
        let dbPath = try required("db", options)
        let dbURL = URL(fileURLWithPath: dbPath)
        let store: CinemaStore
        if ["sources", "shelves", "summary"].contains(action) {
            store = try readStore(at: dbURL, resolver: resolver)
        } else {
            try FileManager.default.createDirectory(at: dbURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            store = try CinemaStore(path: dbURL.path, volumeResolver: resolver)
        }
        let scanner = CinemaScanner(volumeResolver: resolver)

        switch action {
        case "sources":
            let sources = try store.sources()
            return ([
                "ok": true,
                "count": sources.count,
                "sources": sources.map(sourceJSON)
            ], 0)

        case "add-folder":
            let path = try required("path", options)
            let folderURL = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
            var source = try resolver.source(for: folderURL)
            if let name = options["name"], let safe = CinemaMetadata.text(name), !safe.isEmpty {
                source.name = safe
            }
            source = try store.upsertSource(source)
            var scannedCount = 0
            if options["scan"] != "no" {
                let baseline = try store.scanSnapshot(for: source)
                let scan = try await scanner.scan(baseline)
                let committed = try store.commit(scan, for: baseline, requiringUnchangedScan: true)
                scannedCount = scan.entries.count
                if scan.isPartial {
                    return ([
                        "ok": true,
                        "partial": true,
                        "source": sourceJSON(source),
                        "scannedEntries": scannedCount,
                        "missedFolders": scan.missedFolderCount,
                        "keptEntries": committed.keptEntries,
                        "reasons": reasonCounts(scan.missedPaths)
                    ], Self.partialScanExitCode)
                }
            }
            return ([
                "ok": true,
                "source": sourceJSON(source),
                "scannedEntries": scannedCount
            ], 0)

        case "remove-source":
            let id = try required("source", options)
            try store.removeSource(id: id)
            return (["ok": true, "removedSourceID": id], 0)

        case "scan":
            let all = try store.sources()
            let targets: [CinemaSource]
            if let sourceID = options["source"] {
                guard let hit = all.first(where: { $0.id == sourceID }) else {
                    throw Error.usage("Unknown cinema source id: \(sourceID)")
                }
                targets = [hit]
            } else {
                targets = all
            }
            var scanned: [[String: Any]] = []
            var anyPartial = false
            var totalReasons: [String: Int] = [:]
            for source in targets {
                let baseline = try store.scanSnapshot(for: source)
                let scan = try await scanner.scan(baseline)
                let committed = try store.commit(scan, for: baseline, requiringUnchangedScan: true)
                var row: [String: Any] = [
                    "sourceID": source.id,
                    "name": source.name,
                    "entries": scan.entries.count
                ]
                if scan.isPartial {
                    anyPartial = true
                    let reasons = reasonCounts(scan.missedPaths)
                    row["partial"] = true
                    row["missedFolders"] = scan.missedFolderCount
                    row["keptEntries"] = committed.keptEntries
                    row["reasons"] = reasons
                    for (key, value) in reasons { totalReasons[key, default: 0] += value }
                }
                scanned.append(row)
            }
            var payload: [String: Any] = ["ok": true, "scanned": scanned]
            if anyPartial {
                payload["partial"] = true
                payload["reasons"] = totalReasons
            }
            return (payload, anyPartial ? Self.partialScanExitCode : 0)

        case "exclude":
            let entryID = try required("entry", options)
            // Exclude is reversible, even for a manually curated entry.
            try store.exclude(entryID: entryID)
            return (["ok": true, "excludedEntryID": entryID], 0)

        case "restore":
            if options["all"] == "yes" {
                try store.restoreAllExcluded()
                return (["ok": true, "restoredAll": true], 0)
            }
            let entryID = try required("entry", options)
            try store.restoreExcluded(entryID: entryID)
            return (["ok": true, "restoredEntryID": entryID], 0)

        case "shelves":
            let persistHistory = options["history"] != "off"
            let input = try store.loadCatalog(persistHistory: persistHistory)
            var filter = CinemaFilter()
            if let q = options["query"] { filter.query = q }
            if let cat = options["category"], let parsed = CinemaMediaCategory(rawValue: cat) {
                filter.category = parsed
            }
            if let sort = options["sort"], let parsed = CinemaSortOrder(rawValue: sort) {
                filter.sortOrder = parsed
            }
            let snapshot = CinemaCatalogBuilder.build(input, filter: filter, persistHistory: persistHistory)
            return ([
                "ok": true,
                "titleCount": snapshot.allTitles.count,
                "heroCount": snapshot.heroCandidates.count,
                "continueWatchingCount": snapshot.continueWatching.count,
                "shelves": snapshot.shelves.map { shelf -> [String: Any] in
                    [
                        "id": shelf.id,
                        "title": shelf.title,
                        "count": shelf.titles.count,
                        "titles": shelf.titles.map(titleJSON)
                    ]
                },
                "allTitles": snapshot.allTitles.map(titleJSON)
            ], 0)

        case "summary":
            let persistHistory = options["history"] != "off"
            let input = try store.loadCatalog(persistHistory: persistHistory)
            let snapshot = CinemaCatalogBuilder.build(input, persistHistory: persistHistory)
            var byCategory: [String: Int] = [:]
            for title in snapshot.allTitles {
                byCategory[title.category.rawValue, default: 0] += 1
            }
            return ([
                "ok": true,
                "sourceCount": input.sources.count,
                "entryCount": input.entries.count,
                "titleCount": snapshot.allTitles.count,
                "excludedCount": input.excludedIDs.count,
                "shelfCount": snapshot.shelves.count,
                "heroCount": snapshot.heroCandidates.count,
                "categories": byCategory
            ], 0)

        default:
            throw Error.usage("Unknown cinema subcommand '\(action)'.")
        }
    }

    private static func reasonCounts(_ missedPaths: [CinemaMissedPath]) -> [String: Int] {
        var counts: [String: Int] = [:]
        for item in missedPaths { counts[item.reason.rawValue, default: 0] += 1 }
        return counts
    }

    // Preserve empty results for a fresh path or a pre-cinema library without creating
    // directories or migrating the caller's database. Never hide a damaged/unreadable DB.
    private static func readStore(at url: URL, resolver: CinemaVolumeResolver) throws -> CinemaStore {
        do {
            _ = try FileManager.default.attributesOfItem(atPath: url.path)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return try CinemaStore(path: ":memory:", volumeResolver: resolver)
        }
        let db = try SQLiteDatabase(path: url.path, readOnly: true)
        let hasCinema = try db.scalarInt("""
            SELECT 1 FROM sqlite_master WHERE type='table' AND name COLLATE NOCASE IN
                ('cinema_source','cinema_entry','cinema_exclusion','cinema_title_pref') LIMIT 1
            """)
        guard hasCinema != nil else { return try CinemaStore(path: ":memory:", volumeResolver: resolver) }
        return try CinemaStore(database: db, volumeResolver: resolver)
    }

    private static func sourceJSON(_ source: CinemaSource) -> [String: Any] {
        [
            "id": source.id,
            "kind": source.kind.rawValue,
            "name": source.name,
            "isOnline": source.isOnline,
            "hasVolumeUUID": source.volumeUUID != nil
        ]
    }

    private static func titleJSON(_ title: CinemaTitle) -> [String: Any] {
        var obj: [String: Any] = [
            "id": title.id,
            "title": title.title,
            "category": title.category.rawValue,
            "genres": title.genres.map(\.rawValue),
            "badges": title.badges,
            "isAvailable": title.isAvailable,
            "inMyList": title.inMyList,
            "episodeCount": title.episodeCount,
            "entryCount": title.entries.count,
            "entryIDs": title.entries.map(\.id),
            "alternateSourceCount": title.alternateSources.count,
            "hasHomeTitleBridge": title.asHomeTitle() != nil
        ]
        if let year = title.year { obj["year"] = year }
        if let progress = title.watchProgress { obj["watchProgress"] = progress }
        if !title.memberFilms.isEmpty { obj["memberFilmCount"] = title.memberFilms.count }
        return obj
    }

    private static func required(_ key: String, _ options: [String: String]) throws -> String {
        guard let value = options[key], !value.isEmpty else {
            throw Error.usage("Missing --\(key).")
        }
        return value
    }

    /// Reject typos before creating a directory, migrating SQLite or accidentally
    /// broadening a targeted scan into a scan of every source.
    private static func validate(_ action: String, _ options: [String: String]) throws {
        let allowed: Set<String>
        switch action {
        case "sources": allowed = []
        case "add-folder":
            allowed = ["path", "name", "scan"]
            _ = try required("path", options)
        case "remove-source":
            allowed = ["source"]
            _ = try required("source", options)
        case "scan": allowed = ["source"]
        case "exclude":
            allowed = ["entry"]
            _ = try required("entry", options)
        case "restore":
            allowed = ["entry", "all"]
            guard (options["all"] == "yes") != (options["entry"] != nil) else {
                throw Error.usage("Specify either --entry ID or --all yes.")
            }
        case "shelves": allowed = ["query", "category", "sort", "history"]
        case "summary": allowed = ["history"]
        default: throw Error.usage("Unknown cinema subcommand.")
        }
        guard options.keys.allSatisfy({ $0 == "db" || allowed.contains($0) }),
              options["scan"].map({ ["yes", "no"].contains($0) }) ?? true,
              options["all"].map({ ["yes", "no"].contains($0) }) ?? true,
              options["history"].map({ ["on", "off"].contains($0) }) ?? true,
              options["category"].map({ CinemaMediaCategory(rawValue: $0) != nil }) ?? true,
              options["sort"].map({ CinemaSortOrder(rawValue: $0) != nil }) ?? true,
              options["source"].map(CinemaPath.identifier) ?? true,
              options["entry"].map(CinemaPath.identifier) ?? true else {
            throw Error.usage("Invalid cinema option or value.")
        }
    }

    private static func parse(_ args: [String]) throws -> [String: String] {
        var result: [String: String] = [:]
        var index = 0
        while index < args.count {
            guard args[index].hasPrefix("--"), index + 1 < args.count, !args[index + 1].hasPrefix("--") else {
                throw Error.usage("Cinema options must use --name value pairs.")
            }
            let key = String(args[index].dropFirst(2))
            guard result[key] == nil else { throw Error.usage("Duplicate option --\(key).") }
            result[key] = args[index + 1]
            index += 2
        }
        return result
    }
}
