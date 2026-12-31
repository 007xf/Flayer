import Foundation
import CryptoKit

public struct BilibiliLiveAdapter: LiveSiteAdapter {
    public let platform = LivePlatformMatcher.info("bilibili")
    public init() {}
    public func match(_ url: URL) -> FlayerLivePlatformMatch? { LivePlatformMatcher.match(url, platform: platform) }
    public func resolveRoom(_ match: FlayerLivePlatformMatch, session: LiveHTTPSession) async throws -> LiveRoomInfo {
        var page = match.normalizedURL
        if page.host == "b23.tv" {
            page = try await session.get(page, platformID: platform.id, maximumBytes: 8 * 1024 * 1024).url
            guard let expanded = self.match(page), expanded.roomID != nil else { throw NativeLiveError(.liveUnsupportedSite, FL("此哔哩哔哩短链指向点播页面，无法按直播间打开")) }
        }
        guard let id = self.match(page)?.roomID else { throw NativeLiveError(.liveUnsupportedSite, FL("未识别到哔哩哔哩直播间号码")) }
        let endpoint = try LiveNativeUtilities.url("https://api.live.bilibili.com/room/v1/Room/room_init", ["id": id])
        let metadataURL = try LiveNativeUtilities.url("https://api.live.bilibili.com/room/v1/Room/get_info", ["room_id": id])
        async let metadataAttempt = try? session.json(metadataURL, platformID: platform.id, headers: headers)
        async let anonymousCookie = try? BilibiliWbiSigner.prepareAnonymousCookie(session: session)
        let root = try await session.json(endpoint, platformID: platform.id, headers: headers)
        guard LiveNativeUtilities.integer(root["code"]) == 0, let data = root["data"] as? [String: Any], let room = LiveNativeUtilities.integer(data["room_id"]) else {
            throw NativeLiveError(.livePlatformChanged, FL("哔哩哔哩房间信息不可用，请重试"))
        }
        let status = LiveNativeUtilities.integer(data["live_status"]) ?? 0
        if status == 0 { throw NativeLiveError(.liveOffline, FL("这个哔哩哔哩直播间尚未开播")) }
        if status == 2 { throw NativeLiveError(.liveOffline, FL("这个哔哩哔哩直播间正在轮播，当前没有正在进行的直播")) }
        if data["is_locked"] as? Bool == true || data["encrypted"] as? Bool == true { throw NativeLiveError(.liveLoginRequired, FL("此直播间受访问限制，请先在 Flayer 中登录并确认权限")) }
        var info = LiveRoomInfo(platform: platform, roomID: String(room), pageURL: URL(string: "https://live.bilibili.com/\(room)")!, title: FL("哔哩哔哩直播 \(room)"), status: .live, titleIsFallback: true)
        info.biliStreamerUID = LiveRoomStreamer.positiveUID(data["uid"])
        if let metadata = await metadataAttempt, let room = metadata["data"] as? [String: Any] {
            info.titleIsFallback = LiveNativeUtilities.clean(room["title"]).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            info.title = LiveNativeUtilities.clean(room["title"], fallback: info.title)
            info.viewerCount = LiveNativeUtilities.integer(room["online"])
            if let cover = room["user_cover"] as? String { info.avatarURL = URL(string: cover); info.coverURL = info.avatarURL }
            if let time = room["live_time"] as? String {
                let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = TimeZone(secondsFromGMT: 8 * 3600); formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
                info.startedAt = formatter.date(from: time)
            }
        }
        _ = await anonymousCookie
        try Task.checkCancellation()
        return info
    }
    private var headers: [String: String] { ["Referer": "https://live.bilibili.com/", "User-Agent": LiveNativeUtilities.browserUserAgent] }
    public func fetchStreams(_ room: LiveRoomInfo, session: LiveHTTPSession) async throws -> [LiveStreamCandidate] {
        // Obtain an anonymous fingerprint through the platform's public endpoint.
        var requestHeaders = headers
        if let cookie = await session.store.header(for: room.pageURL, platformID: platform.id) { requestHeaders["Cookie"] = cookie }
        else {
            do {
                let root = try await session.json(URL(string: "https://api.bilibili.com/x/frontend/finger/spi")!, platformID: platform.id, headers: headers)
                if let data = root["data"] as? [String: Any] {
                    let b3 = data["b_3"] as? String ?? "", b4 = data["b_4"] as? String ?? ""
                    if !b3.isEmpty { requestHeaders["Cookie"] = "buvid3=\(b3); buvid4=\(b4)" }
                }
            } catch is CancellationError { throw CancellationError() } catch { }
        }
        func playInfo(_ qn: Int) throws -> URL {
            try LiveNativeUtilities.url("https://api.live.bilibili.com/xlive/web-room/v2/index/getRoomPlayInfo", [
                "room_id": room.roomID, "protocol": "0,1", "format": "0,1,2", "codec": "0,1,2", "qn": String(qn), "platform": "web", "no_playurl": "0", "mask": "1", "dolby": "5", "panorama": "1"
            ])
        }
        let root = try await session.json(playInfo(Self.originalRank), platformID: platform.id, headers: requestHeaders)
        var candidates = try Self.decodeStreams(root, headers: headers, requestedRank: Self.originalRank)
        // A 4K tier is only listed in accept_qn; ask for it once and let the server
        // decide entitlement. A refusal or an answer no better keeps the first result.
        let confirmed = candidates.compactMap(\.confirmedQualityRank).max() ?? 0
        if let higher = Self.higherAcceptedRank(root, confirmed: max(confirmed, Self.originalRank), ceiling: Self.highestRequestedRank) {
            do {
                let upgraded = try Self.decodeStreams(await session.json(playInfo(higher), platformID: platform.id, headers: requestHeaders),
                                                      headers: headers, requestedRank: higher)
                if (upgraded.compactMap(\.confirmedQualityRank).max() ?? 0) > confirmed {
                    var seen = Set<String>()
                    candidates = (upgraded + candidates).filter { seen.insert($0.id).inserted }
                }
            } catch is CancellationError { throw CancellationError() } catch { }
        }
        return candidates
    }
    /// 原画. Always requested first; the server answers with what the viewer may watch.
    static let originalRank = 10000
    /// 4K. 30000 (杜比视界) is not requested: the mpv OpenGL path cannot reshape Dolby Vision.
    static let highestRequestedRank = 20000
    /// The best accept_qn above `confirmed` and at most `ceiling`, or nil.
    public static func higherAcceptedRank(_ root: [String: Any], confirmed: Int?, ceiling: Int) -> Int? {
        let data = root["data"] as? [String: Any]
        let play = (data?["playurl_info"] as? [String: Any])?["playurl"] as? [String: Any]
        var accepted = Set<Int>()
        for stream in play?["stream"] as? [[String: Any]] ?? [] {
            for format in stream["format"] as? [[String: Any]] ?? [] {
                for codec in format["codec"] as? [[String: Any]] ?? [] {
                    for value in codec["accept_qn"] as? [Any] ?? [] { if let qn = LiveNativeUtilities.integer(value) { accepted.insert(qn) } }
                }
            }
        }
        return accepted.filter { $0 > (confirmed ?? 0) && $0 <= ceiling }.max()
    }
    public static func decodeStreams(_ root: [String: Any], headers: [String: String], requestedRank: Int) throws -> [LiveStreamCandidate] {
        guard LiveNativeUtilities.integer(root["code"]) == 0, let data = root["data"] as? [String: Any] else {
            let code = LiveNativeUtilities.integer(root["code"]) ?? -1
            throw NativeLiveError(code == -101 || code == 60004 ? .liveLoginRequired : .livePlatformChanged, code == -101 || code == 60004 ? FL("此直播档位需要登录权限") : FL("哔哩哔哩取流接口发生变化或暂时不可用"))
        }
        guard let playInfo = data["playurl_info"] as? [String: Any], let play = playInfo["playurl"] as? [String: Any], let streams = play["stream"] as? [[String: Any]] else {
            throw NativeLiveError(.liveNoPlayableStream, FL("此哔哩哔哩直播间暂未返回可播放的流"))
        }
        var labels: [Int: String] = [:]
        for q in play["g_qn_desc"] as? [[String: Any]] ?? [] {
            if let rank = LiveNativeUtilities.integer(q["qn"]), let label = q["desc"] as? String { labels[rank] = label }
        }
        var candidates: [LiveStreamCandidate] = []
        for stream in streams {
            let protocolName = stream["protocol_name"] as? String ?? ""
            for format in stream["format"] as? [[String: Any]] ?? [] {
                let container = format["format_name"] as? String ?? ""
                for codec in format["codec"] as? [[String: Any]] ?? [] {
                    guard let base = codec["base_url"] as? String else { continue }
                    let current = LiveNativeUtilities.integer(codec["current_qn"])
                    let codecName = codec["codec_name"] as? String ?? "avc"
                    for line in codec["url_info"] as? [[String: Any]] ?? [] {
                        guard let host = line["host"] as? String, let extra = line["extra"] as? String,
                              let url = try? LiveURLPolicy.validatedURL(host + base + extra) else { continue }
                        let lineID = url.host ?? "cdn"
                        let variant = "bili.\(current.map(String.init) ?? "unknown").\(codecName).\(container)"
                        let label = current.flatMap { labels[$0] } ?? (current.map { FL("档位 \($0)") } ?? FL("服务端未确认档位"))
                        candidates.append(.init(id: variant + "." + lineID, variantID: variant, label: label,
                            url: url, headers: headers, codec: codecName, transport: protocolName == "http_stream" ? .flv : .hls,
                            container: container, lineID: lineID, lineName: lineID.contains("mcdn") ? FL("备用边缘线路") : lineID.contains("gotcha") ? FL("主 CDN") : "CDN \(lineID)",
                            expiresAt: LiveNativeUtilities.expiry(url), requestedQualityRank: requestedRank,
                            confirmedQualityRank: current))
                    }
                }
            }
        }
        guard !candidates.isEmpty else { throw NativeLiveError(.liveNoPlayableStream, FL("未取得当前内核可播放的哔哩哔哩直播流")) }
        return candidates
    }
}

/// Pure signing module, based on Streamlink's public protocol implementation (BSD-2-Clause, Copyright (c)
/// 2011-2016 Christopher Rosell, 2016-2026 Streamlink Team; the notice is in THIRD_PARTY_NOTICES.md).
/// This is the normal public CDN signature and does not unlock paid/DRM streams.
public enum HuyaSigner {
    public static func parameters(antiCode: String, streamName: String, bitrate: Int,
                                  uid: UInt64, timestampMilliseconds: UInt64, codec: String = "264") throws -> [URLQueryItem] {
        let code = antiCode.replacingOccurrences(of: "&amp;", with: "&")
        let fields = URLComponents(string: "https://example.invalid/?" + code)?.queryItems ?? []
        func value(_ key: String) -> String { fields.first { $0.name == key }?.value ?? "" }
        let fm = value("fm").removingPercentEncoding ?? value("fm")
        guard let data = Data(base64Encoded: fm), let decoded = String(data: data, encoding: .utf8),
              let prefix = decoded.split(separator: "_").first, !value("wsTime").isEmpty else {
            throw NativeLiveError(.livePlatformChanged, FL("虎牙签名参数发生变化，请更新解析组件"))
        }
        let converted = ((uid << 8) | (uid >> 24)) & 0xFFFFFFFF
        let seqid = uid + timestampMilliseconds, ctype = value("ctype").isEmpty ? "huya_live" : value("ctype")
        let hash = md5("\(seqid)|\(ctype)|100")
        let secret = md5("\(prefix)_\(converted)_\(streamName)_\(hash)_\(value("wsTime"))")
        let values = ["wsSecret": secret, "wsTime": value("wsTime"), "ctype": ctype, "fs": value("fs"),
                      "seqid": String(seqid), "u": String(converted), "sdk_sid": String(timestampMilliseconds),
                      "ratio": String(bitrate), "t": "100", "ver": "1", "sv": "2401090219", "codec": codec]
        return values.keys.sorted().map { URLQueryItem(name: $0, value: values[$0]) }
    }
    private static func md5(_ text: String) -> String { Insecure.MD5.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
}

public struct HuyaLiveAdapter: LiveSiteAdapter {
    public let platform = LivePlatformMatcher.info("huya")
    public init() {}
    public func match(_ url: URL) -> FlayerLivePlatformMatch? { LivePlatformMatcher.match(url, platform: platform) }
    public func resolveRoom(_ match: FlayerLivePlatformMatch, session: LiveHTTPSession) async throws -> LiveRoomInfo {
        let response = try await session.get(match.normalizedURL, platformID: platform.id)
        let html = String(decoding: response.data, as: UTF8.self)
        let root = try Self.streamObject(html)
        return try Self.decodeRoom(root, pageURL: match.normalizedURL, roomID: match.roomID ?? "")
    }
    public static func decodeRoom(_ root: [String: Any], pageURL: URL, roomID: String) throws -> LiveRoomInfo {
        guard let first = (root["data"] as? [[String: Any]])?.first, let info = first["gameLiveInfo"] as? [String: Any] else {
            throw NativeLiveError(.liveOffline, FL("这个虎牙房间当前没有直播"))
        }
        if LiveNativeUtilities.integer(info["isSecret"]) == 1 || info["isSecret"] as? Bool == true {
            throw NativeLiveError(.liveLoginRequired, FL("此虎牙直播间受访问限制，请先在“设置 › 账号”中登录并确认权限"))
        }
        if LiveNativeUtilities.integer(info["liveId"]) == 0 { throw NativeLiveError(.liveOffline, FL("这个虎牙房间尚未开播")) }
        guard !(first["gameStreamInfoList"] as? [[String: Any]] ?? []).isEmpty else {
            throw NativeLiveError(.liveOffline, FL("这个虎牙房间当前没有公开直播流，旧的直播场次编号不代表正在开播"))
        }
        return .init(platform: LivePlatformMatcher.info("huya"), roomID: roomID, pageURL: pageURL,
            title: LiveNativeUtilities.clean(info["roomName"], fallback: FL("虎牙直播")), streamer: LiveNativeUtilities.clean(info["nick"]),
            viewerCount: LiveNativeUtilities.integer(info["totalCount"]), status: .live,
            sourceData: try JSONSerialization.data(withJSONObject: root), titleIsFallback: LiveNativeUtilities.clean(info["roomName"]).isEmpty)
    }
    public func fetchStreams(_ room: LiveRoomInfo, session: LiveHTTPSession) async throws -> [LiveStreamCandidate] {
        guard let data = room.sourceData else { throw NativeLiveError(.livePlatformChanged, FL("虎牙直播信息不完整")) }
        return try Self.decodeStreams(LiveNativeUtilities.object(data))
    }
    public static func streamObject(_ html: String) throws -> [String: Any] {
        let expression = try NSRegularExpression(pattern: #"(?:\"stream\"|\bstream)\s*:\s*"#)
        for match in expression.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let end = Range(match.range, in: html)?.upperBound else { continue }
            if let raw = LiveScriptJSON.value(in: html, at: end) {
                if let dict = raw as? [String: Any], dict["data"] != nil { return dict }
                if let encoded = raw as? String, let bytes = Data(base64Encoded: encoded),
                   let dict = try? LiveNativeUtilities.object(bytes), dict["data"] != nil { return dict }
            }
        }
        if html.contains("该主播还未开播") || html.contains("主播不在") { throw NativeLiveError(.liveOffline, FL("这个虎牙房间尚未开播")) }  // l10n-ignore
        throw NativeLiveError(.livePlatformChanged, FL("虎牙页面格式发生变化，原生解析暂不可用"))
    }
    public static func decodeStreams(_ root: [String: Any], now: Date = Date(), uid: UInt64 = UInt64.random(in: 12340000...12349999)) throws -> [LiveStreamCandidate] {
        guard let first = (root["data"] as? [[String: Any]])?.first, let streams = first["gameStreamInfoList"] as? [[String: Any]] else {
            throw NativeLiveError(.liveNoPlayableStream, FL("虎牙未返回可播放的线路"))
        }
        let qualities = root["vMultiStreamInfo"] as? [[String: Any]] ?? [["iBitRate": 0, "sDisplayName": FL("原画")]]
        var candidates: [LiveStreamCandidate] = []
        for line in streams {
            guard let cdn = line["sCdnType"] as? String, let stream = line["sStreamName"] as? String,
                  let base = line["sFlvUrl"] as? String, let suffix = line["sFlvUrlSuffix"] as? String,
                  let anti = line["sFlvAntiCode"] as? String,
                  var components = URLComponents(string: (base.hasPrefix("//") ? "https:" + base : base) + "/" + stream + "." + suffix) else { continue }
            components.scheme = "https"
            for quality in qualities {
                let rate = LiveNativeUtilities.integer(quality["iBitRate"]) ?? 0
                // iCodecType 1 marks Huya's HEVC tiers (4K/2K/HDR); they are only served when asked for 265.
                let hevc = LiveNativeUtilities.integer(quality["iCodecType"]) == 1
                components.queryItems = try HuyaSigner.parameters(antiCode: anti, streamName: stream, bitrate: rate, uid: uid,
                                                                  timestampMilliseconds: UInt64(now.timeIntervalSince1970 * 1000), codec: hevc ? "265" : "264")
                guard let rawURL = components.url, let url = try? LiveURLPolicy.validatedURL(rawURL.absoluteString) else { continue }
                let variant = "huya.\(rate)." + (hevc ? "hevc" : "avc")
                let label = LiveNativeUtilities.clean(quality["sDisplayName"], fallback: rate == 0 ? FL("原画请求") : "\(rate) kbps")
                let hdr = (LiveNativeUtilities.integer(quality["iCompatibleFlag"]) ?? 0) & 0x6000 != 0 || label.uppercased().contains("HDR")
                candidates.append(.init(id: variant + "." + cdn, variantID: variant,
                    label: label,
                    url: url, headers: ["User-Agent": LiveNativeUtilities.browserUserAgent, "Referer": "https://www.huya.com/", "Origin": "https://www.huya.com"],
                    codec: hevc ? "hevc" : "avc", transport: .flv, container: "flv", lineID: cdn, expiresAt: LiveNativeUtilities.expiry(url),
                    requestedQualityRank: qualityRank(label: label, rate: rate), confirmedQualityRank: nil,
                    bitrate: rate > 0 ? Double(rate) * 1000 : nil, dynamicRange: hdr ? "HDR" : nil))
            }
        }
        guard !candidates.isEmpty else { throw NativeLiveError(.liveNoPlayableStream, FL("虎牙未返回可播放的公开直播流")) }
        return candidates
    }

    /// The original stream (iBitRate 0) stays the default: on 2026-11-05 the HEVC
    /// 4K/2K tiers of a public room answered 403 on most CDN lines for an anonymous
    /// viewer and opened in about a third of attempts. They rank next, so the
    /// quality menu offers them, then plain bitrate tiers. An HDR tier and its SDR
    /// twin (20100 and 20000) share a rank, so the SDR-output preference decides.
    public static func qualityRank(label: String, rate: Int) -> Int {
        let name = label.uppercased()
        if rate == 0 { return 5_000_000 }
        if name.contains("4K") || name.contains("2160") { return 4_000_000 + rate / 1000 * 1000 }
        if name.contains("2K") || name.contains("1440") { return 2_000_000 + rate / 1000 * 1000 }
        return rate
    }
}

public enum DouyuSigner {
    public static func authentication(roomID: String, timestamp: Int, key: String, random: String, rounds: Int, special: Bool) throws -> String {
        guard (0...1000).contains(rounds), key.count <= 4096, random.count <= 4096 else { throw NativeLiveError(.livePlatformChanged, FL("斗鱼签名参数不受支持")) }
        var value = random
        for _ in 0..<rounds { value = md5(value + key) }
        return md5(value + key + (special ? "" : roomID + String(timestamp)))
    }
    private static func md5(_ text: String) -> String { Insecure.MD5.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
}

public struct DouyuLiveAdapter: LiveSiteAdapter {
    public let platform = LivePlatformMatcher.info("douyu")
    public init() {}
    public func match(_ url: URL) -> FlayerLivePlatformMatch? { LivePlatformMatcher.match(url, platform: platform) }
    public func resolveRoom(_ match: FlayerLivePlatformMatch, session: LiveHTTPSession) async throws -> LiveRoomInfo {
        guard let id = match.roomID else { throw NativeLiveError(.liveUnsupportedSite, FL("未识别到斗鱼房间号码")) }
        let root = try await session.json(URL(string: "https://www.douyu.com/betard/\(id)")!, platformID: platform.id,
                                          headers: ["Referer": "https://www.douyu.com/"])
        guard let room = root["room"] as? [String: Any] else { throw NativeLiveError(.livePlatformChanged, FL("斗鱼房间信息发生变化")) }
        if LiveNativeUtilities.integer(room["show_status"]) != 1 { throw NativeLiveError(.liveOffline, FL("这个斗鱼房间尚未开播")) }
        if LiveNativeUtilities.integer(room["videoLoop"]) == 1 { throw NativeLiveError(.liveOffline, FL("这个斗鱼房间正在轮播")) }
        return .init(platform: platform, roomID: LiveNativeUtilities.integer(room["room_id"]).map(String.init) ?? id,
            pageURL: match.normalizedURL, title: LiveNativeUtilities.clean(room["room_name"], fallback: FL("斗鱼直播")),
            streamer: LiveNativeUtilities.clean(room["nickname"]), viewerCount: LiveNativeUtilities.integer(room["online"]), status: .live,
            titleIsFallback: LiveNativeUtilities.clean(room["room_name"]).isEmpty)
    }
    public func fetchStreams(_ room: LiveRoomInfo, session: LiveHTTPSession) async throws -> [LiveStreamCandidate] {
        let did = await session.store.anonymousDeviceID(platformID: platform.id)
        let endpoint = try LiveNativeUtilities.url("https://www.douyu.com/wgapi/livenc/liveweb/websec/getEncryption", ["did": did])
        let response = try await session.get(endpoint, platformID: platform.id, headers: ["Referer": "https://www.douyu.com/"])
        let root = try LiveNativeUtilities.object(response.data)
        guard LiveNativeUtilities.integer(root["error"]) == 0, let encryption = root["data"] as? [String: Any],
              let key = encryption["key"] as? String, let random = encryption["rand_str"] as? String,
              let rounds = LiveNativeUtilities.integer(encryption["enc_time"]), let encData = encryption["enc_data"] as? String else {
            throw NativeLiveError(.livePlatformChanged, FL("斗鱼签名接口发生变化，请更新解析组件"))
        }
        let timestamp = Int((response.serverDate ?? Date()).timeIntervalSince1970)
        let auth = try DouyuSigner.authentication(roomID: room.roomID, timestamp: timestamp, key: key, random: random,
            rounds: rounds, special: LiveNativeUtilities.integer(encryption["is_special"]) == 1)
        let body = ["enc_data": encData, "tt": String(timestamp), "did": did, "auth": auth, "cdn": "", "rate": "0", "hevc": "0", "fa": "0", "ive": "0"]
        var components = URLComponents(); components.queryItems = body.keys.sorted().map { URLQueryItem(name: $0, value: body[$0]) }
        let payload = Data((components.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
        let playURL = URL(string: "https://www.douyu.com/lapi/live/getH5PlayV1/\(room.roomID)")!
        var requestHeaders = ["Content-Type": "application/x-www-form-urlencoded", "Referer": "https://www.douyu.com/", "User-Agent": LiveNativeUtilities.browserUserAgent]
        let existingCookie = await session.store.header(for: playURL, platformID: platform.id)
        requestHeaders["Cookie"] = (existingCookie.map { $0 + "; " } ?? "") + "acf_did=\(did); dy_did=\(did)"
        let response2 = try await session.request(playURL, platformID: platform.id, method: "POST", headers: requestHeaders, body: payload)
        let firstRoot = try LiveNativeUtilities.object(response2.data)
        var candidates = try Self.decodeStreams(firstRoot)
        if let firstData = firstRoot["data"] as? [String: Any] {
            let rates = (firstData["multirates"] as? [[String: Any]] ?? []).compactMap { row -> (Int, Int)? in
                guard let rate = LiveNativeUtilities.integer(row["rate"]), rate != 0 else { return nil }
                return (rate, LiveNativeUtilities.integer(row["bit"]) ?? 0)
            }.prefix(3)
            let cdns = (firstData["cdnsWithName"] as? [[String: Any]] ?? []).compactMap { $0["cdn"] as? String }.prefix(2)
            var jobs: [(Int, Int, String)] = rates.map { ($0.0, $0.1, "") }
            jobs += cdns.map { (0, 0, $0) }
            let requestBody = body, safeHeaders = requestHeaders
            let additional = await withTaskGroup(of: [LiveStreamCandidate].self, returning: [LiveStreamCandidate].self) { group in
                for (rate, bitrate, cdn) in jobs {
                    group.addTask {
                        do {
                            var values = requestBody; values["rate"] = String(rate); values["cdn"] = cdn
                            var encoded = URLComponents(); encoded.queryItems = values.keys.sorted().map { URLQueryItem(name: $0, value: values[$0]) }
                            let bytes = Data((encoded.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
                            let response = try await session.request(playURL, platformID: "douyu", method: "POST", headers: safeHeaders, body: bytes)
                            return try Self.decodeStreams(LiveNativeUtilities.object(response.data), requestedRate: rate, requestedBitrate: bitrate)
                        } catch { return [] }
                    }
                }
                var found: [LiveStreamCandidate] = []
                for await result in group { found += result }
                return found
            }
            try Task.checkCancellation()
            candidates += additional
        }
        var seen = Set<String>()
        return candidates.filter { seen.insert($0.id).inserted }
    }
    public static func decodeStreams(_ root: [String: Any], requestedRate: Int = 0, requestedBitrate: Int = 0) throws -> [LiveStreamCandidate] {
        guard LiveNativeUtilities.integer(root["error"]) == 0, let data = root["data"] as? [String: Any],
              let base = data["rtmp_url"] as? String, let path = data["rtmp_live"] as? String,
              let url = try? LiveURLPolicy.validatedURL(base + "/" + path) else {
            let error = LiveNativeUtilities.integer(root["error"]) ?? -1
            throw NativeLiveError([102, 104, 105].contains(error) ? .liveLoginRequired : .liveNoPlayableStream,
                                  [102, 104, 105].contains(error) ? FL("斗鱼要求登录或直播访问权限") : FL("斗鱼暂未返回可播放的直播流"))
        }
        let rate = LiveNativeUtilities.integer(data["rate"])
        let qualities = data["multirates"] as? [[String: Any]] ?? []
        let quality = qualities.first { LiveNativeUtilities.integer($0["rate"]) == rate }
        let rank = quality.flatMap { LiveNativeUtilities.integer($0["bit"]) }
        let cdn = data["cdn"] as? String ?? url.host ?? "default"
        let variant = "douyu.\(rate.map(String.init) ?? "requested-" + String(requestedRate)).avc"
        return [.init(id: variant + "." + cdn, variantID: variant,
            label: quality.map { LiveNativeUtilities.clean($0["name"], fallback: FL("自动")) } ?? FL("自动（服务端未确认档位）"),
            url: url, headers: ["User-Agent": LiveNativeUtilities.browserUserAgent, "Referer": "https://www.douyu.com/"],
            codec: "avc", transport: .flv, container: "flv", lineID: cdn, expiresAt: LiveNativeUtilities.expiry(url),
            requestedQualityRank: requestedRate == 0 ? Int.max : requestedBitrate, confirmedQualityRank: rank, bitrate: rank.map { Double($0) * 1000 })]
    }
}

public struct DouyinLiveAdapter: LiveSiteAdapter {
    public let platform = LivePlatformMatcher.info("douyin")
    public init() {}
    public func match(_ url: URL) -> FlayerLivePlatformMatch? { LivePlatformMatcher.match(url, platform: platform) }
    public func resolveRoom(_ match: FlayerLivePlatformMatch, session: LiveHTTPSession) async throws -> LiveRoomInfo {
        let nonce = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(21)).lowercased()
        let existing = await session.store.header(for: match.normalizedURL, platformID: platform.id)
        let response = try await session.get(match.normalizedURL, platformID: platform.id,
            headers: ["Cookie": existing ?? "__ac_nonce=\(nonce)", "User-Agent": LiveNativeUtilities.browserUserAgent])
        guard let expanded = self.match(response.url), expanded.roomID != nil else { throw NativeLiveError(.liveUnsupportedSite, FL("抖音短链未指向可识别的直播间")) }
        let room = try Self.roomObject(String(decoding: response.data, as: UTF8.self))
        guard LiveNativeUtilities.integer(room["status"]) == 2 else { throw NativeLiveError(.liveOffline, FL("这个抖音直播间尚未开播")) }
        let owner = room["owner"] as? [String: Any]
        return .init(platform: platform, roomID: room["id_str"] as? String ?? expanded.roomID ?? "", pageURL: response.url,
            title: LiveNativeUtilities.clean(room["title"], fallback: FL("抖音直播")), streamer: LiveNativeUtilities.clean(owner?["nickname"]),
            viewerCount: LiveNativeUtilities.integer(room["user_count"]), status: .live,
            sourceData: try JSONSerialization.data(withJSONObject: room), titleIsFallback: LiveNativeUtilities.clean(room["title"]).isEmpty)
    }
    public func fetchStreams(_ room: LiveRoomInfo, session: LiveHTTPSession) async throws -> [LiveStreamCandidate] {
        guard let data = room.sourceData else { throw NativeLiveError(.livePlatformChanged, FL("抖音直播数据不完整")) }
        return try Self.decodeStreams(LiveNativeUtilities.object(data))
    }
    public static func roomObject(_ html: String) throws -> [String: Any] {
        // ICU regex capture of megabyte-sized escaped RSC strings can silently
        // hit backtracking limits. Scan JSON string boundaries in linear time.
        let marker = "self.__pace_f.push(["
        var cursor = html.startIndex
        while cursor < html.endIndex, let frame = html.range(of: marker, range: cursor..<html.endIndex) {
            guard let comma = html[frame.upperBound...].firstIndex(of: ",") else { break }
            cursor = html.index(after: comma)
            guard let decoded = LiveScriptJSON.value(in: html, at: cursor) as? String,
                  decoded.contains("roomStore"), let colon = decoded.firstIndex(of: ":"),
                  let object = LiveScriptJSON.value(in: decoded, at: decoded.index(after: colon)),
                  let room = LiveScriptJSON.findRoom(in: object) else { continue }
            return room
        }
        if let regex = try? NSRegularExpression(pattern: #"<script[^>]*id=[\"']RENDER_DATA[\"'][^>]*>(.*?)</script>"#, options: .dotMatchesLineSeparators),
           let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)), let range = Range(match.range(at: 1), in: html),
           let decoded = String(html[range]).removingPercentEncoding, let object = try? JSONSerialization.jsonObject(with: Data(decoded.utf8)),
           let room = LiveScriptJSON.findRoom(in: object) { return room }
        throw NativeLiveError(.livePlatformChanged, FL("抖音页面签名或格式已变化，将尝试后备解析器"))
    }
    /// pull_data.stream_data quality keys; "ao" (audio only) is never offered.
    static let streamDataQualities: [(key: String, rank: Int, label: String)] = [
        ("origin", 12000, FL("原画")), ("uhd", 10000, FL("蓝光")), ("hd", 8000, FL("超清")), ("sd", 2000, FL("高清")), ("ld", 1000, FL("标清")), ("md", 500, FL("流畅"))
    ]
    public static func decodeStreams(_ room: [String: Any]) throws -> [LiveStreamCandidate] {
        guard let stream = room["stream_url"] as? [String: Any] else { throw NativeLiveError(.liveNoPlayableStream, FL("抖音未返回公开可播放的直播流")) }
        var result: [LiveStreamCandidate] = []
        var seenURLs = Set<String>()
        func append(_ key: String, label: String, raw: String, transport: LiveTransport, rank: Int?,
                    codec: String? = "avc", height: Int? = nil, bitrate: Double? = nil) {
            guard var components = URLComponents(string: raw) else { return }; components.scheme = "https"
            guard let rawURL = components.url, let url = try? LiveURLPolicy.validatedURL(rawURL.absoluteString),
                  seenURLs.insert(url.absoluteString).inserted else { return }
            let variant = "douyin.\(key.lowercased())", line = url.host ?? "default"
            result.append(.init(id: variant + "." + line, variantID: variant, label: label,
                url: url, headers: ["User-Agent": LiveNativeUtilities.browserUserAgent, "Referer": "https://live.douyin.com/"],
                codec: codec, transport: transport, container: transport.rawValue, lineID: line,
                expiresAt: LiveNativeUtilities.expiry(url), confirmedQualityRank: rank, height: height, bitrate: bitrate))
        }
        // live_core_sdk_data.pull_data.stream_data (a JSON string) is the only place
        // 原画 ("origin") and each tier's resolution, codec and bitrate are listed.
        let pull = (stream["live_core_sdk_data"] as? [String: Any])?["pull_data"] as? [String: Any]
        if let text = pull?["stream_data"] as? String, let object = try? LiveNativeUtilities.object(Data(text.utf8)),
           let data = object["data"] as? [String: Any] {
            var names: [String: String] = [:]
            for quality in (pull?["options"] as? [String: Any])?["qualities"] as? [[String: Any]] ?? [] {
                if let key = quality["sdk_key"] as? String, let name = quality["name"] as? String { names[key] = LiveNativeUtilities.clean(name) }
            }
            for quality in streamDataQualities {
                guard let main = (data[quality.key] as? [String: Any])?["main"] as? [String: Any] else { continue }
                let flv = main["flv"] as? String ?? "", hls = main["hls"] as? String ?? ""
                guard !flv.isEmpty || !hls.isEmpty else { continue }
                let params = main["sdk_params"] as? [String: Any]
                    ?? (main["sdk_params"] as? String).flatMap { try? LiveNativeUtilities.object(Data($0.utf8)) } ?? [:]
                let label = names[quality.key].flatMap { $0.isEmpty ? nil : $0 } ?? quality.label
                append(quality.key, label: label, raw: flv.isEmpty ? hls : flv, transport: flv.isEmpty ? .hls : .flv, rank: quality.rank,
                       codec: LiveNativeUtilities.codecName(params["VCodec"] as? String) ?? "avc",
                       height: Self.qualityHeight(params["resolution"]), bitrate: Self.bitrate(params["vbitrate"]))
            }
        }
        let ranks = ["ORIGION": 12000, "FULL_HD1": 10000, "HD1": 8000, "SD2": 2000, "SD1": 1000]
        for (key, raw) in (stream["flv_pull_url"] as? [String: String] ?? [:]).sorted(by: { $0.key < $1.key }) {
            append(key, label: key, raw: raw, transport: .flv, rank: ranks[key.uppercased()])
        }
        guard !result.isEmpty else { throw NativeLiveError(.liveNoPlayableStream, FL("抖音未返回公开可播放的直播流")) }
        return result
    }
    /// "WxH" to a quality class: the shorter side, so a portrait 1080x1920 room is 1080p.
    static func qualityHeight(_ value: Any?) -> Int? {
        guard let text = value as? String else { return nil }
        let sides = text.lowercased().split(separator: "x").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard sides.count == 2, let shorter = sides.min(), shorter > 0 else { return nil }
        return shorter
    }
    /// sdk_params vbitrate is bits per second; small values are read as kbit/s.
    static func bitrate(_ value: Any?) -> Double? {
        guard let number = LiveNativeUtilities.integer(value), number > 0 else { return nil }
        return Double(number < 100_000 ? number * 1000 : number)
    }
}

/// Parses JSON values in script assignments without executing website JavaScript.
public enum LiveScriptJSON {
    public static func value(in source: String, at start: String.Index) -> Any? {
        var index = start
        while index < source.endIndex, source[index].isWhitespace { index = source.index(after: index) }
        guard index < source.endIndex else { return nil }
        let begin = index
        if source[index] == "\"" {
            index = source.index(after: index); var escaped = false
            while index < source.endIndex {
                let c = source[index]
                if c == "\"", !escaped {
                    let end = source.index(after: index)
                    return try? JSONSerialization.jsonObject(with: Data(source[begin..<end].utf8), options: .fragmentsAllowed)
                }
                if c == "\\" { escaped.toggle() } else { escaped = false }
                index = source.index(after: index)
            }
        } else if source[index] == "{" || source[index] == "[" {
            var depth = 0, quoted = false, escaped = false
            while index < source.endIndex {
                let c = source[index]
                if quoted {
                    if c == "\"", !escaped { quoted = false }
                    if c == "\\" { escaped.toggle() } else { escaped = false }
                } else if c == "\"" { quoted = true }
                else if c == "{" || c == "[" { depth += 1 }
                else if c == "}" || c == "]" {
                    depth -= 1
                    if depth == 0 { return try? JSONSerialization.jsonObject(with: Data(source[begin...index].utf8)) }
                }
                index = source.index(after: index)
            }
        }
        return nil
    }
    public static func findRoom(in object: Any, depth: Int = 0) -> [String: Any]? {
        guard depth < 40 else { return nil }
        if let dict = object as? [String: Any] {
            // In the existing hydration envelope the room is identified by its position, not a nonessential title.
            if let store = dict["roomStore"] as? [String: Any], let info = store["roomInfo"] as? [String: Any],
               let room = info["room"] as? [String: Any], room["status"] != nil, room["id_str"] != nil { return room }
            if dict["status"] != nil, dict["id_str"] != nil, dict["title"] != nil { return dict }
            for key in dict.keys.sorted() { if let room = findRoom(in: dict[key]!, depth: depth + 1) { return room } }
        }
        if let array = object as? [Any] { for item in array { if let room = findRoom(in: item, depth: depth + 1) { return room } } }
        return nil
    }
}
