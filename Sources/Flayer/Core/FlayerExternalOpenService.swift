import AppKit

/// A shared URL-scheme / macOS Services entry point. The frontend retains this
/// object as NSApp.servicesProvider and sends application(_:open:) URLs here.
@MainActor
public final class FlayerExternalOpenService: NSObject {
    public typealias OpenHandler = @MainActor (FlayerOpenRequest) async throws -> Void
    public typealias Confirmer = @MainActor (PendingRequest) async -> Decision

    public enum Decision: Equatable, Sendable {
        case openOnce, openAndRememberSource, cancel
    }

    public struct PendingRequest: Equatable, Sendable {
        public let target: URL
        public let scheme: String
        public let host: String?
        public var displayPath: String? { scheme == "file" ? target.path : nil }
        public var sourceLabel: String { scheme == "file" ? FL("本地文件") : (host ?? scheme) }
        public var rememberableHost: String? { scheme == "https" || scheme == "http" ? host : nil }

        fileprivate init(target: URL, scheme: String) {
            self.target = target
            self.scheme = scheme
            let host = target.host?.lowercased()
            self.host = host == "" ? nil : host
        }
    }

    /// Outstanding confirmation requests, including the one being answered or opened.
    public static let maximumPendingLinks = 16
    /// Per-service confirmer; overrides `defaultConfirmer`.
    public var confirmer: Confirmer?
    /// App-wide confirmer the front end installs once at start-up, before AppDelegate drains the
    /// links that launched the app. Services built without their own `confirmer` use it. While
    /// neither is set, every link that needs a decision is refused with a message.
    public static var defaultConfirmer: Confirmer?
    public var onError: ((FlayerError) -> Void)?

    /// Strings for the confirmation dialog and the remembered-sources list in Settings.
    public enum Labels {
        public static var title: String { FL("是否打开此外部链接？") }
        public static var openOnce: String { FL("打开一次") }
        public static var openAndRemember: String { FL("打开并记住此来源") }
        public static var cancel: String { FL("取消") }
        public static var rememberedSources: String { FL("已记住的链接来源") }
        public static var clearRemembered: String { FL("清除已记住的来源") }
    }

    private struct PreparedOpen {
        let request: FlayerOpenRequest
        var pending: PendingRequest? = nil
        var wasRemembered: Bool = false
    }

    private let handler: OpenHandler
    private let rememberedHosts: @MainActor () -> [String]
    private let rememberHost: @MainActor (String) -> Void
    private var pendingLinkCount = 0
    private var isConfirming = false
    private var lastGatedBatch: (id: UUID, task: Task<Void, Never>)?

    public init(rememberedHosts: @escaping @MainActor () -> [String] = { [] },
                rememberHost: @escaping @MainActor (String) -> Void = { _ in },
                open: @escaping OpenHandler) {
        self.rememberedHosts = rememberedHosts
        self.rememberHost = rememberHost
        handler = open
        super.init()
    }

    public convenience init(controller: any FlayerPlayerControlling) {
        self.init(open: { [weak controller] request in
            guard let controller else { throw CancellationError() }
            try await controller.open(request)
        })
    }

    /// Local items arriving together (several files dropped on the Dock icon or opened from
    /// Finder) open as one queue, like files given at launch; links open one by one. When the
    /// playback handler reports cancellation, the remaining direct opens are skipped.
    public func open(_ urls: [URL]) async {
        let task = enqueue(urls)
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Submit on receipt so AppKit callbacks enter the confirmation queue in delivery order.
    @discardableResult
    public func enqueue(_ urls: [URL]) -> Task<Void, Never> {
        enqueue(urls, fromServicesMenu: false)
    }

    @discardableResult
    func enqueue(_ urls: [URL], fromServicesMenu: Bool) -> Task<Void, Never> {
        var requests: [PreparedOpen] = [], local: [URL] = [], localAt: Int?
        var errors: [FlayerError] = []
        var gatedCount = 0
        var overflowed = false
        for url in urls {
            do {
                guard let scheme = url.scheme?.lowercased(),
                      ["flayer", "file", "https", "http", "rtsp", "rtmp", "rtmps", "srt", "udp", "rtp"].contains(scheme),
                      url.user == nil, url.password == nil else {
                    throw FlayerError(category: .unsupportedFormat, message: FL("不支持此链接格式"))
                }
                if scheme == "flayer" || fromServicesMenu {
                    let target: URL
                    let request: FlayerOpenRequest
                    if scheme == "flayer" {
                        request = try FlayerURLRouter.request(for: url)
                        guard case .url(let address) = request.source else {
                            throw FlayerError(category: .unsupportedFormat, message: FL("不支持此链接格式"))
                        }
                        target = address
                    } else {
                        target = url
                        request = url.isFileURL ? Self.request(forLocal: [url]) : FlayerOpenRequest(source: .url(url))
                    }
                    guard let targetScheme = target.scheme?.lowercased() else {
                        throw FlayerError(category: .unsupportedFormat, message: FL("不支持此链接格式"))
                    }
                    guard pendingLinkCount + gatedCount < Self.maximumPendingLinks else {
                        overflowed = true
                        continue
                    }
                    let pending = PendingRequest(target: target, scheme: targetScheme)
                    // Reading trust on receipt and again before opening prevents later approval
                    // from applying to links already waiting. Arrivals during a dialog always ask.
                    requests.append(.init(request: request, pending: pending,
                                          wasRemembered: !isConfirming && isRemembered(pending)))
                    gatedCount += 1
                } else if url.isFileURL {
                    if localAt == nil { localAt = requests.count }
                    local.append(url)
                } else {
                    requests.append(.init(request: FlayerOpenRequest(source: .url(url))))
                }
            } catch {
                errors.append(error as? FlayerError ?? FlayerError(category: .internalError, message: FL("无法打开此链接")))
            }
        }
        if let localAt { requests.insert(.init(request: Self.request(forLocal: local)), at: localAt) }
        pendingLinkCount += gatedCount
        let id = gatedCount > 0 ? UUID() : nil
        let predecessor = id == nil ? nil : lastGatedBatch?.task
        let task = Task {
            await predecessor?.value
            await handle(requests, gatedCount: gatedCount)
            if let id, lastGatedBatch?.id == id { lastGatedBatch = nil }
        }
        if let id { lastGatedBatch = (id, task) }
        for error in errors { onError?(error) }
        if overflowed { reportLinkOverflow() }
        return task
    }

    func reportLinkOverflow() {
        onError?(FlayerError(category: .permissionDenied, message: FL("待确认的外部链接过多，已拒绝打开多余的链接。")))
    }

    private func handle(_ requests: [PreparedOpen], gatedCount: Int) async {
        var remaining = gatedCount
        var skipDirectOpens = false
        defer { pendingLinkCount -= remaining }
        for entry in requests {
            defer {
                if entry.pending != nil {
                    pendingLinkCount -= 1
                    remaining -= 1
                }
            }
            guard !Task.isCancelled else { break }
            if let pending = entry.pending {
                guard await approve(pending, wasRemembered: entry.wasRemembered) else { continue }
            } else if skipDirectOpens {
                continue
            }
            do { try await handler(entry.request) }
            catch is CancellationError { skipDirectOpens = true }
            catch {
                let reported = error as? FlayerError
                // A downstream error may include the address. Only preserve the category here.
                let fallback = FlayerError(category: reported?.category ?? .internalError, message: FL("无法打开此链接"))
                onError?(entry.pending == nil ? (reported ?? fallback) : fallback)
            }
        }
    }

    private func isRemembered(_ pending: PendingRequest) -> Bool {
        // macOS does not identify the sending app or page. "Source" is the exact target host.
        guard let host = pending.rememberableHost else { return false }
        return rememberedHosts().contains(host)
    }

    private func approve(_ pending: PendingRequest, wasRemembered: Bool) async -> Bool {
        guard let confirmer = confirmer ?? Self.defaultConfirmer else {
            onError?(FlayerError(category: .permissionDenied, message: FL("当前无法确认打开外部链接，已拒绝打开。")))
            return false
        }
        if wasRemembered && isRemembered(pending) { return true }

        isConfirming = true
        defer { isConfirming = false }
        let decision = await confirmer(pending)
        guard !Task.isCancelled else { return false }
        switch decision {
        case .openOnce: return true
        case .openAndRememberSource:
            if let host = pending.rememberableHost { rememberHost(host) }
            return true
        case .cancel: return false
        }
    }

    /// Local items opened together become one queue. A lone playlist file opens as itself (its
    /// parser handles HLS and reports unreadable lists); playlists among other files contribute
    /// their entries in place, so a later request cannot replace the queue an earlier one built.
    /// .cue sheets stay media (mpv reads them).
    static func request(forLocal urls: [URL]) -> FlayerOpenRequest {
        if urls.count == 1 {
            let only = urls[0]
            if PlaylistCodec.isPlaylistFile(only) { return FlayerOpenRequest(source: .playlist(only)) }
            // A cue sheet as one queued file would be swapped for its similarly named audio file.
            if PlaylistStore.isPlaylistFile(only) { return FlayerOpenRequest(source: .url(only)) }
            if only.hasDirectoryPath { return FlayerOpenRequest(source: .folder(only)) }
        }
        let items = urls.flatMap { url -> [URL] in
            guard PlaylistCodec.isPlaylistFile(url), let entries = try? PlaylistCodec.parse(url: url), !entries.isEmpty else { return [url] }
            return entries.map(\.source.url)
        }
        return FlayerOpenRequest(source: .files(items))
    }

    @objc public func openFlayerLink(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        guard let text = pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, text.utf8.count <= 16384,
              let url = FlayerURLRouter.target(of: text), let scheme = url.scheme?.lowercased(),
              ["flayer", "file", "https", "http", "rtsp", "rtmp", "rtmps", "srt", "udp", "rtp"].contains(scheme),
              url.user == nil, url.password == nil else {
            error.pointee = FL("请选择一个有效的媒体或直播链接") as NSString; return
        }
        enqueue([url], fromServicesMenu: true)
    }
}

extension FlayerExternalOpenService.PendingRequest {
    /// For the interface's fixtures and tests: the request a link to `target` raises. Nil when `target` has no scheme.
    init?(target: URL) {
        guard let scheme = target.scheme?.lowercased() else { return nil }
        self.init(target: target, scheme: scheme)
    }
}
