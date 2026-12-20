import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif
import CryptoKit
import Darwin
import zlib

public struct LiveDanmakuStatus: Sendable {
    public enum State: String, Sendable { case idle, connecting, connected, reconnecting, failed, closed }
    public var state: State = .idle
    public var receivedPackets = 0
    public var receivedMessages = 0
    public var reconnectionAttempts = 0
    public var lastErrorCategory: FlayerError.Category?
    public init() {}
}

public protocol LiveDanmakuConnector: Sendable {
    func status() async -> LiveDanmakuStatus
    func stream() -> AsyncStream<FlayerDanmakuItem>
    func close() async
}

public enum LiveDanmakuSources {
    static func subscriptionKey(platformID: String, roomID: String, generation: UInt64) -> String {
        "live:\(generation):\(platformID.utf8.count):\(platformID):\(roomID)"
    }
    static func isAvailable(platformID: String, hasDouyinPresentationHost: Bool) -> Bool {
        ["bilibili", "douyu", "twitch", "huya"].contains(platformID) || (platformID == "douyin" && hasDouyinPresentationHost)
    }
    public static func connector(for room: LiveRoomInfo, session: LiveHTTPSession = .init(),
                                 douyinPresentationHost: (any DouyinWebDanmakuPresentationHost)? = nil,
                                 onHuyaProxyRequired: (@Sendable () async -> Void)? = nil) -> (any LiveDanmakuConnector)? {
        if room.platform.id == "huya" { return HuyaDanmakuConnector(room: room, session: session, onProxyRequired: onHuyaProxyRequired) }
        if room.platform.id == "douyin" { return DouyinWebDanmakuConnector(room: room, session: session, presentationHost: douyinPresentationHost) }
        if room.platform.id == "bilibili" { return BilibiliDanmakuConnector(room: room, session: session) }
        if room.platform.id == "douyu" || room.platform.id == "twitch" { return TextLiveDanmakuConnector(room: room) }
        return nil
    }
}

public enum LiveDanmakuDecoder {
    public static func bilibiliPacket(_ data: Data, maximumExpandedBytes: Int = 4 * 1024 * 1024) throws -> [FlayerDanmakuItem] {
        try decodePackets(data, limit: max(1024, min(maximumExpandedBytes, 16 * 1024 * 1024)), depth: 0)
    }
    public static func authenticationAccepted(_ packet: Data) -> Bool? {
        guard packet.count >= 16 else { return nil }
        let operation = (8..<12).reduce(0) { ($0 << 8) | Int(packet[$1]) }
        guard operation == 8, let root = try? JSONSerialization.jsonObject(with: packet.dropFirst(16)) as? [String: Any] else { return nil }
        return LiveNativeUtilities.integer(root["code"]) == 0
    }
    public static func packet(operation: UInt32, body: Data) -> Data {
        var data = Data()
        func append16(_ value: UInt16) { var value = value.bigEndian; withUnsafeBytes(of: &value) { data.append(contentsOf: $0) } }
        func append32(_ value: UInt32) { var value = value.bigEndian; withUnsafeBytes(of: &value) { data.append(contentsOf: $0) } }
        append32(UInt32(body.count + 16)); append16(16); append16(1); append32(operation); append32(1); data.append(body)
        return data
    }
    private static func decodePackets(_ data: Data, limit: Int, depth: Int) throws -> [FlayerDanmakuItem] {
        guard depth < 5, data.count <= limit else { throw NativeLiveError(.network, FL("弹幕数据超出安全大小限制")) }
        var offset = 0, output: [FlayerDanmakuItem] = []
        while offset < data.count {
            guard data.count - offset >= 16 else { throw NativeLiveError(.network, FL("弹幕数据包不完整")) }
            func u16(_ i: Int) -> Int { Int(data[offset + i]) << 8 | Int(data[offset + i + 1]) }
            func u32(_ i: Int) -> Int { Int(data[offset + i]) << 24 | Int(data[offset + i + 1]) << 16 | Int(data[offset + i + 2]) << 8 | Int(data[offset + i + 3]) }
            let length = u32(0), header = u16(4), version = u16(6), operation = u32(8)
            guard length >= header, header >= 16, length <= limit, length <= data.count - offset else { throw NativeLiveError(.network, FL("弹幕数据包长度无效")) }
            let body = data.subdata(in: (offset + header)..<(offset + length)); offset += length
            guard operation == 5 else { continue }
            if version == 2 {
                var size = uLongf(limit); var expanded = Data(count: limit)
                let result = expanded.withUnsafeMutableBytes { destination in
                    body.withUnsafeBytes { source in
                        uncompress(destination.bindMemory(to: Bytef.self).baseAddress, &size, source.bindMemory(to: Bytef.self).baseAddress, uLong(body.count))
                    }
                }
                guard result == Z_OK else { throw NativeLiveError(.network, FL("压缩弹幕无效或超出限制")) }
                expanded.count = Int(size)
                output += try decodePackets(expanded, limit: limit, depth: depth + 1)
            } else if version == 3 {
                output += try decodePackets(try brotli(body, limit: limit), limit: limit, depth: depth + 1)
            } else if version == 0 || version == 1 {
                if let item = message(body) { output.append(item) }
            }
        }
        return output
    }
    private static func message(_ body: Data) -> FlayerDanmakuItem? {
        guard let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let cmd = root["cmd"] as? String, cmd.hasPrefix("DANMU_MSG"),
              let info = root["info"] as? [Any], info.count >= 2,
              let text = info[1] as? String, !text.isEmpty, text.count <= 2000,
              let values = info[0] as? [Any] else { return nil }
        func number(_ index: Int) -> Int { values.indices.contains(index) ? LiveNativeUtilities.integer(values[index]) ?? 0 : 0 }
        let mode: FlayerDanmakuItem.Mode = number(1) == 4 ? .bottom : number(1) == 5 ? .top : .scroll
        let timestamp = Double(number(4))
        let color = UInt32(clamping: number(3)) & 0xFFFFFF
        return .init(id: LiveNativeUtilities.digest(String(decoding: body, as: UTF8.self)), text: text, colorRGB: color,
            mode: mode, fontScale: min(2, max(0.5, Double(number(2)) / 25)),
            time: timestamp > 10_000_000_000 ? timestamp / 1000 : timestamp)
    }
    private static func brotli(_ data: Data, limit: Int) throws -> Data {
        typealias Decode = @convention(c) (Int, UnsafePointer<UInt8>?, UnsafeMutablePointer<Int>?, UnsafeMutablePointer<UInt8>?) -> Int32
        let paths = [Bundle.main.privateFrameworksPath.map { $0 + "/libbrotlidec.1.dylib" }, "/opt/homebrew/lib/libbrotlidec.1.dylib", "/usr/local/lib/libbrotlidec.1.dylib"].compactMap { $0 }
        guard let library = paths.lazy.compactMap({ dlopen($0, RTLD_NOW | RTLD_LOCAL) }).first else {
            throw NativeLiveError(.liveDependencyMissing, FL("收到 Brotli 弹幕，但未找到解压组件；连接已请求使用 zlib 协议"))
        }
        defer { dlclose(library) }
        guard let symbol = dlsym(library, "BrotliDecoderDecompress") else { throw NativeLiveError(.liveDependencyMissing, FL("Brotli 弹幕解压接口不可用")) }
        let decode = unsafeBitCast(symbol, to: Decode.self)
        var output = Data(count: limit), size = limit
        let status = output.withUnsafeMutableBytes { destination in
            data.withUnsafeBytes { source in decode(data.count, source.bindMemory(to: UInt8.self).baseAddress, &size, destination.bindMemory(to: UInt8.self).baseAddress) }
        }
        guard status == 1, size <= limit else { throw NativeLiveError(.network, FL("Brotli 弹幕无效或超出限制")) }
        output.count = size; return output
    }
}

public final class BilibiliDanmakuConnector: LiveDanmakuConnector, @unchecked Sendable {
    private let lifecycle: BilibiliDanmakuLifecycle
    public init(room: LiveRoomInfo, session: LiveHTTPSession = .init()) { lifecycle = .init(room: room, http: session) }
    public func stream() -> AsyncStream<FlayerDanmakuItem> {
        AsyncStream(bufferingPolicy: .bufferingNewest(256)) { continuation in
            let task = Task { await lifecycle.run(continuation) }
            continuation.onTermination = { _ in task.cancel(); Task { await self.lifecycle.close() } }
        }
    }
    public func close() async { await lifecycle.close() }
    public func status() async -> LiveDanmakuStatus { await lifecycle.status }
}

private actor BilibiliDanmakuLifecycle {
    let room: LiveRoomInfo
    let http: LiveHTTPSession
    var socket: URLSessionWebSocketTask?
    var network: URLSession?
    var closed = false
    var seen: Set<String> = []
    var seenOrder: [String] = []
    var active = false
    var status = LiveDanmakuStatus()
    init(room: LiveRoomInfo, http: LiveHTTPSession) { self.room = room; self.http = http }
    func close() {
        closed = true; status.state = .closed
        socket?.cancel(with: .goingAway, reason: nil); socket = nil
        network?.invalidateAndCancel(); network = nil
    }
    func run(_ continuation: AsyncStream<FlayerDanmakuItem>.Continuation) async {
        guard !active, !closed else { continuation.finish(); return }
        active = true
        defer { active = false; close(); continuation.finish() }
        var budget = LiveRetryBudget(maximumAttempts: 6, window: 120)
        while !closed && !Task.isCancelled {
            do { try await connectAndRead(continuation) }
            catch is CancellationError { return }
            catch { status.lastErrorCategory = (error as? NativeLiveError)?.category ?? .network }
            guard !closed, !Task.isCancelled, let delay = budget.nextDelay() else { return }
            status.state = .reconnecting; status.reconnectionAttempts += 1
            do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return }
        }
    }
    private func connectAndRead(_ continuation: AsyncStream<FlayerDanmakuItem>.Continuation) async throws {
        status.state = .connecting
        let buvid = try await BilibiliWbiSigner.prepareAnonymousCookie(session: http)
        let endpoint = try await BilibiliWbiSigner.signedDanmakuURL(roomID: room.roomID, session: http)
        let root = try await http.json(endpoint, platformID: room.platform.id, headers: ["Referer": "https://live.bilibili.com/", "User-Agent": LiveNativeUtilities.browserUserAgent])
        guard let data = root["data"] as? [String: Any], let token = data["token"] as? String,
              let host = (data["host_list"] as? [[String: Any]])?.first,
              let name = host["host"] as? String else { throw NativeLiveError(.livePlatformChanged, FL("无法获取弹幕连接信息")) }
        _ = try LiveURLPolicy.validatedURL("https://" + name)
        var components = URLComponents(); components.scheme = "wss"; components.host = name
        components.port = LiveNativeUtilities.integer(host["wss_port"]) ?? 443; components.path = "/sub"
        guard let url = components.url, let rid = Int(room.roomID) else { throw NativeLiveError(.network, FL("弹幕房间信息无效")) }
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        let config = URLSessionConfiguration.ephemeral; config.httpCookieStorage = nil; config.urlCache = nil
        let network = URLSession(configuration: config); self.network = network
        var request = URLRequest(url: url); request.setValue("https://live.bilibili.com", forHTTPHeaderField: "Origin")
        request.setValue(LiveNativeUtilities.browserUserAgent, forHTTPHeaderField: "User-Agent")
        let socket = network.webSocketTask(with: request); self.socket = socket
        socket.maximumMessageSize = 4 * 1024 * 1024; socket.resume()
        defer { socket.cancel(with: .goingAway, reason: nil); network.invalidateAndCancel(); self.socket = nil; self.network = nil }
        let auth: [String: Any] = ["uid": 0, "roomid": rid, "protover": 2, "platform": "web", "type": 2, "key": token, "buvid": buvid]
        try await socket.send(.data(LiveDanmakuDecoder.packet(operation: 7, body: JSONSerialization.data(withJSONObject: auth))))
        let heartbeat = Task {
            while !Task.isCancelled {
                try await socket.send(.data(LiveDanmakuDecoder.packet(operation: 2, body: Data())))
                try await Task.sleep(nanoseconds: 30_000_000_000)
            }
        }
        defer { heartbeat.cancel() }
        while !closed && !Task.isCancelled {
            let message = try await socket.receive()
            let packet: Data
            switch message { case .data(let value): packet = value; case .string(let value): packet = Data(value.utf8); @unknown default: continue }
            status.receivedPackets += 1
            if let accepted = LiveDanmakuDecoder.authenticationAccepted(packet) {
                guard accepted else { throw NativeLiveError(.liveLoginRequired, FL("直播平台未接受匿名弹幕连接")) }
                status.state = .connected; status.lastErrorCategory = nil
            }
            for item in try LiveDanmakuDecoder.bilibiliPacket(packet) {
                guard seen.insert(item.id).inserted else { continue }
                seenOrder.append(item.id)
                if seenOrder.count > 4096 { seen.remove(seenOrder.removeFirst()) }
                status.receivedMessages += 1
                continuation.yield(item)
            }
        }
        try Task.checkCancellation()
    }
}

public enum FileDanmakuSource {
    public static func parseBilibiliXML(_ data: Data) throws -> [FlayerDanmakuItem] {
        guard data.count <= 32 * 1024 * 1024 else { throw NativeLiveError(.unsupportedFormat, FL("弹幕文件超过 32 MiB 限制")) }
        guard String(decoding: data, as: UTF8.self).range(of: "<!DOCTYPE", options: .caseInsensitive) == nil else {
            throw NativeLiveError(.unsupportedFormat, FL("弹幕 XML 不接受自定义文档类型或外部实体"))
        }
        let delegate = DanmakuXMLDelegate()
        let parser = XMLParser(data: data); parser.delegate = delegate
        parser.shouldResolveExternalEntities = false; parser.externalEntityResolvingPolicy = .never
        guard parser.parse() else { throw NativeLiveError(.unsupportedFormat, FL("弹幕 XML 格式无效")) }
        return delegate.items.sorted { $0.time < $1.time }
    }
    public static func parseASS(_ text: String) throws -> [FlayerDanmakuItem] {
        guard text.utf8.count <= 32 * 1024 * 1024 else { throw NativeLiveError(.unsupportedFormat, FL("弹幕文件超过大小限制")) }
        var items: [FlayerDanmakuItem] = []
        for line in text.components(separatedBy: .newlines) {
            guard line.lowercased().hasPrefix("dialogue:") else { continue }
            let values = line.dropFirst(9).split(separator: ",", maxSplits: 9, omittingEmptySubsequences: false)
            guard values.count == 10 else { continue }
            let stamp = values[1].trimmingCharacters(in: .whitespaces).split(separator: ":").compactMap { Double($0) }
            guard stamp.count == 3 else { continue }
            let raw = String(values[9])
            let mode: FlayerDanmakuItem.Mode = raw.contains("\\an8") ? .top : raw.contains("\\an2") ? .bottom : .scroll
            let visible = raw.replacingOccurrences(of: #"\{[^}]*\}"#, with: "", options: .regularExpression).replacingOccurrences(of: "\\N", with: " ")
            guard !visible.isEmpty, visible.count <= 2000 else { continue }
            items.append(.init(id: LiveNativeUtilities.digest(line), text: visible, mode: mode, time: stamp[0] * 3600 + stamp[1] * 60 + stamp[2]))
        }
        return items.sorted { $0.time < $1.time }
    }
}

private final class DanmakuXMLDelegate: NSObject, XMLParserDelegate {
    var items: [FlayerDanmakuItem] = []
    private var parameters: [String]?
    private var text = ""
    private var seen = Set<String>()
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String]) {
        if elementName == "d" { parameters = attributes["p"]?.components(separatedBy: ","); text = "" }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { if parameters != nil, text.count < 2000 { text += string } }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        guard elementName == "d", let values = parameters else { return }
        defer { parameters = nil; text = "" }
        guard values.count >= 4, let time = Double(values[0]), time.isFinite, time >= 0, !text.isEmpty, text.count <= 2000 else { return }
        let id = values.count > 7 && !values[7].isEmpty ? values[7] : LiveNativeUtilities.digest(values.joined(separator: ",") + text)
        guard seen.insert(id).inserted else { return }
        let mode: FlayerDanmakuItem.Mode = values[1] == "4" ? .bottom : values[1] == "5" ? .top : .scroll
        items.append(.init(id: id, text: text, colorRGB: UInt32(values[3]) ?? 0xFFFFFF, mode: mode,
            fontScale: min(2, max(0.5, (Double(values[2]) ?? 25) / 25)), time: time))
    }
}
