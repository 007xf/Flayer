import CoreFoundation
import Foundation

/// First-party metadata only. No cookies, user token, source URL, automatic search or arbitrary host/input.
enum VodBangumiCharts {
    static func fetch(
        _ kind: VodChartKind, queue: ArtworkRequestQueue,
        permitted: @escaping @Sendable () async -> Bool
    ) async throws -> [VodChartEntry] {
        let api = ArtworkService.bangumi
        let request: ArtworkHTTPRequest
        let headers = ["User-Agent": OnlineArtworkService.userAgent, "Accept": "application/json"]
        switch kind {
        case .calendar:
            guard let url = ArtworkURL.make(host: api.apiHost, path: "/calendar") else { throw VodFollowError.invalidInput }
            request = ArtworkHTTPRequest(service: api, url: url, headers: headers, followsRedirects: false, priority: .interactive)
        case .popular:
            guard let url = ArtworkURL.make(host: api.apiHost, path: "/v0/search/subjects", query: [("limit", "30"), ("offset", "0")])
            else { throw VodFollowError.invalidInput }
            var post = headers
            post["Content-Type"] = "application/json"
            let options: [String: Any] = ["keyword": "", "sort": "heat", "filter": ["type": [2], "nsfw": false] as [String: Any]]
            request = ArtworkHTTPRequest(
                service: api, url: url, method: "POST", headers: post, body: try JSONSerialization.data(withJSONObject: options),
                followsRedirects: false, priority: .interactive)
        }
        guard await permitted() else { throw VodFollowError.stale }
        let response = try await queue.send(request, maySend: permitted)
        guard (200...299).contains(response.status), response.body.count <= 2_097_152 else { throw VodFollowError.unavailable }
        return try parse(response.body, kind: kind)
    }
    private static func number(_ value: Any?) -> Double? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { return nil }
        return n.doubleValue
    }

    static func parse(_ data: Data, kind: VodChartKind) throws -> [VodChartEntry] {
        guard data.count <= 2_097_152 else { throw VodFollowError.limit }
        guard let object = try? JSONSerialization.jsonObject(with: data) else { throw VodFollowError.unavailable }
        var result: [VodChartEntry] = []
        var seen: Set<String> = []
        func add(_ row: [String: Any], _ day: Int?) {
            guard let id = row["id"] as? Int, id > 0, row["type"] as? Int == 2, (row["nsfw"] as? Bool) != true,
                let title = VodFollowState.plain((row["name_cn"] as? String) ?? "")
                    ?? VodFollowState.plain((row["name"] as? String) ?? ""),
                seen.insert("\(day ?? 0):\(id)").inserted
            else { return }
            let original = VodFollowState.plain((row["name"] as? String) ?? "") ?? title
            let date = (row["date"] as? String) ?? (row["air_date"] as? String)
            let year = date.flatMap { Int($0.prefix(4)) }.flatMap { (1900...2200).contains($0) ? $0 : nil }
            var entry = VodChartEntry(id: id, title: title, originalTitle: original, year: year, weekday: day)
            if let images = row["images"] as? [String: Any] {
                for size in ["large", "common", "medium", "small", "grid"] {
                    guard let path = images[size] as? String,
                        let url = ArtworkNetworkPolicy.imageURL(from: path, service: .bangumi) else { continue }
                    entry.posterURL = url
                    break
                }
            }
            let rating = row["rating"] as? [String: Any]
            if let score = number(rating?["score"]) ?? number(row["score"]), (0...10).contains(score) {
                entry.score = score
            }
            // Calendar and search use different containers. Never invent a rank from the array offset.
            if let value = number(row["rank"]) ?? number(rating?["rank"]), let rank = Int(exactly: value), rank > 0 {
                entry.rank = rank
            }
            result.append(entry)
        }
        switch kind {
        case .calendar:
            guard let groups = object as? [[String: Any]] else { throw VodFollowError.unavailable }
            for g in groups.prefix(14) {
                guard let d = (g["weekday"] as? [String: Any])?["id"] as? Int, (1...7).contains(d),
                    let rows = g["items"] as? [[String: Any]]
                else { continue }
                for r in rows.prefix(100) { add(r, d) }
            }
        case .popular:
            guard let rows = (object as? [String: Any])?["data"] as? [[String: Any]] else { throw VodFollowError.unavailable }
            for r in rows.prefix(30) { add(r, nil) }
        }
        return result
    }
}
