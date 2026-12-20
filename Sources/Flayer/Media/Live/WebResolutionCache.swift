import Foundation

/// The cache stores the entire ranked set so quality selection sees the same menu as a fresh open.
/// A signed URL can stay in memory until its lease ends. Disk entries require an anonymous result
/// and independently safe playback URLs and headers for every rendition, including paired audio.
@MainActor
final class WebResolutionCache {
    private struct Entry {
        let resolution: LiveRoomResolution
        let expires: Date
    }

    private let directory: URL?
    private let now: () -> Date
    private var entries: [String: Entry] = [:]
    private(set) var revision: UInt64 = 0
    private static let capacity = 24
    private static let maximumFileSize = 2 * 1024 * 1024
    private static let maximumRecordSize = 64 * 1024
    private static let unleasedLifetime: TimeInterval = 5 * 60
    private static let expiryMargin: TimeInterval = 30

    init(directory: URL? = nil, now: @escaping () -> Date = Date.init) {
        self.directory = directory
        self.now = now
    }

    func lookup(page: URL, options: LiveRankingOptions, allowDisk: Bool) -> LiveRoomResolution? {
        guard let page = Self.publicPage(page, options: options), let key = Self.key(page, options: options) else { return nil }
        let instant = now()
        entries = entries.filter { $0.value.expires > instant && $0.value.resolution.resolvedAt <= instant }
        if let entry = entries[key] { return entry.resolution }
        guard allowDisk else { return nil }
        var disk = readDisk()
        let oldCount = disk.count
        disk = disk.filter { $0.value.expires > instant }
        let entry = disk[key].flatMap { $0.restore(page: page) }.flatMap { resolution -> Entry? in
            guard let expires = Self.expiry(of: resolution), expires > instant, resolution.resolvedAt <= instant else { return nil }
            return Entry(resolution: resolution, expires: expires)
        }
        if entry == nil { disk[key] = nil }
        if disk.count != oldCount { writeDisk(disk) }
        if let entry { remember(entry, key: key) }
        return entry?.resolution
    }

    func store(_ resolution: LiveRoomResolution, page: URL, options: LiveRankingOptions, allowDisk: Bool) {
        guard let page = Self.publicPage(page, options: options), let key = Self.key(page, options: options) else { return }
        let instant = now()
        let expires = Self.expiry(of: resolution)
        if let expires, expires > instant, resolution.resolvedAt <= instant, resolution.webCacheScope != .resolveAgain,
           resolution.candidates.allSatisfy({ !Self.hasCredentialHeaders($0.headers) }), !Self.hasCredentialHeaders(resolution.selected.headers) {
            remember(.init(resolution: resolution, expires: expires), key: key)
        } else {
            entries[key] = nil
        }
        guard allowDisk, directory != nil else { return }
        var disk = readDisk().filter { $0.value.expires > instant }
        // Replacing a public answer with a private one invalidates the old disk entry as well.
        disk[key] = entries[key].flatMap { entry in
            guard let record = DiskEntry(entry.resolution, page: page, expires: entry.expires),
                  let data = try? JSONEncoder().encode(record), data.count <= Self.maximumRecordSize else { return nil }
            return record
        }
        if disk.count > Self.capacity, let oldest = disk.min(by: { $0.value.expires < $1.value.expires })?.key { disk[oldest] = nil }
        writeDisk(disk)
    }

    func remove(page: URL, options: LiveRankingOptions, allowDisk: Bool = true) {
        guard let page = Self.publicPage(page, options: options), let key = Self.key(page, options: options) else { return }
        entries[key] = nil
        guard allowDisk else { return }
        var disk = readDisk()
        if disk.removeValue(forKey: key) != nil { writeDisk(disk) }
    }

    func clear() {
        try? clearChecked()
    }

    func clearChecked() throws {
        revision &+= 1
        entries.removeAll()
        guard let file else { return }
        do { try FileManager.default.removeItem(at: file) }
        catch let e as CocoaError where e.code == .fileNoSuchFile { }
    }

    private func remember(_ entry: Entry, key: String) {
        entries[key] = entry
        if entries.count > Self.capacity, let oldest = entries.min(by: { $0.value.expires < $1.value.expires })?.key { entries[oldest] = nil }
    }

    private static func expiry(of resolution: LiveRoomResolution) -> Date? {
        // Unknown status might be a live stream without good extractor metadata.
        guard resolution.room.status == .replay, !resolution.candidates.isEmpty else { return nil }
        return (resolution.candidates + [resolution.selected]).map { candidate in
            let urls = [candidate.url, candidate.audioURL].compactMap { $0 } + candidate.backupURLs
            let exposed = urls.compactMap(ResolutionLease.expiry) + [candidate.expiresAt].compactMap { $0 }
            return exposed.min().map { $0.addingTimeInterval(-expiryMargin) }
                ?? resolution.resolvedAt.addingTimeInterval(unleasedLifetime)
        }.min()
    }

    private static func publicPage(_ url: URL, options: LiveRankingOptions) -> URL? {
        guard options.googleCookieBrowser == nil || !GoogleBrowserLogin.appliesTo(url),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.user == nil, parts.password == nil, parts.fragment == nil, !ResolutionLease.hasCredentialPath(url),
              let page = MediaPersistence.canonicalWebVideoURL(url) else { return nil }
        let selected = URLComponents(url: page, resolvingAgainstBaseURL: false)?.queryItems ?? []
        // Do not serve an authenticated or variant-specific input from the same entry as a public page.
        guard (parts.queryItems ?? []).allSatisfy({ item in
            let name = item.name.lowercased()
            return selected.contains(item) || name.hasPrefix("utm_") || (name != "session_id" && LinkTrackingFilter.removed.contains(name))
                || ["fbclid", "gclid", "dclid", "gbraid", "wbraid", "msclkid", "igshid", "mc_cid", "mc_eid", "ref_src"].contains(name)
        }) else { return nil }
        return page
    }

    private static func key(_ page: URL, options: LiveRankingOptions) -> String? {
        // Every value that changes ranking or language pairing is part of this cache identity.
        let fields = [page.absoluteString, options.decoders.hardware.sorted().map(\.rawValue).joined(separator: ","),
                      String(options.decoders.performanceCores), String(options.preferModernCodec), String(options.sdrOutput),
                      options.googleCookieBrowser?.rawValue ?? ""] + options.preferredAudioLanguages
        guard let encoded = try? JSONEncoder().encode(fields), let value = String(data: encoded, encoding: .utf8) else { return nil }
        return LiveNativeUtilities.digest(value)
    }

    private static func hasCredentialHeaders(_ headers: [String: String]) -> Bool {
        headers.keys.contains { name in
            let name = name.lowercased()
            return ["auth", "cookie", "token", "secret", "session", "api-key", "apikey"].contains(where: name.contains)
        }
    }

    private var file: URL? { directory?.appendingPathComponent("resolutions-v1.json") }

    private func readDisk() -> [String: DiskEntry] {
        guard let file,
              let attributes = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              attributes.isRegularFile == true, let size = attributes.fileSize, size <= Self.maximumFileSize,
              let data = try? Data(contentsOf: file), data.count <= Self.maximumFileSize,
              let records = try? JSONDecoder().decode([String: DiskEntry].self, from: data) else { return [:] }
        return records
    }

    private func writeDisk(_ entries: [String: DiskEntry]) {
        guard let directory, let file else { return }
        guard !entries.isEmpty else { try? FileManager.default.removeItem(at: file); return }
        guard let data = try? JSONEncoder().encode(entries), data.count <= Self.maximumFileSize else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try data.write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch { /* A cache I/O failure must not stop playback. */ }
    }
}

private struct DiskEntry: Codable {
    let candidates: [DiskRendition]
    let selectedID: String
    let platformID: String
    let roomID: String
    let title: String
    let resolvedAt: Date
    let expires: Date

    init?(_ resolution: LiveRoomResolution, page: URL, expires: Date) {
        let room = resolution.room
        guard resolution.webCacheScope == .publicPlayback, room.sourceData == nil,
              MediaPersistence.canonicalWebVideoURL(room.pageURL) == page,
              Self.safeText(room.platform.id), Self.safeText(room.roomID), Self.safeText(room.title),
              resolution.candidates.count <= 64 else { return nil }
        candidates = resolution.candidates.compactMap { DiskRendition($0, page: page) }
        guard candidates.count == resolution.candidates.count, Set(candidates.map(\.id)).count == candidates.count,
              let selected = DiskRendition(resolution.selected, page: page), candidates.contains(selected) else { return nil }
        selectedID = selected.id
        platformID = room.platform.id
        roomID = room.roomID
        title = room.title
        resolvedAt = resolution.resolvedAt
        self.expires = expires
    }

    func restore(page: URL) -> LiveRoomResolution? {
        guard Self.safeText(platformID), Self.safeText(roomID), Self.safeText(title), candidates.count <= 64 else { return nil }
        let restored = candidates.compactMap { $0.restore(page: page) }
        guard restored.count == candidates.count, Set(restored.map(\.id)).count == restored.count,
              let selected = restored.first(where: { $0.id == selectedID }) else { return nil }
        let platform = LivePlatformMatcher.catalog.first(where: { $0.id == platformID })
            ?? FlayerLivePlatformInfo(id: platformID, displayName: page.host ?? "", brandColorHex: 0x687078)
        let room = LiveRoomInfo(platform: platform, roomID: roomID, pageURL: page, title: title, status: .replay)
        return .init(room: room, candidates: restored, selected: selected, warnings: [], resolvedAt: resolvedAt,
                     timing: .init(roomSeconds: 0, streamSeconds: 0, probeSeconds: 0), webCacheScope: .publicPlayback)
    }

    static func safeText(_ value: String) -> Bool {
        guard value.utf8.count <= 2_048, !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return false }
        let lower = value.lowercased()
        return !["://", "bearer ", "basic ", "cookie:", "authorization:", "token=", "password=", "signature=", "x-amz-", "x-goog-"]
            .contains(where: lower.contains)
    }
}

/// The playback fields stored on disk. No adapter data or raw resolver output is serialized.
private struct DiskRendition: Codable, Equatable {
    let id: String
    let variantID: String
    let label: String
    let url: URL
    let headers: [String: String]
    let audioURL: URL?
    let codec: String?
    let transport: LiveTransport
    let container: String
    let lineID: String
    let lineName: String
    let backupURLs: [URL]
    let expiresAt: Date?
    let requestedQualityRank: Int?
    let confirmedQualityRank: Int?
    let height: Int?
    let width: Int?
    let framesPerSecond: Double?
    let bitrate: Double?
    let dynamicRange: String?

    init?(_ item: LiveStreamCandidate, page: URL) {
        guard !item.requiresLogin, !item.isDRM, item.audioVideoComplete else { return nil }
        id = item.id; variantID = item.variantID; label = item.label; url = item.url; headers = item.headers; audioURL = item.audioURL
        codec = item.codec; transport = item.transport; container = item.container; lineID = item.lineID; lineName = item.lineName
        backupURLs = item.backupURLs; expiresAt = item.expiresAt; requestedQualityRank = item.requestedQualityRank
        confirmedQualityRank = item.confirmedQualityRank; height = item.height; width = item.width
        framesPerSecond = item.framesPerSecond; bitrate = item.bitrate; dynamicRange = item.dynamicRange
        guard isSafe(page: page) else { return nil }
    }

    func restore(page: URL) -> LiveStreamCandidate? {
        guard isSafe(page: page) else { return nil }
        return .init(id: id, variantID: variantID, label: label, url: url, headers: headers, audioURL: audioURL,
                     codec: codec, transport: transport, container: container, lineID: lineID, lineName: lineName,
                     backupURLs: backupURLs, expiresAt: expiresAt, requestedQualityRank: requestedQualityRank,
                     confirmedQualityRank: confirmedQualityRank, height: height, framesPerSecond: framesPerSecond,
                     bitrate: bitrate, dynamicRange: dynamicRange, width: width)
    }

    private func isSafe(page: URL) -> Bool {
        let text = [id, variantID, label, codec, container, lineID, lineName, dynamicRange].compactMap { $0 }
        let urls = [url, audioURL].compactMap { $0 } + backupURLs
        return text.allSatisfy(DiskEntry.safeText) && urls.count <= 10 && urls.allSatisfy(Self.publicURL)
            && headers.allSatisfy { Self.publicHeader($0.key, value: $0.value, page: page) }
    }

    private static func publicURL(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              (try? LiveURLPolicy.validatedURL(url.absoluteString)) != nil,
              parts.query == nil, parts.fragment == nil, url.absoluteString.utf8.count < 4_096,
              ResolutionLease.expiry(url) == nil, DiskEntry.safeText(parts.path) else { return false }
        return !ResolutionLease.hasCredentialPath(url)
    }

    private static func publicHeader(_ name: String, value: String, page: URL) -> Bool {
        // Only ordinary negotiation headers, keeping their original values so a hit is equivalent.
        switch name.lowercased() {
        case "referer", "origin":
            guard let address = URL(string: value) else { return false }
            return address == page || (publicURL(address) && address.host == page.host)
        case "accept": return ["*/*", "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"].contains(value)
        case "accept-encoding": return ["gzip, deflate", "gzip, deflate, br", "gzip, deflate, br, zstd", "identity"].contains(value)
        case "accept-language": return value.utf8.count <= 128 && value.range(of: #"^[A-Za-z]{2,3}(?:-[A-Za-z]{2,8})?(?:;q=[01](?:\.[0-9]{1,3})?)?(?:,[ ]*[A-Za-z]{2,3}(?:-[A-Za-z]{2,8})?(?:;q=[01](?:\.[0-9]{1,3})?)?)*$"#, options: .regularExpression) != nil
        case "sec-fetch-mode": return ["cors", "no-cors", "navigate", "same-origin"].contains(value)
        case "user-agent":
            return value == LiveNativeUtilities.browserUserAgent || (DiskEntry.safeText(value) && value.utf8.count <= 256
                && value.range(of: #"^Mozilla/5\.0 \([A-Za-z0-9_./ ;:+-]+\) (?:AppleWebKit|Gecko)/[0-9.]+(?:[ ()A-Za-z0-9_./;:+-]+)?$"#, options: .regularExpression) != nil)
        default: return false
        }
    }
}
