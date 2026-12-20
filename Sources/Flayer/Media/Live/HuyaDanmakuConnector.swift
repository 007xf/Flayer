import Foundation

public struct HuyaDanmakuDiagnostics: Sendable {
    public var lastFailureStage = ""
    public var receiveFailures = 0
    public var decodeFailures = 0
    public var lastReceiveCode = 0
    public var lastCloseCode = 0
    public var registrationCode: Int64?
    public var transportReleased = false
}

public final class HuyaDanmakuConnector: LiveDanmakuConnector, @unchecked Sendable {
    private let lifecycle: HuyaDanmakuLifecycle
    public convenience init(room: LiveRoomInfo, session: LiveHTTPSession = .init()) {
        self.init(room: room, session: session, onProxyRequired: nil)
    }
    init(room: LiveRoomInfo, session: LiveHTTPSession, onProxyRequired: (@Sendable () async -> Void)?,
         systemProxyRequired: @escaping @Sendable (URL) -> Bool = { RemoteDriveProxyPolicy.systemProxyApplies(to: $0) }) {
        lifecycle = .init(room: room, http: session, systemProxyRequired: systemProxyRequired, onProxyRequired: onProxyRequired)
    }
    public func stream() -> AsyncStream<FlayerDanmakuItem> {
        AsyncStream(bufferingPolicy:.bufferingNewest(256)) { continuation in
            let task = Task { await self.lifecycle.run(continuation) }
            continuation.onTermination = { reason in
                // A normal finish already made the final state observable (including a policy refusal).
                if case .cancelled = reason { task.cancel(); Task { await self.lifecycle.close() } }
            }
        }
    }
    public func close() async { await lifecycle.close() }
    public func status() async -> LiveDanmakuStatus { await lifecycle.status }
    public func diagnostics() async -> HuyaDanmakuDiagnostics { await lifecycle.diagnostics }
}

private actor HuyaDanmakuLifecycle {
    let room: LiveRoomInfo
    let http: LiveHTTPSession
    var closed = false, active = false
    var socket: HuyaWebSocketTransport?
    var status = LiveDanmakuStatus()
    var diagnostics = HuyaDanmakuDiagnostics()
    var stage = "metadata"
    var seen = Set<String>(), order: [String] = []
    let systemProxyRequired: @Sendable (URL) -> Bool
    let onProxyRequired: (@Sendable () async -> Void)?
    private enum Unavailable: Error { case systemProxyRequired }
    init(room: LiveRoomInfo, http: LiveHTTPSession, systemProxyRequired: @escaping @Sendable (URL) -> Bool,
         onProxyRequired: (@Sendable () async -> Void)?) {
        self.room = room; self.http = http; self.systemProxyRequired = systemProxyRequired; self.onProxyRequired = onProxyRequired
    }
    private func checkSocketRoute() throws {
        // This raw, uncompressed WebSocket transport has no explicit proxy implementation.
        // The app's media-only HTTP proxy is not this online service's routing policy.
        if systemProxyRequired(HuyaWebSocketTransport.proxyLookupURL) { throw Unavailable.systemProxyRequired }
    }
    func close() async {
        let activeSocket = socket
        finish()
        diagnostics.transportReleased = await activeSocket?.closeAndWait() ?? true
    }
    private func finish(_ finalState: LiveDanmakuStatus.State = .closed) {
        closed = true; status.state = finalState
        socket?.close(); socket = nil
    }
    func run(_ continuation:AsyncStream<FlayerDanmakuItem>.Continuation) async {
        guard !closed, !active else { continuation.finish(); return }
        active = true
        defer { active = false; finish(status.state == .failed ? .failed : .closed); continuation.finish() }
        var budget = LiveRetryBudget()
        while !closed && !Task.isCancelled {
            do { try await connect(continuation) }
            catch is CancellationError { return }
            catch Unavailable.systemProxyRequired {
                guard !closed, !Task.isCancelled else { return }
                diagnostics.lastFailureStage = "proxy-policy"; diagnostics.transportReleased = true
                status.lastErrorCategory = .permissionDenied; status.state = .failed
                await onProxyRequired?()
                return // A fixed routing policy is not a transient network outage.
            }
            catch {
                if closed || Task.isCancelled { return }
                diagnostics.lastFailureStage = stage
                if stage == "decode" { diagnostics.decodeFailures += 1 }
                if stage == "receive" { diagnostics.receiveFailures += 1 }
                status.lastErrorCategory = (error as? NativeLiveError)?.category ?? .network
            }
            guard !closed, !Task.isCancelled, let delay = budget.nextDelay() else { return }
            status.reconnectionAttempts += 1; status.state = .reconnecting
            do { try await Task.sleep(nanoseconds:UInt64(delay * 1_000_000_000)) } catch { return }
        }
    }
    private func roomSubscription() async throws -> (uid:Int64,channel:Int64,subchannel:Int64) {
        var data = room.sourceData
        if data == nil {
            let response = try await http.get(room.pageURL,platformID:"huya")
            let root = try HuyaLiveAdapter.streamObject(String(decoding:response.data,as:UTF8.self))
            data = try JSONSerialization.data(withJSONObject:root)
        }
        guard let data,
              let first = (try LiveNativeUtilities.object(data)["data"] as? [[String:Any]])?.first else {
            throw NativeLiveError(.livePlatformChanged,FL("虎牙房间缺少弹幕信息"))
        }
        let info = first["gameLiveInfo"] as? [String:Any]
        let streams = first["gameStreamInfoList"] as? [[String:Any]]
        guard let uid = LiveNativeUtilities.integer(info?["uid"] ?? streams?.first?["lPresenterUid"]), uid > 0 else {
            throw NativeLiveError(.livePlatformChanged,FL("虎牙房间未返回弹幕标识"))
        }
        let channel = LiveNativeUtilities.integer(streams?.first?["lChannelId"] ?? info?["channel"]) ?? 0
        let subchannel = LiveNativeUtilities.integer(streams?.first?["lSubChannelId"] ?? info?["liveChannel"]) ?? 0
        return (Int64(uid),Int64(channel),Int64(subchannel))
    }
    private func connect(_ continuation:AsyncStream<FlayerDanmakuItem>.Continuation) async throws {
        status.state = .connecting
        try checkSocketRoute()
        stage = "metadata"
        let subscription = try await roomSubscription()
        try Task.checkCancellation(); guard !closed else { throw CancellationError() }
        try checkSocketRoute() // Room metadata may have suspended while network settings changed.
        let socket = HuyaWebSocketTransport(); self.socket = socket
        defer { socket.close(); self.socket = nil }
        try await socket.open()
        stage = "registration"
        try await socket.send(HuyaDanmakuProtocol.anonymousSession(uid:subscription.uid,channel:subscription.channel,
            subchannel:subscription.subchannel,guid:UUID().uuidString.replacingOccurrences(of:"-",with:"")))
        try await socket.send(HuyaDanmakuProtocol.registration(uid:subscription.uid))
        let heartbeat = Task {
            while !Task.isCancelled {
                try await Task.sleep(nanoseconds:25_000_000_000)
                try await socket.send(HuyaDanmakuProtocol.heartbeat)
            }
        }
        defer { heartbeat.cancel() }
        while !closed && !Task.isCancelled {
            stage = "receive"
            let data: Data
            do { data = try await socket.receive() }
            catch {
                if !closed, !Task.isCancelled {
                    diagnostics.lastReceiveCode = (error as NSError).code
                }
                throw error
            }
            status.receivedPackets += 1; status.state = .connected; status.lastErrorCategory = nil
            stage = "decode"
            if let code = try HuyaDanmakuProtocol.registrationResponseCode(data) {
                diagnostics.registrationCode = code
                guard code == 0 else { throw NativeLiveError(.liveLoginRequired,FL("虎牙未接受当前匿名弹幕会话")) }
            }
            for item in try HuyaDanmakuProtocol.decode(data) {
                guard seen.insert(item.id).inserted else { continue }
                order.append(item.id)
                if order.count > 4096 { seen.remove(order.removeFirst()) }
                status.receivedMessages += 1; continuation.yield(item)
            }
        }
        try Task.checkCancellation()
    }
}
