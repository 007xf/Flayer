import Foundation
import Testing
@testable import Flayer

/// Hold the actual URLSession GET without opening a socket or touching a password.
private final class HeldEpisodeTransfer: URLProtocol, @unchecked Sendable {
    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var started = Set<URL>(), stopped = Set<URL>()
        func begin(_ url: URL) { _ = lock.withLock { started.insert(url) } }
        func end(_ url: URL) { _ = lock.withLock { stopped.insert(url) } }
        func seen(_ url: URL) -> Bool { lock.withLock { started.contains(url) } }
        func cancelled(_ url: URL) -> Bool { lock.withLock { stopped.contains(url) } }
    }
    private static let state = State()
    static func started(_ url: URL) -> Bool { state.seen(url) }
    static func stopped(_ url: URL) -> Bool { state.cancelled(url) }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        switch request.httpMethod {
        case "PROPFIND":
            let xml = """
            <D:multistatus xmlns:D="DAV:"><D:response><D:href>\(url.path)</D:href><D:propstat>
            <D:prop><D:resourcetype/><D:getcontentlength>8192</D:getcontentlength><D:getetag>"v1"</D:getetag></D:prop>
            <D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response></D:multistatus>
            """
            let response = HTTPURLResponse(url: url, statusCode: 207, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "application/xml"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(xml.utf8))
            client?.urlProtocolDidFinishLoading(self)
        case "GET":
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Length": "8192", "Content-Type": "video/mp4", "ETag": "\"v1\""])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(repeating: 0, count: 512))
            Self.state.begin(url)
            // No more data, no completion. Only cancellation can release this request.
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
        }
    }
    override func stopLoading() {
        if request.httpMethod == "GET", let url = request.url { Self.state.end(url) }
    }
}

@MainActor @Suite("Saved WebDAV prefetch revocation", .serialized, OfflineDiskIsolation())
struct OfflineGrantWiringTests {
    enum Change: CaseIterable, Sendable { case permission, prefetch, master }

    @Test(arguments: Change.allCases)
    func switchingOffStopsTheHeldTransferWithoutWaitingForMoreBytes(_ change: Change) async throws {
        @MainActor func reached(_ condition: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while !condition() && ContinuousClock.now < deadline { await Task.yield() }
            return condition()
        }
        let root = try ArtworkTestSupport.scratchFolder("saved-prefetch")
        defer { try? FileManager.default.removeItem(at: root) }
        let prefs = FlayerPreferencesStore(fileURL: root.appendingPathComponent("prefs.json"),
                                           mediaServerTokens: MemoryMediaServerTokenStore())
        prefs.offlineWebDAVConfiguration = {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [HeldEpisodeTransfer.self]
            return config
        }
        let base = URL(string: "https://fixture.invalid/\(UUID().uuidString)/")!
        let server = FlayerWebDAVServer(name: "时轨之门", baseURL: base, userName: "")
        prefs.value.webDAVServers = [server]
        prefs.value.vodEnabled = true
        prefs.value.offlinePrefetchEnabled = true
        try prefs.setOfflineExportPermission(.clearPersonalFileExport, for: server)
        let controller = OfflineEpisodesController(preferences: { prefs }, cacheParent: { root.appendingPathComponent("cache") })
        let files = [1, 2].map { n in
            TitleDetailFile(id: Int64(n), url: base.appendingPathComponent("s01e\(n).mp4"),
                            title: "时轨之门", season: 1, episode: n)
        }
        let title = TitleDetailLocal(titleKey: "series", displayTitle: "时轨之门", kind: .series, files: files)
        let service = try controller.service()
        try await controller.setPolicy(.init(nextCount: 1), for: title, playing: files[0].url)
        controller.retain(title: title, playing: files[0].url)
        defer { controller.stop() }
        let next = files[1].url
        let started = await reached({ HeldEpisodeTransfer.started(next) })
        try #require(started && !HeldEpisodeTransfer.stopped(next))
        try #require(controller.job?.isRunning == true)
        switch change {
        case .permission: try prefs.setOfflineExportPermission(.playbackOnly, for: server)
        case .prefetch: prefs.value.offlinePrefetchEnabled = false
        case .master: prefs.value.vodEnabled = false
        }
        let stopped = await reached({ HeldEpisodeTransfer.stopped(next) && controller.job?.isRunning == false })
        #expect(stopped, "The saved transfer must end without another chunk or an explicit stop")
        if !stopped {
            controller.stop()
            _ = await reached({ controller.job?.isRunning == false })
        }
        // The job reports its end a moment before the service lets go of it.
        let released = ContinuousClock.now.advanced(by: .seconds(2))
        while await service.summary().activeJobID != nil, ContinuousClock.now < released { await Task.yield() }
        let summary = await service.summary()
        #expect(summary.activeJobID == nil && summary.episodeCount == 0)
    }
}
