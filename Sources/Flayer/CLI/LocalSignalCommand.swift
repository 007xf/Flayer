import Foundation

/// Headless adapters. Deliberately accepts literal absolute paths, not source resolvers, URLs or shell commands.
enum LocalSignalCommand {
    private struct BadArguments: LocalizedError {
        let text: String
        var errorDescription: String? { text }
    }
    static func run(_ command: String, _ options: [String:String]) async throws -> [String:Any] {
        func path(_ key: String) throws -> URL {
            guard let p = options[key], p.hasPrefix("/"), !p.contains("\0"), p.utf8.count <= 4096 else {
                throw BadArguments(text:"--\(key) must be an absolute local path.")
            }
            return URL(fileURLWithPath:p)
        }
        let ordinal: Int
        if let raw = options["audio-ordinal"] {
            guard let i = Int(raw), (0..<32).contains(i) else { throw BadArguments(text:"--audio-ordinal must be 0...31.") }
            ordinal = i
        } else { ordinal = 0 }
        if command == "subtitle-sync" {
            guard Set(options.keys).isSubset(of:["input","subtitle","audio-ordinal","confirm","out"]),
                  (options["confirm"] == nil) == (options["out"] == nil) else {
                throw BadArguments(text:"Preview with --input and --subtitle. To export, pass both --confirm PREVIEW_ID and --out NEW.srt.")
            }
            let input = try path("input"), subtitle = try path("subtitle")
            let destination = try options["out"].map { _ in try path("out") }
            let p = try await LocalSubtitleSync.preview(media:input,srt:subtitle,audioOrdinal:ordinal)
            if let token = options["confirm"], let destination {
                guard token == p.approvalID else { throw LocalSignalError.sourceChanged }
                try LocalSubtitleSync.confirm(p,to:destination)
            }
            return ["schemaVersion":1,"approvalID":p.approvalID,"offsetSeconds":p.offsetSeconds,"correlation":p.correlation,
                    "supportingRegions":p.supportingRegions,"exported":destination != nil,
                    "examples":p.examples.map { ["text":$0.text,"oldStart":$0.oldStart,"newStart":$0.newStart] as [String:Any] }]
        }
        let episodeKeys = (1...6).map { "episode-\($0)" }
        guard command == "episode-patterns",
              Set(options.keys).isSubset(of:Set(episodeKeys + ["series","edition","audio-ordinal"])),
              let series = options["series"], let edition = options["edition"] else {
            throw BadArguments(text:"Pass --series, --edition and --episode-1 through --episode-N (three to six local files).")
        }
        let keys = episodeKeys.filter { options[$0] != nil }
        guard (3...6).contains(keys.count), keys == Array(episodeKeys.prefix(keys.count)) else { throw LocalSignalError.invalidEpisodeGroup }
        let episodes = try keys.map { key in
            LocalEpisodePatterns.Episode(episodeID:key,seriesID:series,editionID:edition,file:try path(key),
                                         audioOrdinal:ordinal,hasChapters:false) // The decoder also checks actual container chapters.
        }
        let candidates = try await LocalEpisodePatterns.suggest(episodes)
        return ["schemaVersion":1,"proposalOnly":true,
                "candidates":candidates.map { c in
                    ["region":c.region.rawValue,"agreement":c.agreement,
                     "intervals":c.intervals.mapValues { ["start":$0.start,"end":$0.end] }] as [String:Any]
                }]
    }
}
