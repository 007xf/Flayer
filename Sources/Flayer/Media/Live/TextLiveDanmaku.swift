import Foundation

public enum DouyuDanmakuProtocol {
    public static func packet(_ message: String) -> Data {
        let body = Data((message + "\0").utf8)
        let length = UInt32(body.count + 8)
        var data = Data()
        for value in [length, length, UInt32(689)] { var value = value.littleEndian; withUnsafeBytes(of: &value) { data.append(contentsOf: $0) } }
        data.append(body); return data
    }
    public static func decode(_ data: Data) throws -> [FlayerDanmakuItem] {
        guard data.count <= 4 * 1024 * 1024 else { throw NativeLiveError(.network, FL("斗鱼弹幕超过大小限制")) }
        var offset = 0, items: [FlayerDanmakuItem] = []
        while offset < data.count {
            guard data.count - offset >= 12 else { throw NativeLiveError(.network, FL("斗鱼弹幕包不完整")) }
            func u32(_ index: Int) -> Int { (0..<4).reduce(0) { $0 | (Int(data[offset + index + $1]) << ($1 * 8)) } }
            let length = u32(0), duplicate = u32(4)
            guard length == duplicate, length >= 8, length + 4 <= data.count - offset else { throw NativeLiveError(.network, FL("斗鱼弹幕包长度无效")) }
            let body = data.subdata(in: (offset + 12)..<(offset + length + 4))
            offset += length + 4
            let text = String(decoding: body.prefix { $0 != 0 }, as: UTF8.self)
            var fields: [String: String] = [:]
            for field in text.split(separator: "/") {
                let pair = field.components(separatedBy: "@=")
                if pair.count == 2 { fields[pair[0]] = pair[1].replacingOccurrences(of: "@S", with: "/").replacingOccurrences(of: "@A", with: "@") }
            }
            guard fields["type"] == "chatmsg", let message = fields["txt"], !message.isEmpty, message.count <= 2000 else { continue }
            let colors: [String: UInt32] = ["1": 0xFF0000, "2": 0x1E87F0, "3": 0x7AC84B, "4": 0xFF7F00, "5": 0x9B39F4, "6": 0xFF69B4]
            items.append(.init(id: fields["cid"] ?? LiveNativeUtilities.digest(text), text: message,
                colorRGB: fields["col"].flatMap { colors[$0] } ?? 0xFFFFFF, time: Date().timeIntervalSince1970))
        }
        return items
    }
}

public enum TwitchDanmakuProtocol {
    public static func decode(_ line: String) -> FlayerDanmakuItem? {
        guard let command = line.range(of: " PRIVMSG "),
              let separator = line.range(of: " :", range: command.upperBound..<line.endIndex) else { return nil }
        let message = String(line[separator.upperBound...]).trimmingCharacters(in: .newlines)
        guard !message.isEmpty, message.count <= 2000 else { return nil }
        var tags: [String: String] = [:]
        if line.hasPrefix("@"), let space = line.firstIndex(of: " ") {
            for field in line[line.index(after: line.startIndex)..<space].split(separator: ";") {
                let pair = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                if pair.count == 2 { tags[String(pair[0])] = String(pair[1]) }
            }
        }
        let timestamp = tags["tmi-sent-ts"].flatMap(Double.init).map { $0 / 1000 } ?? Date().timeIntervalSince1970
        let color = tags["color"].flatMap { UInt32($0.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) } ?? 0xFFFFFF
        return .init(id: tags["id"] ?? LiveNativeUtilities.digest(line), text: message, colorRGB: color, time: timestamp)
    }
}

public final class TextLiveDanmakuConnector: LiveDanmakuConnector, @unchecked Sendable {
    private let lifecycle: TextDanmakuLifecycle
    public init(room: LiveRoomInfo) { lifecycle = .init(room: room) }
    public func stream() -> AsyncStream<FlayerDanmakuItem> {
        AsyncStream(bufferingPolicy: .bufferingNewest(256)) { continuation in
            let task = Task { await lifecycle.run(continuation) }
            continuation.onTermination = { _ in task.cancel(); Task { await self.lifecycle.close() } }
        }
    }
    public func close() async { await lifecycle.close() }
    public func status() async -> LiveDanmakuStatus { await lifecycle.status }
}
private actor TextDanmakuLifecycle {
    let room: LiveRoomInfo
    var closed = false
    var active = false
    var status = LiveDanmakuStatus()
    var socket: URLSessionWebSocketTask?
    var network: URLSession?
    var seen = Set<String>(), order: [String] = []
    init(room: LiveRoomInfo) { self.room = room }
    func close() { closed = true; status.state = .closed; socket?.cancel(with: .goingAway, reason: nil); network?.invalidateAndCancel(); socket = nil; network = nil }
    func run(_ continuation: AsyncStream<FlayerDanmakuItem>.Continuation) async {
        guard !closed, !active else { continuation.finish(); return }
        active = true; defer { active = false; close(); continuation.finish() }
        var budget = LiveRetryBudget()
        while !closed && !Task.isCancelled {
            do { try await connect(continuation) }
            catch is CancellationError { return }
            catch { status.lastErrorCategory = (error as? NativeLiveError)?.category ?? .network }
            guard !closed, !Task.isCancelled, let delay = budget.nextDelay() else { return }
            status.state = .reconnecting; status.reconnectionAttempts += 1
            do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return }
        }
    }
    private func connect(_ continuation: AsyncStream<FlayerDanmakuItem>.Continuation) async throws {
        status.state = .connecting
        let isTwitch = room.platform.id == "twitch"
        let url = URL(string: isTwitch ? "wss://irc-ws.chat.twitch.tv:443" : "wss://danmuproxy.douyu.com:8506/")!
        let config = URLSessionConfiguration.ephemeral; config.httpCookieStorage = nil; config.urlCache = nil
        let session = URLSession(configuration: config); network = session
        let socket = session.webSocketTask(with: url); self.socket = socket; socket.maximumMessageSize = 4 * 1024 * 1024; socket.resume()
        defer { socket.cancel(with: .goingAway, reason: nil); session.invalidateAndCancel(); self.socket = nil; network = nil }
        if isTwitch {
            let channel = room.roomID.lowercased()
            guard !channel.isEmpty, channel.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789_").contains($0) }) else { throw NativeLiveError(.liveUnsupportedSite, FL("Twitch 频道名称无效")) }
            try await socket.send(.string("CAP REQ :twitch.tv/tags twitch.tv/commands\r\nPASS SCHMOOPIIE\r\nNICK justinfan\(Int.random(in: 100000...999999))\r\nJOIN #\(channel)\r\n"))
        } else {
            guard !room.roomID.isEmpty, room.roomID.allSatisfy(\.isNumber) else { throw NativeLiveError(.liveUnsupportedSite, FL("斗鱼房间号码无效")) }
            try await socket.send(.data(DouyuDanmakuProtocol.packet("type@=loginreq/roomid@=\(room.roomID)/")))
            try await socket.send(.data(DouyuDanmakuProtocol.packet("type@=joingroup/rid@=\(room.roomID)/gid@=-9999/")))
        }
        status.state = .connected; status.lastErrorCategory = nil
        let heartbeat = Task {
            while !Task.isCancelled {
                try await Task.sleep(nanoseconds: 30_000_000_000)
                if !isTwitch { try await socket.send(.data(DouyuDanmakuProtocol.packet("type@=mrkl/"))) }
            }
        }
        defer { heartbeat.cancel() }
        while !closed && !Task.isCancelled {
            let message = try await socket.receive()
            status.receivedPackets += 1
            var items: [FlayerDanmakuItem] = []
            switch message {
            case .string(let text):
                if isTwitch {
                    for line in text.components(separatedBy: "\r\n") {
                        if line.hasPrefix("PING ") { try await socket.send(.string("PONG " + line.dropFirst(5) + "\r\n")) }
                        else if let item = TwitchDanmakuProtocol.decode(line) { items.append(item) }
                    }
                } else { items = try DouyuDanmakuProtocol.decode(Data(text.utf8)) }
            case .data(let data):
                if isTwitch { items = String(decoding: data, as: UTF8.self).components(separatedBy: "\r\n").compactMap(TwitchDanmakuProtocol.decode) }
                else { items = try DouyuDanmakuProtocol.decode(data) }
            @unknown default: continue
            }
            for item in items {
                guard seen.insert(item.id).inserted else { continue }; order.append(item.id)
                if order.count > 4096 { seen.remove(order.removeFirst()) }
                status.receivedMessages += 1
                continuation.yield(item)
            }
        }
        try Task.checkCancellation()
    }
}
