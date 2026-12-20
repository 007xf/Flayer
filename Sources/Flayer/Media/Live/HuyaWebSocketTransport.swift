import Foundation
import Network

/// Network.framework WebSocket transport deliberately does not negotiate message
/// compression. Huya sends application-level Tars bytes; URLSession's negotiated
/// per-message compression is not required to read them.
final class HuyaWebSocketTransport: @unchecked Sendable {
    private static let host = "wsapi.huya.com"
    // Query the HTTPS proxy policy for the TLS WebSocket origin; no PAC fetch or socket open here.
    static let proxyLookupURL = URL(string: "https://" + host + "/")!
    private let connection: NWConnection
    private let queue = DispatchQueue(label:"Flayer.Huya.WebSocket")
    init() {
        let websocket = NWProtocolWebSocket.Options()
        websocket.autoReplyPing = true
        websocket.maximumMessageSize = 4 * 1024 * 1024
        websocket.setAdditionalHeaders([("Origin","https://www.huya.com"),("User-Agent",LiveNativeUtilities.browserUserAgent)])
        let parameters = NWParameters(tls:NWProtocolTLS.Options(),tcp:NWProtocolTCP.Options())
        parameters.defaultProtocolStack.applicationProtocols.insert(websocket,at:0)
        connection = NWConnection(host:NWEndpoint.Host(Self.host),port:443,using:parameters)
    }
    func open() async throws {
        let gate = HuyaConnectionGate()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation:CheckedContinuation<Void,Error>) in
                guard gate.install(continuation) else { return }
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready: gate.finish(nil)
                    case .failed(let error): gate.finish(error)
                    case .cancelled: gate.finish(CancellationError())
                    default: break
                    }
                }
                connection.start(queue:queue)
                queue.asyncAfter(deadline:.now() + 15) { [weak self] in
                    if gate.finish(NativeLiveError(.network,FL("虎牙弹幕连接超时"))) { self?.connection.cancel() }
                }
            }
        } onCancel: { gate.finish(CancellationError()); self.connection.cancel() }
    }
    func send(_ data:Data) async throws {
        try await withCheckedThrowingContinuation { (continuation:CheckedContinuation<Void,Error>) in
            let metadata = NWProtocolWebSocket.Metadata(opcode:.binary)
            let context = NWConnection.ContentContext(identifier:"tars",metadata:[metadata])
            connection.send(content:data,contentContext:context,isComplete:true,completion:.contentProcessed { error in
                if let error { continuation.resume(throwing:error) } else { continuation.resume() }
            })
        }
    }
    func receive() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receiveMessage { data,context,_,error in
                if let error { continuation.resume(throwing:error); return }
                let metadata = context?.protocolMetadata(definition:NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
                guard metadata?.opcode != .close else { continuation.resume(throwing:NativeLiveError(.network,FL("虎牙弹幕连接已关闭"))); return }
                guard let data, data.count <= 4 * 1024 * 1024 else {
                    continuation.resume(throwing:NativeLiveError(.network,FL("虎牙弹幕帧无效或超出限制"))); return
                }
                continuation.resume(returning:data)
            }
        }
    }
    func close() { connection.cancel() }
    func closeAndWait() async -> Bool {
        connection.cancel()
        for _ in 0..<100 {
            if case .cancelled = connection.state { return true }
            try? await Task.sleep(nanoseconds:10_000_000)
        }
        return false
    }
}
/// Cancellation may arrive before a NWConnection installs its continuation.
final class HuyaConnectionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var result: Result<Void, Error>?
    func install(_ value: CheckedContinuation<Void, Error>) -> Bool {
        lock.lock()
        if let result { lock.unlock(); value.resume(with: result); return false }
        continuation = value; lock.unlock(); return true
    }
    @discardableResult func finish(_ error: Error?) -> Bool {
        lock.lock()
        guard result == nil else { lock.unlock(); return false }
        let done: Result<Void, Error> = error.map { .failure($0) } ?? .success(())
        result = done; let value = continuation; continuation = nil; lock.unlock()
        value?.resume(with: done); return true
    }
}
