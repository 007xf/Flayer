import Foundation
import os

/// Optional name search in the currently selected cloud drive.
protocol CloudDriveSearching: Sendable {
    func search(_ query: String, videoOnly: Bool) async throws -> [NetworkShareEntry]
}

/// Microsoft Graph v1.0, with one personal OneDrive per signed-in account.
final class CloudOneDriveProvider: RemoteDriveProvider, CloudDriveSearching {
    static let officialAPIBase = URL(string: "https://graph.microsoft.com/v1.0")!
    private static let listingFields = "id,name,size,eTag,file,folder"
    private static let versionFields = "id,size,eTag"
    private static let playbackFields = "id,name,size,eTag,@microsoft.graph.downloadUrl"

    /// A scan accumulates an entire folder before publication. Bound raw rows (not the
    /// scanner's 10k usable-row budget) and unique pages, including empty continuation pages.
    /// 50k is above the catalogue's normal scan budget; 1,000 pages is four times the
    /// number needed to list that many rows at the requested Graph page size (200).
    struct ScanListingLimits: Sendable {
        var rows = 50_000
        var pages = 1_000
    }

    private let address: CloudDriveAddress
    private let client: CloudHTTPClient
    private let apiBase: URL
    private let signInAgain: @Sendable () async throws -> Void
    private let needsSignIn: @Sendable () -> Bool
    private let notice: @Sendable (String) -> Void
    private let downloadDirectory: @Sendable () -> URL
    private let scanListingLimits: ScanListingLimits

    private struct PlaybackFacts: Sendable {
        let supportsRange: Bool
        let version: RemoteDriveVersion
        let measuredAt: ContinuousClock.Instant
    }

    private struct State: Sendable {
        var active = true
        var playbackFacts: [String: PlaybackFacts] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    let displayName: String
    var id: String { address.driveID }
    var rootFolder: RemoteDriveFolder { address.rootFolder }

    /// Request-time checks also keep signed addresses out of the existing transient drive resolution cache.
    var requiresRequestAuthorization: Bool { true }

    init(accountKey: String, displayName: String, client: CloudHTTPClient, apiBase: URL = officialAPIBase,
         signInAgain: @escaping @Sendable () async throws -> Void = {
             throw CloudError(.notConfigured, service: .oneDrive).driveError
         },
         needsSignIn: @escaping @Sendable () -> Bool = { false },
         notice: @escaping @Sendable (String) -> Void = { _ in },
         scanListingLimits: ScanListingLimits = .init(),
         downloadDirectory: @escaping @Sendable () -> URL = { WebDAVClient.runDirectory }) {
        address = CloudDriveAddress(service: .oneDrive, accountKey: accountKey)
        self.displayName = displayName
        self.client = client
        self.apiBase = apiBase
        self.signInAgain = signInAgain
        self.needsSignIn = needsSignIn
        self.notice = notice
        self.downloadDirectory = downloadDirectory
        self.scanListingLimits = ScanListingLimits(rows: min(50_000, max(1, scanListingLimits.rows)),
                                                    pages: min(1_000, max(1, scanListingLimits.pages)))
    }

    static func identity(client: CloudHTTPClient, apiBase: URL = officialAPIBase) async throws
        -> (accountID: String, displayName: String?) {
        let drive = try await client.json(Drive.self, CloudRequest(url: endpoint(apiBase, path: "")))
        guard !drive.id.isEmpty else { throw CloudError(.invalidResponse, service: .oneDrive) }
        return (drive.id, drive.owner?.user?.displayName)
    }

    func invalidate() {
        state.withLock {
            $0.active = false
            $0.playbackFacts.removeAll()
        }
    }

    var availability: RemoteDriveAvailability {
        guard state.withLock({ $0.active }) else { return .hidden }
        return needsSignIn() ? .needsAttention(CloudError.signInIssue(for: .oneDrive)) : .ready
    }

    func issue(for error: FlayerError) -> RemoteDriveIssue? {
        let signInError = CloudError(.needsSignIn, service: .oneDrive).driveError
        guard error.category == signInError.category, error.detail == signInError.detail else { return nil }
        return CloudError.signInIssue(for: .oneDrive)
    }

    func performIssueAction(_ id: String) async throws {
        guard state.withLock({ $0.active }) else { throw CloudError(.needsSignIn, service: .oneDrive).driveError }
        guard id == CloudError.signInActionID else { return }
        try await signInAgain()
    }

    func ownership(of url: URL) -> Int? {
        state.withLock { $0.active } && address.owns(url) ? 1 : nil
    }

    func stableSource(for entry: NetworkShareEntry) -> MediaSource { address.stableSource(for: entry) }

    func playbackSource(for entry: NetworkShareEntry) async throws -> MediaSource {
        _ = try ownedID(of: entry.url)
        return stableSource(for: entry)
    }

    func list(_ folder: RemoteDriveFolder) async throws -> [NetworkShareEntry] {
        try ensureActive()
        guard address.owns(folder.url) else { throw CloudError(.notFound, service: .oneDrive).driveError }
        let itemID = address.itemID(of: folder.url)
        guard folder.itemID == nil || folder.itemID == itemID else {
            throw CloudError(.notFound, service: .oneDrive).driveError
        }
        return try await listChildren(parentID: itemID)
    }

    func listIfReady(_ folder: RemoteDriveFolder) async -> [NetworkShareEntry]? {
        guard availability == .ready else { return nil }
        return try? await list(folder)
    }

    func listForScan(_ folder: RemoteDriveFolder, options: RemoteDriveScanOptions = .init()) async throws -> RemoteDriveScanListing {
        try Task.checkCancellation()
        guard state.withLock({ $0.active }), !needsSignIn() else {
            throw RemoteDriveScanError(reason: .signInNeeded)
        }
        guard address.owns(folder.url) else {
            throw RemoteDriveScanError(reason: .vanished)
        }
        let itemID = address.itemID(of: folder.url)
        guard folder.itemID == nil || folder.itemID == itemID else {
            throw RemoteDriveScanError(reason: .vanished)
        }
        let path = itemID.map { Self.itemPath($0) + "/children" } ?? "/root/children"
        let start = Self.endpoint(apiBase, path: path,
                                  query: [.init(name: "$select", value: Self.listingFields), .init(name: "$top", value: "200")])
        var next: URL? = start
        var seenPages = Set<URL>()
        var seenIDs = Set<String>()
        var entries: [NetworkShareEntry] = []
        var retryWaitBudget = options.maximumRetryWait
        var rawRows = 0
        while let url = next {
            try Task.checkCancellation()
            guard state.withLock({ $0.active }), !needsSignIn() else {
                throw RemoteDriveScanError(reason: .signInNeeded)
            }
            guard seenPages.count < scanListingLimits.pages else {
                throw RemoteDriveScanError(reason: .tooLarge)
            }
            guard Self.cleanURL(url), Self.sameOrigin(url, apiBase), seenPages.insert(url).inserted,
                  url.path.hasPrefix(Self.endpoint(apiBase, path: "").path + "/") else {
                throw RemoteDriveScanError(reason: .unreadable)
            }
            let response: CloudHTTPResponse
            do {
                response = try await client.send(CloudRequest(url: url, maximumRetryWait: retryWaitBudget),
                                                 remainingRetryWait: &retryWaitBudget)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as CloudError {
                throw error.scanError
            } catch {
                throw RemoteDriveScanError(reason: .other)
            }
            // Graph children returns 200 for a full page. An unexpected 2xx (especially
            // partial content 206) is not evidence that omitted children have vanished.
            guard response.status == 200 else {
                throw RemoteDriveScanError(reason: .unreadable, httpStatus: response.status)
            }
            let page: Page
            do { page = try JSONDecoder().decode(Page.self, from: response.data) }
            catch { throw RemoteDriveScanError(reason: .unreadable, httpStatus: response.status) }
            guard page.value.count <= scanListingLimits.rows - rawRows else {
                throw RemoteDriveScanError(reason: .tooLarge)
            }
            rawRows += page.value.count
            for item in page.value {
                try Task.checkCancellation()
                // Browse may omit an unattributable row. A catalogue scan must not call
                // that disappearance evidence: an unnamed folder's old descendants (or
                // a file without a usable identity) cannot safely be matched to old rows.
                guard let name = item.name, !name.isEmpty else {
                    throw RemoteDriveScanError(reason: .unreadable, httpStatus: response.status)
                }
                if NetworkShareBrowser.isIgnored(name: name) { continue }
                guard Self.isItemID(item.id) else {
                    throw RemoteDriveScanError(reason: .unreadable, httpStatus: response.status)
                }
                if let entry = shareEntry(item), seenIDs.insert(item.id).inserted {
                    entries.append(entry)
                }
            }
            if let link = page.nextLink {
                guard !link.isEmpty, let target = URL(string: link, relativeTo: url)?.absoluteURL else {
                    throw RemoteDriveScanError(reason: .unreadable)
                }
                next = target
            } else {
                next = nil
            }
        }
        try Task.checkCancellation()
        guard state.withLock({ $0.active }), !needsSignIn() else {
            throw RemoteDriveScanError(reason: .signInNeeded)
        }
        return RemoteDriveScanListing(entries: NetworkShareBrowser.sorted(entries))
    }

    /// Search is scoped to this account. Graph may also match content, so apply the name and type
    /// filters to the returned entries after walking all its pages.
    func search(_ query: String, videoOnly: Bool = false) async throws -> [NetworkShareEntry] {
        try ensureActive()
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        let path = "/root/search(q='" + Self.searchLiteral(text) + "')"
        return try await listing(path: path) { item, entry in
            guard entry.name.localizedStandardContains(text) else { return false }
            return !videoOnly || (entry.kind == .media
                && (item.file?.mimeType?.hasPrefix("video/") == true || SubtitleLocator.isVideoFile(entry.url)))
        }
    }

    // UNVERIFIED: needs a live account
    // Verify Graph's search endpoint interprets a doubled apostrophe as one literal apostrophe.
    private static func searchLiteral(_ text: String) -> String {
        CloudForm.escape(text.replacingOccurrences(of: "'", with: "''"))
    }

    func resolve(_ source: MediaSource) async throws -> MediaSource {
        try await resolveDownload(source, announceRangeResult: false)
    }

    func resolveForOpen(_ source: MediaSource, knownFile: Bool, waitForBody: Bool) async throws -> MediaSource {
        try await resolveDownload(source, announceRangeResult: true)
    }

    func resolveForOpen(_ source: MediaSource, knownFile: Bool) async throws -> MediaSource {
        try await resolveForOpen(source, knownFile: knownFile, waitForBody: true)
    }

    func resolveIfReady(_ source: MediaSource) async -> MediaSource? {
        guard availability == .ready else { return nil }
        return try? await resolve(source)
    }

    /// The playback destination never receives the Graph bearer or any headers from the stable source.
    func reauthorize(_ resolved: MediaSource, for stable: MediaSource) throws -> MediaSource {
        _ = try ownedID(of: stable.url)
        guard isDeliveryURL(resolved.url) || RemoteCacheRouting.isCacheAddress(resolved.url) else {
            throw CloudError(.redirectRefused, service: .oneDrive).driveError
        }
        var clean = resolved
        clean.headers = [:]
        clean.userAgent = nil
        clean.referer = nil
        return clean
    }

    /// The last range probe for this item, kept in memory without its delivery address.
    func supportsRanges(for source: MediaSource) -> Bool? { recentPlaybackFacts(for: source)?.supportsRange }

    func cachedVersion(of source: MediaSource) -> RemoteDriveVersion? {
        guard let facts = recentPlaybackFacts(for: source), facts.supportsRange else { return nil }
        return facts.version
    }

    func version(of source: MediaSource) async throws -> RemoteDriveVersion? {
        let id = try ownedID(of: source.url)
        // With a non-ranged upstream the cache could synthesize seekability by downloading and
        // discarding everything before the requested position. Leave this open on the direct path.
        if supportsRanges(for: source) == false { return nil }
        let version = try await item(id, fields: Self.versionFields).version
        return supportsRanges(for: source) == false ? nil : version
    }

    func siblingSubtitles(of source: MediaSource) async throws -> [NetworkShareEntry] {
        try await siblingSidecars(of: source).subtitles
    }

    func siblingSidecars(of source: MediaSource) async throws -> RemoteDriveSidecarListing {
        let id = try ownedID(of: source.url)
        let url = Self.endpoint(apiBase, path: Self.itemPath(id), query: [.init(name: "$select", value: "id,parentReference")])
        let location = try await json(Parent.self, at: url)
        guard location.id == id, let parentID = location.parentReference?.id, Self.isItemID(parentID) else { return .init() }
        let siblings = try await listChildren(parentID: parentID)
        return .init(subtitles: siblings.filter { $0.kind == .subtitle },
                     videos: siblings.filter { $0.kind == .media && SubtitleLocator.isVideoFile($0.url) }.map(\.url))
    }

    func downloadSubtitle(_ entry: NetworkShareEntry) async throws -> URL {
        let id = try ownedID(of: entry.url)
        guard entry.kind == .subtitle, SubtitleLocator.subtitleExtension(of: entry.url) != nil else {
            throw CloudError(.notFound, service: .oneDrive).driveError
        }
        let item = try await item(id, fields: Self.playbackFields)
        let url = try deliveryURL(for: item)
        let response = try await send(CloudRequest(url: url, authorization: .none, maximumBytes: WebDAVClient.subtitleLimit))
        guard response.status == 200 else { throw CloudError(.invalidResponse, service: .oneDrive).driveError }
        try Task.checkCancellation()
        try ensureActive()
        let directory = downloadDirectory().appendingPathComponent(UUID().uuidString, isDirectory: true)
        let name = WebDAVClient.safeFileName(SubtitleLocator.urlWithSubtitleExtension(entry.url).lastPathComponent)
        let destination = directory.appendingPathComponent(name)
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try response.data.write(to: destination, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            return destination
        } catch {
            try? fm.removeItem(at: directory)
            throw FlayerError(category: .internalError, message: FL("无法写入临时字幕文件"))
        }
    }

    private func resolveDownload(_ source: MediaSource, announceRangeResult: Bool) async throws -> MediaSource {
        let id = try ownedID(of: source.url)
        state.withLock {
            if $0.playbackFacts[id]?.supportsRange == true { $0.playbackFacts[id] = nil }
        }
        let (item, url, supportsRange) = try await probeDelivery(for: id)
        try Task.checkCancellation()
        try ensureActive()
        state.withLock {
            guard $0.active else { return }
            if $0.playbackFacts.count >= 128 { $0.playbackFacts.removeAll() }
            $0.playbackFacts[id] = PlaybackFacts(supportsRange: supportsRange, version: item.version, measuredAt: .now)
        }
        if announceRangeResult && !supportsRange { notice(FL("这个网盘文件暂时不能拖动进度")) }

        var resolved = source
        resolved.url = url
        // Only the stable source carries the drive identity used by MediaPersistence.
        resolved.driveID = nil
        if resolved.title.isEmpty { resolved.title = source.displayTitle }
        resolved.headers = [:]
        resolved.userAgent = nil
        resolved.referer = nil
        return resolved
    }

    /// A Graph bearer is used only to read the stable item. A rejected temporary download
    /// address is reissued at most once; a Graph permission failure is never retried here.
    private func probeDelivery(for id: String) async throws -> (Item, URL, Bool) {
        for attempt in 0...1 {
            let item = try await item(id, fields: Self.playbackFields)
            let url = try deliveryURL(for: item)
            try Task.checkCancellation()
            try ensureActive()
            let probe: CloudHTTPResponse
            do {
                probe = try await client.send(CloudRequest(url: url,
                    headers: ["Range": "bytes=0-0", "Accept-Encoding": "identity"],
                    authorization: .none, maximumBytes: 1, discardBodyForStatuses: [200]))
            } catch let error as CloudError {
                if attempt == 0, let status = error.status, [401, 403, 410].contains(status) { continue }
                throw error.driveError
            }
            if probe.status == 200 { return (item, url, false) } // Discarded at headers, never buffered in full.
            guard probe.status == 206, probe.data.count == 1,
                  let supports = Self.probeRangeSupport(probe.headers, expectedSize: item.size) else {
                throw CloudError(.invalidResponse, service: .oneDrive).driveError
            }
            return (item, url, supports)
        }
        throw CloudError(.invalidResponse, service: .oneDrive).driveError
    }

    /// nil = malformed or inconsistent; false = valid unknown total, unsuitable for seek/cache.
    private static func probeRangeSupport(_ headers: [String: String], expectedSize: Int64?) -> Bool? {
        let encoding = headers["content-encoding"]?.trimmingCharacters(in: .whitespaces).lowercased()
        guard encoding == nil || encoding == "identity",
              headers["content-length"].map({ $0.trimmingCharacters(in: .whitespaces) == "1" }) != false,
              let field = headers["content-range"] else { return nil }
        let tokens = field.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard tokens.count == 2, tokens[0].lowercased() == "bytes" else { return nil }
        let pair = tokens[1].split(separator: "/", omittingEmptySubsequences: false)
        guard pair.count == 2, pair[0] == "0-0" else { return nil }
        if pair[1] == "*" { return false }
        guard !pair[1].isEmpty, pair[1].utf8.allSatisfy({ (48...57).contains($0) }),
              let length = Int64(pair[1]), length > 0, expectedSize.map({ $0 == length }) != false else { return nil }
        return true
    }

    private func recentPlaybackFacts(for source: MediaSource) -> PlaybackFacts? {
        guard let id = address.itemID(of: source.url) else { return nil }
        return state.withLock {
            guard let facts = $0.playbackFacts[id] else { return nil }
            guard !facts.supportsRange || facts.measuredAt.duration(to: .now) < .seconds(30) else {
                $0.playbackFacts[id] = nil
                return nil
            }
            return facts
        }
    }

    private func isDeliveryURL(_ url: URL) -> Bool {
        guard Self.cleanURL(url) else { return false }
        if url.scheme?.lowercased() == "https" { return true }
        // Stub delivery must stay on the same loopback origin as the injected API.
        return url.scheme?.lowercased() == "http" && apiBase.host == "127.0.0.1" && Self.sameOrigin(url, apiBase)
    }

    private func deliveryURL(for item: Item) throws -> URL {
        guard let raw = item.downloadURL, let url = URL(string: raw), isDeliveryURL(url) else {
            throw CloudError(.invalidResponse, service: .oneDrive).driveError
        }
        return url
    }

    // MARK: Graph requests

    private func listChildren(parentID: String?) async throws -> [NetworkShareEntry] {
        try await listing(path: parentID.map { Self.itemPath($0) + "/children" } ?? "/root/children")
    }

    private func listing(path: String, including: (Item, NetworkShareEntry) -> Bool = { _, _ in true }) async throws
        -> [NetworkShareEntry] {
        let start = Self.endpoint(apiBase, path: path,
                                  query: [.init(name: "$select", value: Self.listingFields), .init(name: "$top", value: "200")])
        var next: URL? = start
        var seenPages = Set<URL>()
        var seenIDs = Set<String>()
        var entries: [NetworkShareEntry] = []
        while let url = next {
            guard Self.cleanURL(url), Self.sameOrigin(url, apiBase), seenPages.insert(url).inserted,
                  url.path.hasPrefix(Self.endpoint(apiBase, path: "").path + "/") else {
                throw CloudError(.invalidResponse, service: .oneDrive).driveError
            }
            let page = try await json(Page.self, at: url)
            for item in page.value {
                if let entry = shareEntry(item), including(item, entry), seenIDs.insert(item.id).inserted {
                    entries.append(entry)
                }
            }
            if let link = page.nextLink {
                guard !link.isEmpty, let target = URL(string: link, relativeTo: url)?.absoluteURL else {
                    throw CloudError(.invalidResponse, service: .oneDrive).driveError
                }
                next = target
            } else {
                next = nil
            }
        }
        try ensureActive()
        return NetworkShareBrowser.sorted(entries)
    }

    private func shareEntry(_ item: Item) -> NetworkShareEntry? {
        guard Self.isItemID(item.id), let name = item.name, !name.isEmpty, !NetworkShareBrowser.isIgnored(name: name) else { return nil }
        let url = address.url(itemID: item.id, name: name)
        let kind: NetworkShareEntry.Kind
        if item.folder != nil {
            kind = .folder
        } else if item.file != nil, SubtitleLocator.subtitleExtension(of: url) != nil {
            kind = .subtitle
        } else if let file = item.file, !PlaylistStore.isPlaylistFile(url),
                  file.mimeType?.hasPrefix("video/") == true || file.mimeType?.hasPrefix("audio/") == true
                  || PlaylistStore.isMediaFile(url) {
            kind = .media
        } else {
            return nil
        }
        return NetworkShareEntry(url: url, name: name, kind: kind, size: item.size, modified: nil, itemID: item.id, etag: item.eTag)
    }

    private func item(_ id: String, fields: String) async throws -> Item {
        let url = Self.endpoint(apiBase, path: Self.itemPath(id), query: [.init(name: "select", value: fields)])
        let item = try await json(Item.self, at: url)
        guard item.id == id else { throw CloudError(.invalidResponse, service: .oneDrive).driveError }
        return item
    }

    private func send(_ request: CloudRequest) async throws -> CloudHTTPResponse {
        try ensureActive()
        do { return try await client.send(request) }
        catch let error as CloudError { throw error.driveError }
    }

    private func json<T: Decodable>(_ type: T.Type, at url: URL) async throws -> T {
        try ensureActive()
        do { return try await client.json(type, CloudRequest(url: url)) }
        catch let error as CloudError { throw error.driveError }
    }

    private func ensureActive() throws {
        guard state.withLock({ $0.active }), !needsSignIn() else { throw CloudError(.needsSignIn, service: .oneDrive).driveError }
    }

    private func ownedID(of url: URL) throws -> String {
        try ensureActive()
        guard let id = address.itemID(of: url), Self.isItemID(id) else {
            throw CloudError(.notFound, service: .oneDrive).driveError
        }
        return id
    }

    private static func isItemID(_ id: String) -> Bool {
        !id.isEmpty && id != "." && id != ".." && !id.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    private static func itemPath(_ id: String) -> String { "/items/" + CloudForm.escape(id) }

    private static func cleanURL(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        return parts.host?.isEmpty == false && parts.user == nil && parts.password == nil && parts.fragment == nil
    }

    private static func sameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.scheme?.lowercased() == rhs.scheme?.lowercased() && lhs.host?.lowercased() == rhs.host?.lowercased()
            && port(lhs) == port(rhs)
    }

    private static func port(_ url: URL) -> Int? {
        url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80)
    }

    private static func endpoint(_ base: URL, path: String, query: [URLQueryItem] = []) -> URL {
        var parts = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        if parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath.removeLast() }
        parts.percentEncodedPath += "/me/drive" + path
        parts.queryItems = query.isEmpty ? nil : query
        return parts.url!
    }

    private struct Drive: Decodable {
        struct Owner: Decodable {
            struct User: Decodable { let displayName: String? }
            let user: User?
        }
        let id: String
        let owner: Owner?
    }

    private struct Parent: Decodable {
        struct Reference: Decodable { let id: String? }
        let id: String
        let parentReference: Reference?
    }

    private struct Item: Decodable {
        struct Folder: Decodable {}
        struct File: Decodable { let mimeType: String? }
        let id: String
        let name: String?
        let size: Int64?
        let eTag: String?
        let file: File?
        let folder: Folder?
        let downloadURL: String?
        var version: RemoteDriveVersion { .init(size: size, etag: eTag) }

        enum CodingKeys: String, CodingKey {
            case id, name, size, eTag, file, folder
            case downloadURL = "@microsoft.graph.downloadUrl"
        }
    }

    private struct Page: Decodable {
        let value: [Item]
        let nextLink: String?

        enum CodingKeys: String, CodingKey {
            case value
            case nextLink = "@odata.nextLink"
        }
    }
}
