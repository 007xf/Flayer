import Foundation

/// Optional third parser. Does not extend the legacy LiveProvider enum, start a
/// Python interpreter from PATH, install packages, or claim a helper is bundled.
public struct StreamGetLiveBridge: Sendable {
    public static let platformIDs: Set<String> = ["kuaishou", "acfun", "yy", "weibo"]
    public let executable: URL?
    private let runner: any LiveToolRunning
    public init(executable: URL? = BackendToolLocator.executable("flayer-streamget"),
                runner: any LiveToolRunning = LiveProcessRunner()) {
        self.executable = executable; self.runner = runner
    }
    public var isAvailable: Bool { executable != nil }
    /// Offline startup handshake, not evidence that any platform currently works.
    public func isOperational() async -> Bool {
        guard let executable else { return false }
        do {
            let result = try await runner.run(executable: executable, arguments: ["--capabilities"], timeout: 10)
            guard result.exitCode == 0, result.stdout.count <= 65536,
                  let root = try JSONSerialization.jsonObject(with: result.stdout) as? [String: Any],
                  root["protocol"] as? String == "flayer-streamget-v1",
                  root["hardenedNetwork"] as? Bool == true, root["sharedCookiesDisabled"] as? Bool == true,
                  let platforms = root["platforms"] as? [String] else { return false }
            return Self.platformIDs.isSubset(of: Set(platforms))
        } catch { return false }
    }

    public struct Resolution: Sendable {
        public let title: String
        public let streamer: String?
        public let isLive: Bool
        public let candidates: [LiveStreamCandidate]
        let payload: Data
    }

    public func resolve(url: URL, platformID: String, cookie: String? = nil, quality: String = "OD") async throws -> Resolution {
        guard Self.platformIDs.contains(platformID) else { throw NativeLiveError(.liveUnsupportedSite, FL("第三解析器未启用此平台")) }
        let page = try LiveURLPolicy.validatedURL(url.absoluteString)
        guard LivePlatformMatcher.catalog.first(where: { $0.id == platformID }).flatMap({ LivePlatformMatcher.match(page, platform: $0) }) != nil else {
            throw NativeLiveError(.liveUnsupportedSite, FL("网页与第三解析器的平台不匹配"))
        }
        guard let executable else { throw NativeLiveError(.liveDependencyMissing, FL("尚未安装可选解析器 flayer-streamget")) }
        guard ["OD", "UHD", "HD", "SD", "LD"].contains(quality) else {
            throw NativeLiveError(.liveNoPlayableStream, FL("第三解析器的请求画质无效"))
        }
        let ownedCookie = cookie ?? ""
        guard ownedCookie.utf8.count <= 8192,
              !ownedCookie.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw NativeLiveError(.permissionDenied, FL("直播会话头部无效"))
        }
        if platformID == "weibo", ownedCookie.isEmpty {
            throw NativeLiveError(.liveLoginRequired, FL("微博解析仅使用 Flayer 自己的会话，请先在“设置 › 账号”中登录微博"))
        }
        let input = try StreamGetPrivateRequestInput(url: page, platformID: platformID, cookie: ownedCookie, quality: quality)
        defer { input.cleanup() }
        let result: LiveToolOutput
        do { result = try await runner.run(executable: executable, arguments: ["--request-file", input.file.path], timeout: 25) }
        catch is CancellationError { throw CancellationError() }
        catch LiveResolverError.cancelled { throw CancellationError() }
        catch LiveResolverError.timedOut { throw NativeLiveError(.timeout, FL("第三解析器响应超时")) }
        catch LiveResolverError.outputTooLarge { throw NativeLiveError(.livePlatformChanged, FL("第三解析器响应超过限制")) }
        catch { throw NativeLiveError(.liveDependencyMissing, FL("无法启动可选第三解析器，请检查安装路径")) }
        guard result.stdout.count <= 4 * 1024 * 1024,
              let root = try? JSONSerialization.jsonObject(with: result.stdout) as? [String: Any] else {
            throw NativeLiveError(.livePlatformChanged, FL("第三解析器返回格式无效"))
        }
        if root["ok"] as? Bool != true {
            let raw = (root["error"] as? [String: Any])?["category"] as? String
            switch raw {
            case "liveLoginRequired": throw NativeLiveError(.liveLoginRequired, FL("平台需要在 Flayer 中登录或手动完成访问验证"))
            case "liveRegionBlocked": throw NativeLiveError(.liveRegionBlocked, FL("此直播在当前地区不可用"))
            case "liveOffline": throw NativeLiveError(.liveOffline, FL("此直播间当前未开播"))
            case "drmProtected": throw NativeLiveError(.drmProtected, FL("此内容受 DRM 保护，第三解析器不会绕过"))
            case "permissionDenied": throw NativeLiveError(.permissionDenied, FL("第三解析器拒绝了无效请求或不允许的网络目的地"))
            case "liveUnsupportedSite": throw NativeLiveError(.liveUnsupportedSite, FL("第三解析器尚不支持此网页"))
            case "timeout": throw NativeLiveError(.timeout, FL("第三解析器响应超时"))
            case "network": throw NativeLiveError(.network, FL("第三解析器无法连接平台，请检查网络后重试"))
            default: throw NativeLiveError(.livePlatformChanged, FL("第三解析器暂不能识别当前页面，请更新解析器后重试"))
            }
        }
        guard result.exitCode == 0, let isLive = root["is_live"] as? Bool else {
            throw NativeLiveError(.livePlatformChanged, FL("第三解析器未确认房间状态"))
        }
        let title = LiveNativeUtilities.clean(root["title"])
        let streamer = root["uploader"] as? String
        let candidates: [LiveStreamCandidate]
        if isLive { candidates = try Self.candidates(result.stdout) } else { candidates = [] }
        return Resolution(title: title, streamer: streamer.map { LiveNativeUtilities.clean($0) }, isLive: isLive,
                          candidates: candidates, payload: result.stdout)
    }

    static func candidates(_ data: Data) throws -> [LiveStreamCandidate] {
        let decoded = try LiveJSONDecoder.decode(data, provider: .ytDLP, allowSeparatedAudio: true)
        return decoded.variants.filter { !$0.audioOnly }.map { item in
            let line = item.url.host ?? "default"
            return .init(id: "streamget." + item.id + "." + line, variantID: "streamget." + item.id,
                label: item.label, url: item.url, headers: item.headers, audioURL: item.audioURL,
                transport: item.transport, container: item.transport.rawValue, lineID: line,
                expiresAt: LiveNativeUtilities.expiry(item.url), confirmedQualityRank: nil,
                height: item.height > 0 ? item.height : nil, framesPerSecond: item.framesPerSecond > 0 ? item.framesPerSecond : nil)
        }
    }
}

extension LiveSiteRegistry {
    /// Explicit experimental opt-in. The default registry is unchanged. A helper
    /// must successfully import its dependencies and speak our hardened protocol.
    public func enablingOptionalStreamGet(bridge: StreamGetLiveBridge = .init()) async -> LiveSiteRegistry {
        guard await bridge.isOperational() else { return self }
        return .init(adapters: adapters.map { adapter -> any LiveSiteAdapter in
            guard adapter is HelperLiveAdapter, StreamGetLiveBridge.platformIDs.contains(adapter.platform.id),
                  let replacement = StreamGetLiveAdapter(platformID: adapter.platform.id, bridge: bridge) else { return adapter }
            return replacement
        })
    }
}

/// Registration is a separate integration step. Merely compiling this type does
/// not change the current registry, helper inventory, or release bundle.
public struct StreamGetLiveAdapter: LiveSiteAdapter {
    public let platform: FlayerLivePlatformInfo
    public let bridge: StreamGetLiveBridge
    public init?(platformID: String, bridge: StreamGetLiveBridge = .init()) {
        guard StreamGetLiveBridge.platformIDs.contains(platformID),
              let platform = LivePlatformMatcher.catalog.first(where: { $0.id == platformID }) else { return nil }
        self.platform = platform; self.bridge = bridge
    }
    public func match(_ url: URL) -> FlayerLivePlatformMatch? { LivePlatformMatcher.match(url, platform: platform) }
    public func resolveRoom(_ match: FlayerLivePlatformMatch, session: LiveHTTPSession) async throws -> LiveRoomInfo {
        let cookie = await session.store.header(for: match.normalizedURL, platformID: platform.id)
        let result = try await bridge.resolve(url: match.normalizedURL, platformID: platform.id, cookie: cookie)
        guard result.isLive else { throw NativeLiveError(.liveOffline, FL("此直播间当前未开播")) }
        return .init(platform: platform, roomID: match.roomID ?? "", pageURL: match.normalizedURL, title: result.title,
            streamer: result.streamer, status: .live, sourceData: result.payload)
    }
    public func fetchStreams(_ room: LiveRoomInfo, session: LiveHTTPSession) async throws -> [LiveStreamCandidate] {
        guard let data = room.sourceData else { throw NativeLiveError(.livePlatformChanged, FL("第三解析器的房间数据已失效")) }
        return try StreamGetLiveBridge.candidates(data)
    }
}

final class StreamGetPrivateRequestInput {
    let directory: URL
    let file: URL
    init(url: URL, platformID: String, cookie: String, quality: String) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("flayer-streamget-" + UUID().uuidString, isDirectory: true)
        file = directory.appendingPathComponent("request.json")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            let data = try JSONSerialization.data(withJSONObject: ["url":url.absoluteString, "platform":platformID,
                                                                   "cookie":cookie, "quality":quality, "timeout":20])
            guard FileManager.default.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                throw NativeLiveError(.permissionDenied, FL("无法创建第三解析器的私有请求文件"))
            }
        } catch { try? FileManager.default.removeItem(at: directory); throw error }
    }
    func cleanup() { try? FileManager.default.removeItem(at: directory) }
    deinit { cleanup() }
}
