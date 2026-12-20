import Foundation

/// Errors raised by `VodCMSClient`. Never contain a URL, host, query, or response text.
public enum VodClientError: Error, Equatable, Hashable, Sendable, LocalizedError {
    case timeout
    case unreachable
    case redirectRefused
    case tooLarge
    case httpStatus(Int)
    case unsupportedXML
    case unsupportedEndpoint
    case invalidJSON

    public var errorDescription: String? {
        switch self {
        case .timeout: return FL("网络请求超时")
        case .unreachable: return FL("网络连接失败")
        case .redirectRefused: return FL("服务器把请求转到了不被允许的地址")
        case .tooLarge: return FL("下载内容超过允许的大小")
        case .httpStatus: return FL("影视源暂时无法访问")
        case .unsupportedXML, .unsupportedEndpoint: return FL("这个地址不是支持的接口")
        case .invalidJSON: return FL("返回内容看不懂")
        }
    }
}

/// Result of testing a configured VOD source in the source manager.
public enum VodSourceTestResult: Equatable, Sendable {
    case reachable(latencyMs: Int)
    case unsupportedEndpoint
    case invalidResponse
    case timeout
    case unreachable
}

/// Failure preserves routing policy diagnostics. Success carries the traditional probe outcome,
/// which can itself be a transport failure, timeout, or malformed response.
public typealias VodConnectionTestReport = Result<VodSourceTestResult, VodNetworkPolicyError>

/// One item decoded from a MacCMS v10 JSON response (`ac=videolist` or `ac=detail`).
public struct VodCMSItem: Equatable, Hashable, Sendable {
    public var vodID: String
    public var name: String
    public var typeName: String?
    public var typeID: Int?
    public var genres: String?
    var importedPublicSource = false
    var markedAdultCategory = false
    public var posterURL: URL?
    public var year: Int?
    public var remarks: String?
    public var area: String?
    public var language: String?
    public var actors: String?
    public var director: String?
    public var overview: String?
    public var playFrom: String?
    public var playURL: String?
    public var updatedTime: String?

    public init(vodID: String, name: String, typeName: String? = nil, posterURL: URL? = nil,
                year: Int? = nil, remarks: String? = nil, area: String? = nil, language: String? = nil,
                actors: String? = nil, director: String? = nil, overview: String? = nil,
                playFrom: String? = nil, playURL: String? = nil, updatedTime: String? = nil) {
        self.vodID = vodID
        self.name = name
        self.typeName = typeName
        self.posterURL = posterURL
        self.year = year
        self.remarks = remarks
        self.area = area
        self.language = language
        self.actors = actors
        self.director = director
        self.overview = overview
        self.playFrom = playFrom
        self.playURL = playURL
        self.updatedTime = updatedTime
    }

    public var hasPlayList: Bool {
        !(playURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    public var parsedLines: [VodPlayLine] {
        let lines = VodPlaylistParser.parse(playFrom: playFrom, playURL: playURL)
        guard importedPublicSource else { return lines }
        return lines.compactMap { line in
            var clean = line
            clean.episodes = line.episodes.filter { (try? LiveURLPolicy.validatedURL($0.streamURL.absoluteString)) != nil }
            return clean.episodes.isEmpty ? nil : clean
        }
    }
}

/// One page decoded from a MacCMS v10 JSON response.
public struct VodCMSPage: Equatable, Sendable {
    public var page: Int
    public var pageCount: Int
    public var limit: Int
    public var total: Int
    public var items: [VodCMSItem]
    public var categories: [VodSourceCategory] = []
    /// Search-local provenance only; a provider cannot set this through its response.
    var isVariantMatch = false

    public var hasMore: Bool { page < pageCount }

    public init(page: Int, pageCount: Int, limit: Int, total: Int, items: [VodCMSItem]) {
        self.page = page
        self.pageCount = pageCount
        self.limit = limit
        self.total = total
        self.items = items
    }
}

/// HTTP client for MacCMS v10 JSON endpoints.
///
/// Supports these GET operations against the user-configured host:
/// - `<baseURL>/api.php/provide/vod/?ac=videolist&wd=<query>&pg=<n>`
/// - `<baseURL>/api.php/provide/vod/?ac=detail&ids=<ids>`
///
/// Built on `BoundedHTTPTransfer` with a hardened ephemeral configuration (no cookies, no cache, no
/// credential storage), same-origin redirects only, a 4 MiB body cap, an 8 s timeout, and a fixed
/// generic User-Agent. Errors never expose URLs or response text.
public struct VodCMSClient: Sendable {
    public static let defaultTimeout: TimeInterval = 8
    public static let defaultMaxBytes: Int = 4 * 1024 * 1024
    public static let defaultMaxRedirects: Int = 3
    public static let defaultUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko)"

    var publicTransport = VodPublicMetadataTransport()
    var sourcePolicy: @Sendable (VodSource) async throws -> VodSourceNetworkPolicy? = { _ in nil }
    var policyTransport = VodPolicyTransport()
    var sourceEpoch: @Sendable () async -> UInt64 = { 0 }
    private let timeout: TimeInterval
    private let maxBytes: Int
    private let maxRedirects: Int
    private let userAgent: String
    private let configurationFactory: @Sendable (TimeInterval) -> URLSessionConfiguration

    public init(timeout: TimeInterval = VodCMSClient.defaultTimeout,
                maxBytes: Int = VodCMSClient.defaultMaxBytes,
                maxRedirects: Int = VodCMSClient.defaultMaxRedirects,
                userAgent: String = VodCMSClient.defaultUserAgent,
                configuration: @escaping @Sendable (TimeInterval) -> URLSessionConfiguration = {
                    BoundedHTTPTransfer.hardenedConfiguration(timeout: $0)
                }) {
        self.timeout = Self.clampedTimeout(timeout)
        self.maxBytes = maxBytes
        self.maxRedirects = maxRedirects
        self.userAgent = userAgent
        self.configurationFactory = configuration
    }

    private static func clampedTimeout(_ value: TimeInterval) -> TimeInterval {
        value.isFinite ? min(600, max(0.1, value)) : defaultTimeout
    }

    /// Builds the search request URL: `…/api.php/provide/vod/?ac=videolist&wd=<query>&pg=<n>`.
    public static func searchURL(for source: VodSource, query: String, page: Int = 1) -> URL? {
        var components = URLComponents(url: source.apiEndpointURL, resolvingAgainstBaseURL: false)
        var items = [URLQueryItem(name: "ac", value: "videolist")]
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            items.append(URLQueryItem(name: "wd", value: trimmed))
        }
        items.append(URLQueryItem(name: "pg", value: String(max(1, page))))
        components?.queryItems = source.fixedAPIQuery + items
        // PHP / ThinkPHP `urldecode` turns literal `+` into space, so encode `+` explicitly as `%2B`.
        let encodedQuery = components?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        components?.percentEncodedQuery = encodedQuery
        return components?.url
    }

    /// Builds the detail request URL: `…/api.php/provide/vod/?ac=detail&ids=<ids>`.
    public static func detailURL(for source: VodSource, ids: [String]) -> URL? {
        let cleaned = ids.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return nil }
        var components = URLComponents(url: source.apiEndpointURL, resolvingAgainstBaseURL: false)
        components?.queryItems = source.fixedAPIQuery + [
            URLQueryItem(name: "ac", value: "detail"),
            URLQueryItem(name: "ids", value: cleaned.joined(separator: ",")),
        ]
        let encodedQuery = components?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        components?.percentEncodedQuery = encodedQuery
        return components?.url
    }

    /// Searches one source for `query` at 1-based `page`.
    public func search(source: VodSource, query: String, page: Int = 1, timeout: TimeInterval? = nil) async throws -> VodCMSPage {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return VodCMSPage(page: 1, pageCount: 1, limit: 20, total: 0, items: [])
        }
        guard let url = Self.searchURL(for: source, query: trimmed, page: page) else {
            throw VodClientError.unsupportedEndpoint
        }
        return try await pageResponse(source: source, url: url, timeout: timeout ?? self.timeout)
    }

    /// Fetches detail records for one or more `vod_id` values.
    public func detail(source: VodSource, ids: [String], timeout: TimeInterval? = nil) async throws -> [VodCMSItem] {
        guard let url = Self.detailURL(for: source, ids: ids) else {
            return []
        }
        return try await pageResponse(source: source, url: url, timeout: timeout ?? self.timeout).items
    }

    /// Tests whether `source` is a reachable MacCMS v10 JSON endpoint using `ac=videolist&pg=1`.
    public func testConnection(source: VodSource, timeout: TimeInterval? = nil) async -> VodSourceTestResult {
        switch await testConnectionReport(source: source, timeout: timeout) {
        case .success(let result): return result
        case .failure: return .unreachable
        }
    }

    public func testConnectionReport(source: VodSource, timeout: TimeInterval? = nil) async -> VodConnectionTestReport {
        guard let url = Self.searchURL(for: source, query: "", page: 1) else {
            return .success(.unsupportedEndpoint)
        }
        let clock = ContinuousClock()
        let start = clock.now
        do {
            _ = try await pageResponse(source: source, url: url, timeout: timeout ?? self.timeout)
            let elapsed = start.duration(to: clock.now)
            let ms = max(1, Int((Double(elapsed.components.seconds) * 1000.0) + (Double(elapsed.components.attoseconds) / 1e15)))
            return .success(.reachable(latencyMs: ms))
        } catch let error as VodNetworkPolicyError {
            return .failure(error)
        } catch is CancellationError {
            return .failure(.cancelled)
        } catch let error as VodClientError {
            switch error {
            case .timeout: return .success(.timeout)
            case .unsupportedXML, .unsupportedEndpoint: return .success(.unsupportedEndpoint)
            case .invalidJSON: return .success(.invalidResponse)
            case .unreachable, .redirectRefused, .tooLarge, .httpStatus: return .success(.unreachable)
            }
        } catch {
            return .success(.unreachable)
        }
    }

    /// Category IDs are local to one source. Older servers may ignore year; enforce all filters locally as well.
    public func browse(source: VodSource, filter: VodBrowseFilter = .init(), page: Int = 1,
                       hideAdult: Bool = true, timeout: TimeInterval? = nil) async throws -> VodCMSPage {
        guard page >= 1, (filter.categoryID ?? 1) > 0, filter.year.map({ (1900...2100).contains($0) }) ?? true,
              (filter.genre?.utf8.count ?? 0) <= 128 else { throw VodSupplyError.invalidOptions }
        var c = URLComponents(url: source.apiEndpointURL, resolvingAgainstBaseURL: false)
        var fields = [URLQueryItem(name: "ac", value: "videolist"), URLQueryItem(name: "pg", value: String(page))]
        if let id = filter.categoryID { fields.append(.init(name: "t", value: String(id))) }
        if let year = filter.year { fields.append(.init(name: "year", value: String(year))) }
        c?.queryItems = source.fixedAPIQuery + fields
        guard let url = c?.url else { throw VodClientError.unsupportedEndpoint }
        var result = try await pageResponse(source: source, url: url, timeout: timeout ?? self.timeout)
        result.applyFilter(hideAdult: hideAdult, filter: filter)
        return result
    }

    /// The Provide API returns its class table on list requests (not ac=detail/videolist).
    public func categories(source: VodSource, hideAdult: Bool = true) async throws -> [VodSourceCategory] {
        var c = URLComponents(url: source.apiEndpointURL, resolvingAgainstBaseURL: false)
        c?.queryItems = source.fixedAPIQuery + [URLQueryItem(name: "ac", value: "list"), URLQueryItem(name: "pg", value: "1")]
        guard let url = c?.url else { throw VodClientError.unsupportedEndpoint }
        var result = try await pageResponse(source: source, url: url, timeout: source.searchTimeout ?? timeout)
        result.applyFilter(hideAdult: hideAdult)
        return result.categories
    }

    private func pageResponse(source: VodSource, url: URL, timeout: TimeInterval) async throws -> VodCMSPage {
        let epoch = await sourceEpoch()
        let policy = try await sourcePolicy(source)
        let ua = policy?.userAgent ?? userAgent
        guard VodSourceNetworkPolicy.acceptsUserAgent(ua) else { throw VodNetworkPolicyError.invalidUserAgent }
        let stillAllowed: @Sendable () async throws -> Void = {
            try Task.checkCancellation()
            guard await sourceEpoch() == epoch, try await sourcePolicy(source) == policy else { throw VodNetworkPolicyError.sourceChanged }
        }
        let deadline = ProcessInfo.processInfo.systemUptime + Self.clampedTimeout(timeout)
        // Each attempt uses the original policy/epoch, identity, route and endpoint. Both
        // transfers together have only the original time and byte budget.
        func read(_ target: URL, cap: Int) async throws -> (Data, String?, Bool) {
            try await stillAllowed()
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0, target == url || remaining >= 0.1 else { throw VodClientError.timeout }
            guard cap > 0 else { throw VodClientError.tooLarge }
            if source.publicNetworkOnly {
                guard policy?.customRoute != true else { throw VodNetworkPolicyError.importedRouteNotAllowed }
                let data = try await publicTransport.get(target, timeout: remaining, cap: cap, userAgent: ua)
                try await stillAllowed()
                return (data, nil, true)
            }
            if let policy, policy.customRoute {
                let data = try await policyTransport.get(source: source, url: target, policy: policy, userAgent: ua,
                                                         timeout: remaining, cap: cap, authorized: stillAllowed)
                try await stillAllowed()
                return (data, nil, true)
            }
            let response = try await fetch(url: target, timeout: remaining, cap: cap, userAgent: ua)
            try await stillAllowed()
            let mayNegotiate = response.http.statusCode == 200 && response.http.url == target
                && response.http.value(forHTTPHeaderField: "WWW-Authenticate") == nil
                && response.http.value(forHTTPHeaderField: "Proxy-Authenticate") == nil
            return (response.data, response.http.value(forHTTPHeaderField: "Content-Type"), mayNegotiate)
        }
        let (data, type, mayNegotiate) = try await read(url, cap: maxBytes)
        var page: VodCMSPage
        do {
            page = try Self.decodePage(data: data, contentType: type)
        } catch VodClientError.unsupportedXML {
            guard mayNegotiate, Self.isCatalogXML(data), let jsonURL = Self.negotiatedJSONURL(url) else {
                throw VodClientError.unsupportedXML
            }
            let (second, secondType, _) = try await read(jsonURL, cap: maxBytes - data.count)
            page = try Self.decodePage(data: second, contentType: secondType)
        }
        if source.publicNetworkOnly {
            for i in page.items.indices {
                page.items[i].importedPublicSource = true
                if let u = page.items[i].posterURL, (try? LiveURLPolicy.validatedURL(u.absoluteString)) == nil { page.items[i].posterURL = nil }
            }
        }
        return page
    }

    /// Require an empty catalog list or an actual first video item, not an XML error or generic RSS feed.
    private static func isCatalogXML(_ data: Data) -> Bool {
        let prefix = String(decoding: stripBOMAndLeadingWhitespace(Data(data.prefix(2048))), as: UTF8.self)
        let pattern = #"(?i)^(?:<\?xml\s[^?]*\?>\s*)?<rss(?:\s[^<>]*?)?>\s*<list(?:\s[^<>]*?)?(?:/\s*>|>\s*(?:</list\s*>|<video(?:\s|>)))"#
        return prefix.range(of: pattern, options: .regularExpression) != nil
    }

    static func negotiatedJSONURL(_ url: URL) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              !(components.queryItems ?? []).contains(where: { $0.name.lowercased() == "at" })
        else { return nil }
        let path = components.path.lowercased().split(separator: "/")
        guard !path.contains("xml"), !path.contains("json"), !path.contains("at"),
              !(path.last?.contains("xml") ?? false), !(path.last?.contains("json") ?? false) else { return nil }
        // Preserve encoded query bytes (e.g. PHP distinguishes literal + from %2B). Only append a parameter.
        let query = components.percentEncodedQuery ?? ""
        components.percentEncodedQuery = query.isEmpty ? "at=json" : query + "&at=json"
        return components.url
    }

    // MARK: Network

    private func fetch(url: URL, timeout: TimeInterval, cap: Int, userAgent: String) async throws -> BoundedHTTPTransfer.Response {
        let effectiveTimeout = Self.clampedTimeout(timeout)
        let baseConfig = configurationFactory(effectiveTimeout)
        let config = BoundedHTTPTransfer.hardenedConfiguration(baseConfig, timeout: effectiveTimeout)
        config.timeoutIntervalForResource = config.timeoutIntervalForRequest

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        let transfer = BoundedHTTPTransfer(
            configuration: config,
            maximumBytes: cap,
            redirects: .sameOrigin(maximum: maxRedirects)
        )
        let response: BoundedHTTPTransfer.Response
        do {
            response = try await transfer.run(request)
        } catch let error as CancellationError {
            throw error
        } catch let error as BoundedHTTPTransfer.TransferError {
            switch error {
            case .timeout: throw VodClientError.timeout
            case .redirectRefused: throw VodClientError.redirectRefused
            case .tooLarge: throw VodClientError.tooLarge
            case .network, .invalidResponse, .file: throw VodClientError.unreachable
            }
        } catch {
            throw VodClientError.unreachable
        }

        let status = response.http.statusCode
        guard (200...299).contains(status) else {
            if status == 404 || status == 405 {
                throw VodClientError.unsupportedEndpoint
            }
            throw VodClientError.httpStatus(status)
        }
        return response
    }

    // MARK: Decoding

    public static func decodePage(data: Data, contentType: String? = nil) throws -> VodCMSPage {
        let stripped = stripBOMAndLeadingWhitespace(data)
        let lowerContentType = contentType?.lowercased() ?? ""

        // Detect XML explicitly (MacCMS `at=xml` endpoints are unsupported).
        if looksLikeXML(stripped) || (lowerContentType.contains("xml") && stripped.first != UInt8(ascii: "{")) {
            throw VodClientError.unsupportedXML
        }
        // Detect HTML web pages (note: some PHP servers mislabel valid JSON as text/html, so check `{` first).
        if looksLikeHTML(stripped) || (lowerContentType.contains("text/html") && stripped.first != UInt8(ascii: "{")) {
            throw VodClientError.unsupportedEndpoint
        }
        guard !stripped.isEmpty else {
            throw VodClientError.invalidJSON
        }

        let raw: RawCMSPage
        do {
            raw = try JSONDecoder().decode(RawCMSPage.self, from: stripped)
        } catch {
            throw VodClientError.invalidJSON
        }

        // Require the MacCMS `list` array and reject explicit error envelopes (`code: 0`) or non-MacCMS JSON payloads.
        if raw.code?.value == 0 {
            throw VodClientError.unsupportedEndpoint
        }
        guard let rawList = raw.list else {
            throw VodClientError.unsupportedEndpoint
        }

        let items = rawList.compactMap { $0.value?.toDomain() }
        if !rawList.isEmpty && items.isEmpty {
            throw VodClientError.unsupportedEndpoint
        }
        if rawList.isEmpty && raw.code == nil && raw.page == nil && raw.pagecount == nil && raw.total == nil && raw.limit == nil {
            throw VodClientError.unsupportedEndpoint
        }
        let page = max(1, raw.page?.value ?? 1)
        let pageCount = max(1, raw.pagecount?.value ?? 1)
        let limit = max(1, raw.limit?.value ?? 20)
        let total = max(0, raw.total?.value ?? items.count)
        var result = VodCMSPage(page: page, pageCount: pageCount, limit: limit, total: total, items: items)
        var categoryIDs = Set<Int>()
        result.categories = (raw.categories?.value ?? []).prefix(4096).compactMap {
            guard let entry = $0.value, let id = entry.type_id?.value, id > 0,
                  let name = entry.type_name?.trimmedNonEmpty, categoryIDs.insert(id).inserted else { return nil }
            return .init(id: id, parentID: entry.type_pid?.value, name: String(name.prefix(256)))
        }
        // Detail calls return items (without the class table); retain any classification supplied in the same envelope.
        let hidden = VodCMSPage.hiddenCategoryIDs(result.categories)
        if !hidden.isEmpty {
            for i in result.items.indices { result.items[i].markedAdultCategory = result.items[i].typeID.map(hidden.contains) == true }
        }
        return result
    }

    private static func stripBOMAndLeadingWhitespace(_ data: Data) -> Data {
        var slice = data[...]
        if slice.count >= 3,
           slice[slice.startIndex] == 0xEF,
           slice[slice.index(after: slice.startIndex)] == 0xBB,
           slice[slice.index(slice.startIndex, offsetBy: 2)] == 0xBF {
            slice = slice.dropFirst(3)
        }
        while let first = slice.first, first == 0x20 || first == 0x09 || first == 0x0A || first == 0x0D {
            slice = slice.dropFirst()
        }
        return Data(slice)
    }

    private static func looksLikeXML(_ data: Data) -> Bool {
        let prefix = String(decoding: data.prefix(32), as: UTF8.self).lowercased()
        return prefix.hasPrefix("<?xml") || prefix.hasPrefix("<rss") || prefix.hasPrefix("<xml") || prefix.hasPrefix("<list")
    }

    private static func looksLikeHTML(_ data: Data) -> Bool {
        let prefix = String(decoding: data.prefix(32), as: UTF8.self).lowercased()
        return prefix.hasPrefix("<!doctype") || prefix.hasPrefix("<html") || prefix.hasPrefix("<head") || prefix.hasPrefix("<body") || prefix.hasPrefix("<script")
    }
}

// MARK: - Tolerant MacCMS v10 wire types

/// Wire field names are isolated here so any dialect mismatch is a one-line fix.
private struct RawCMSCategory: Decodable {
    let type_id, type_pid: FlexibleInt?
    let type_name: FlexibleString?
}

private struct RawCMSPage: Decodable {
    let categories: LossyDecodable<[LossyDecodable<RawCMSCategory>]>?
    let code: FlexibleInt?
    let msg: FlexibleString?
    let page: FlexibleInt?
    let pagecount: FlexibleInt?
    let limit: FlexibleInt?
    let total: FlexibleInt?
    let list: [LossyDecodable<RawCMSItem>]?

    private enum CodingKeys: String, CodingKey {
        case categories = "class"
        case code, msg, page, pagecount, limit, total, list
    }
}

private struct RawCMSItem: Decodable {
    let vodID: FlexibleString?
    let vodName: FlexibleString?
    let typeID: FlexibleInt?
    let genres: FlexibleString?
    let typeName: FlexibleString?
    let vodPic: FlexibleString?
    let vodYear: FlexibleString?
    let vodRemarks: FlexibleString?
    let vodArea: FlexibleString?
    let vodLang: FlexibleString?
    let vodActor: FlexibleString?
    let vodDirector: FlexibleString?
    let vodContent: FlexibleString?
    let vodBlurb: FlexibleString?
    let vodPlayFrom: FlexibleString?
    let vodPlayURL: FlexibleString?
    let vodTime: FlexibleString?

    private enum CodingKeys: String, CodingKey {
        case vodID = "vod_id"
        case vodName = "vod_name"
        case typeID = "type_id", genres = "vod_class"
        case typeName = "type_name"
        case vodPic = "vod_pic"
        case vodYear = "vod_year"
        case vodRemarks = "vod_remarks"
        case vodArea = "vod_area"
        case vodLang = "vod_lang"
        case vodActor = "vod_actor"
        case vodDirector = "vod_director"
        case vodContent = "vod_content"
        case vodBlurb = "vod_blurb"
        case vodPlayFrom = "vod_play_from"
        case vodPlayURL = "vod_play_url"
        case vodTime = "vod_time"
    }

    func toDomain() -> VodCMSItem? {
        guard let id = vodID?.trimmedNonEmpty, let name = vodName?.trimmedNonEmpty else {
            return nil
        }
        let posterURL: URL? = vodPic?.trimmedNonEmpty.flatMap { raw in
            guard !raw.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }),
                  let parts = URLComponents(string: raw),
                  let scheme = parts.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = parts.host, !host.isEmpty,
                  parts.user == nil, parts.password == nil,
                  parts.port.map({ (1...65535).contains($0) }) ?? true,
                  let url = parts.url,
                  !MediaPersistence.hasCredentialEvidence(url) else { return nil }
            return url
        }
        let rawOverview = VodPlaylistParser.stripHTML(vodContent?.value)
        let fallbackBlurb = VodPlaylistParser.stripHTML(vodBlurb?.value)
        let overview = !rawOverview.isEmpty ? rawOverview : (fallbackBlurb.isEmpty ? nil : fallbackBlurb)

        var item = VodCMSItem(
            vodID: id,
            name: name,
            typeName: typeName?.trimmedNonEmpty,
            posterURL: posterURL,
            year: Self.parseYear(vodYear?.value),
            remarks: vodRemarks?.trimmedNonEmpty,
            area: vodArea?.trimmedNonEmpty,
            language: vodLang?.trimmedNonEmpty,
            actors: vodActor?.trimmedNonEmpty,
            director: vodDirector?.trimmedNonEmpty,
            overview: overview,
            playFrom: vodPlayFrom?.value,
            playURL: vodPlayURL?.value,
            updatedTime: vodTime?.trimmedNonEmpty
        )
        item.typeID = typeID?.value
        item.genres = genres?.trimmedNonEmpty
        return item
    }

    private static func parseYear(_ raw: String?) -> Int? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let direct = Int(trimmed), (1900...2100).contains(direct) {
            return direct
        }
        if let range = trimmed.range(of: #"(19|20)\d{2}"#, options: .regularExpression),
           let extracted = Int(trimmed[range]), (1900...2100).contains(extracted) {
            return extracted
        }
        return nil
    }
}

private struct FlexibleInt: Decodable {
    let value: Int?

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            value = nil
        } else if let intVal = try? container.decode(Int.self) {
            value = intVal
        } else if let strVal = try? container.decode(String.self) {
            value = Int(strVal.trimmingCharacters(in: .whitespacesAndNewlines))
        } else if let dblVal = try? container.decode(Double.self), dblVal.isFinite {
            value = Int(exactly: dblVal.rounded(.towardZero))
        } else {
            value = nil
        }
    }
}

private struct FlexibleString: Decodable {
    let value: String?

    var trimmedNonEmpty: String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            value = nil
        } else if let strVal = try? container.decode(String.self) {
            value = strVal
        } else if let intVal = try? container.decode(Int64.self) {
            value = String(intVal)
        } else if let dblVal = try? container.decode(Double.self), dblVal.isFinite {
            if let exact = Int64(exactly: dblVal) {
                value = String(exact)
            } else {
                value = String(dblVal)
            }
        } else if let boolVal = try? container.decode(Bool.self) {
            value = boolVal ? "true" : "false"
        } else {
            value = nil
        }
    }
}
