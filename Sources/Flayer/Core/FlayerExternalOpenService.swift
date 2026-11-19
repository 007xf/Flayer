import AppKit

/// A shared URL-scheme / macOS Services entry point. The frontend retains this
/// object as NSApp.servicesProvider and sends application(_:open:) URLs here.
@MainActor
public final class FlayerExternalOpenService: NSObject {
    public typealias OpenHandler = @MainActor (FlayerOpenRequest) async throws -> Void
    private let handler: OpenHandler
    public var onError: ((FlayerError) -> Void)?

    public init(open: @escaping OpenHandler) { handler = open; super.init() }
    public convenience init(controller: any FlayerPlayerControlling) {
        self.init { [weak controller] request in
            guard let controller else { throw CancellationError() }
            try await controller.open(request)
        }
    }
    /// Local items arriving together (several files dropped on the Dock icon or opened from
    /// Finder) open as one queue, like files given at launch; links open one by one. When the
    /// handler reports that an open was cancelled or superseded (the user cancelled, closed or
    /// opened something else), the rest of the batch is dropped.
    public func open(_ urls: [URL]) async {
        var requests: [FlayerOpenRequest] = [], local: [URL] = [], localAt: Int?
        for url in urls {
            do {
                guard let scheme = url.scheme?.lowercased(),
                      ["flayer", "file", "https", "http", "rtsp", "rtmp", "rtmps", "srt", "udp", "rtp"].contains(scheme),
                      url.user == nil, url.password == nil else {
                    throw FlayerError(category: .unsupportedFormat, message: FL("不支持此链接格式"))
                }
                if url.isFileURL {
                    if localAt == nil { localAt = requests.count }
                    local.append(url)
                } else {
                    requests.append(try scheme == "flayer" ? FlayerURLRouter.request(for: url) : FlayerOpenRequest(source: .url(url)))
                }
            } catch {
                onError?(error as? FlayerError ?? FlayerError(category: .internalError, message: FL("无法打开此链接")))
            }
        }
        if let localAt { requests.insert(Self.request(forLocal: local), at: localAt) }
        for request in requests {
            do { try await handler(request) }
            catch is CancellationError { break }
            catch { onError?(error as? FlayerError ?? FlayerError(category: .internalError, message: FL("无法打开此链接"))) }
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
        Task { await open([url]) }
    }
}
