import AppKit
import CryptoKit
import SwiftUI

/// Small utility windows opened from menus, the inspector and settings › 扩展.
@MainActor
enum FlayerUtilityWindows {
    private static var windows: [String: NSWindow] = [:]
    private static var closeObservers: [String: NSObjectProtocol] = [:]
    static var visibleTestIdentifiers: [String] { windows.filter { $0.value.isVisible }.keys.sorted() }
    static var activeCloseObserverCount: Int { closeObservers.count }

    /// The style of a utility window: a transparent title bar over the content (the panel draws its own title).
    static let windowStyle: NSWindow.StyleMask = [.titled, .closable, .resizable, .fullSizeContentView]

    /// The band the title bar takes over the top of the content of a utility window (D9). The content runs under it
    /// (`fullSizeContentView`) but is laid out below it, as the safe area of the real window's hosting view; a hosting view that is
    /// not in a window has no such area, so a measurement of it alone is short by exactly this much.
    static var titleBarHeight: CGFloat {
        let content = NSRect(x: 0, y: 0, width: 100, height: 100)
        return max(NSWindow.frameRect(forContentRect: content, styleMask: [.titled, .closable, .resizable]).height - content.height, 0)
    }

    /// The height a panel needs to show all its content at `width` (nil when it cannot be measured): the content in a hosting view of that
    /// width, whose fitting height is the form's whole height, notice included, plus the title bar band the window puts over it.
    /// (The first version measured the hosting view alone and left the panel's status box and Cancel button below the window edge in
    /// the languages that need the room: the title bar's 28 points were missing.)
    static func fittingHeight<Content: View>(of content: Content, width: CGFloat) -> CGFloat? {
        let hosting = NSHostingView(rootView: content.flayerTextScaleRoot().flayerHostedRoot().frame(width: width))
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: 100)
        hosting.layoutSubtreeIfNeeded()
        let height = hosting.fittingSize.height
        return height.isFinite && height > 0 ? ceil(height + titleBarHeight) : nil
    }

    /// The size a panel opens at (P11): the size it was designed at, taller when the language in use needs more room for its content
    /// (longer labels, notes and notices wrap onto more lines), never taller than `screenHeight`. The window's minimum is not touched.
    static func openingSize(designed size: NSSize, contentHeight: CGFloat?, screenHeight: CGFloat) -> NSSize {
        guard let contentHeight else { return size }
        return NSSize(width: size.width, height: min(max(size.height, contentHeight), max(size.height, screenHeight)))
    }

    /// The open window of a panel, nil when it is not open.
    static func window(id: String) -> NSWindow? { windows[id] }

    /// Closes the window of `id` (its `willClose` clears the entry); nothing happens when it is not open.
    static func close(id: String) { windows[id]?.close() }

    /// The ids of the local-tool windows whose own switch, or the master switch above it, is off in `p`.
    static func localToolWindows(disabledIn p: FlayerPreferences) -> [String] {
        [(FlayerLocalFeature.subtitleSync, "subtitle-sync"), (.smartPlaylists, "smart-playlists"), (.episodePatterns, "episode-patterns")]
            .filter { !p.allowsLocal($0.0) }.map(\.1)
    }

    /// Closes the windows of the tools `p` no longer allows (the online subtitle panel has no switch and stays).
    static func closeLocalTools(disabledIn p: FlayerPreferences) {
        for id in localToolWindows(disabledIn: p) { close(id: id) }
    }

    /// The height a window has after content appeared in it (the step list, a status): never smaller than it is, as tall as the content
    /// needs when the screen's visible height holds all of it, else 92 % of that height (a window the person made taller stays as it is).
    static func grownHeight(current: CGFloat, needed: CGFloat?, visibleHeight: CGFloat) -> CGFloat {
        guard let needed, needed.isFinite else { return current }
        // A page that can be shown whole is not cut short to keep the window away from the screen's edges.
        return max(current, needed <= visibleHeight ? needed : visibleHeight * 0.92)
    }

    /// Grows the open window of `id` to show `content` whole when it needs more room than the window has. The top edge stays; the
    /// window never shrinks and stays inside the screen's visible area. Nothing happens when the window is not open or already tall enough.
    static func growToFit<Content: View>(id: String, @ViewBuilder content: () -> Content) {
        guard let window = windows[id], window.isVisible else { return }
        let visible = (window.screen ?? NSScreen.main)?.visibleFrame
        let width = window.contentView?.bounds.width ?? window.frame.width
        let body = content()
        let target = grownHeight(current: window.frame.height,
                                 needed: fittingHeight(of: RoomToolWindow(stage: nil) { body }, width: width),
                                 visibleHeight: visible?.height ?? 900)
        guard target > window.frame.height + 0.5 else { return }
        var frame = window.frame
        frame.origin.y -= target - frame.height
        frame.size.height = target
        if let visible, frame.minY < visible.minY { frame.origin.y = visible.minY }
        window.setFrame(frame, display: true, animate: false)
    }

    static func present<Content: View>(id: String, title: String, size: NSSize, minSize: NSSize? = nil,
                                       sizingOptions: NSHostingSizingOptions? = nil, parent: NSWindow?,
                                       stage: RoomStage? = nil, onClose: (@MainActor () -> Void)? = nil,
                                       @ViewBuilder content: () -> Content) {
        if let window = windows[id] { window.makeKeyAndOrderFront(nil); return }
        let screenHeight = ((parent?.screen ?? NSScreen.main)?.visibleFrame.height ?? 900) * 0.92
        let designed = size
        let body = content()
        let size = openingSize(designed: designed, contentHeight: fittingHeight(of: RoomToolWindow(stage: nil) { body }, width: designed.width),
                               screenHeight: screenHeight)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: windowStyle,
                              backing: .buffered, defer: false)
        window.title = title
        window.titleVisibility = .hidden  // the panel draws its own title
        RoomToolWindow<Content>.configure(window, stage: stage)
        window.isReleasedWhenClosed = false
        window.minSize = minSize ?? NSSize(width: designed.width * 0.8, height: designed.height * 0.7)
        let hosting = NSHostingView(rootView: RoomToolWindow(stage: stage) { body }.flayerTextScaleRoot().flayerHostedRoot())
        if let sizingOptions { hosting.sizingOptions = sizingOptions }
        window.contentView = hosting
        if let parent {
            let frame = parent.frame
            window.setFrameOrigin(NSPoint(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2))
        } else {
            window.center()
        }
        windows[id] = window
        if let previous = closeObservers.removeValue(forKey: id) {
            NotificationCenter.default.removeObserver(previous)
        }
        closeObservers[id] = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
            MainActor.assumeIsolated {
                if let token = closeObservers.removeValue(forKey: id) {
                    NotificationCenter.default.removeObserver(token)
                }
                windows[id] = nil
                onClose?()
            }
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

@MainActor private func currentLocalMedia(_ session: FlayerSession) -> URL? {
    guard let url = session.model.media?.sourceURL, url.isFileURL, FileManager.default.fileExists(atPath: url.path) else { return nil }
    return url
}

/// The local file the player is playing, with the generation of that playback: the identity a long job (a search, an analysis) is
/// tied to. A file URL alone is not a playback identity; the generation tells a reopened file from the one the job began with.
struct LocalMediaTarget: Equatable {
    let url: URL
    let generation: UInt64

    /// The playback in a loading or ready item whose original source is an existing local file; nil otherwise.
    @MainActor static func current(_ session: FlayerSession) -> LocalMediaTarget? {
        let player = session.controller
        guard player.item.stage == .loading || player.item.stage == .ready,
              let source = player.originalSource, source.isLocalFile,
              let url = currentLocalMedia(session), url.standardizedFileURL == source.url.standardizedFileURL else { return nil }
        return LocalMediaTarget(url: url, generation: player.generation)
    }
}

private func cacheFolder(_ name: String) -> URL {
    if let root = FlayerUITestEnvironment.rootURL {
        let folder = root.appendingPathComponent("05 面板缓存/" + name, isDirectory: true)  // l10n-ignore
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
    let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!.appendingPathComponent("Flayer/\(name)", isDirectory: true)
    try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return base
}

// MARK: - Field rows of the utility panels

/// A labelled field in a grouped form of a utility panel. It is `UtilityFieldRow` with one change (G1): the label column is as wide as the
/// widest label of the panel's rows in the language in use (`column`, never narrower than today's), so a label does not wrap beside its
/// field and the fields of one panel start at one edge.
struct PanelFieldRow: View {
    let label: String
    let column: CGFloat
    let placeholder: String
    @Binding var text: String
    var isSecure = false
    var fieldWidth: CGFloat? = nil
    var trailing: AnyView? = nil

    /// The widest label up to a third of a 560 pt panel, at least today's column.
    static func column(for labels: [String], textScale: CGFloat) -> CGFloat {
        let font = FlayerFit.nsFont(.body, scale: textScale)
        let widest = labels.map { FlayerFit.textWidth($0, font: font) }.max() ?? 0
        return max(FlayerMetrics.utilityLabelColumn, min(ceil(widest) + 2, 190))
    }

    var body: some View {
        HStack(spacing: FlayerSpace.md) {
            Text(label).fixedSize(horizontal: false, vertical: true)
                .frame(width: column, alignment: .leading)
            FlayerField(placeholder: placeholder, text: $text, isSecure: isSecure, minHeight: FlayerMetrics.compactFieldHeight)
                .labelsHidden()
                .multilineTextAlignment(.leading)
                .frame(width: fieldWidth)
                .frame(maxWidth: fieldWidth == nil ? .infinity : nil)
            if fieldWidth != nil { Spacer(minLength: 0) }
            if let trailing { trailing }
        }
    }
}

// MARK: - Online subtitles (OpenSubtitles)

/// The writing a person looks for: the search asks the service for the language codes of one script.
enum OnlineSubtitleScript: String, CaseIterable {
    case simplified, traditional, both, all
}

/// The pure rules of the online subtitle panel: language codes, names, empty-result texts, network error texts.
enum OnlineSubtitleRules {
    /// The key of the remembered script (a panel choice, not a setting: it is not exported).
    static let scriptDefaultsKey = "flayer.onlineSubtitles.script"
    static let defaultScript = OnlineSubtitleScript.both

    /// The language codes the search asks for; an empty list does not filter.
    static func codes(_ script: OnlineSubtitleScript) -> [String] {
        switch script {
        case .simplified: ["zh-Hans"]
        case .traditional: ["zh-Hant"]
        case .both: ["zh"]
        case .all: []
        }
    }

    static var scriptItems: [(OnlineSubtitleScript, String)] {
        [(.simplified, FL("简体")), (.traditional, FL("繁体")), (.both, FL("简繁")), (.all, FL("全部语言"))]
    }

    /// What VoiceOver says for a script.
    static func spokenName(_ script: OnlineSubtitleScript) -> String {
        switch script {
        case .simplified: FL("简体中文")
        case .traditional: FL("繁体中文")
        case .both: FL("简体和繁体中文")
        case .all: FL("全部语言")
        }
    }

    /// The name of a result's language: the two Chinese scripts by their own names, any other code by the system's name in `locale`,
    /// the code itself when the system has none.
    static func languageName(_ code: String, locale: Locale = Locale(identifier: FlayerL10n.current.rawValue)) -> String {
        switch code.lowercased() {
        case "zh-cn": return FL("简体中文")
        case "zh-tw": return FL("繁体中文")
        case "zh": return FL("中文")
        default:
            guard let name = locale.localizedString(forLanguageCode: code), !name.isEmpty else { return code }
            return name
        }
    }

    /// The status text of a search that found nothing.
    static func emptyMessage(_ script: OnlineSubtitleScript) -> String {
        switch script {
        case .simplified: FL("没有找到简体中文字幕。可以改选“简繁”或“全部语言”再搜索。")
        case .traditional: FL("没有找到繁体中文字幕。可以改选“简繁”或“全部语言”再搜索。")
        case .both: FL("没有找到中文字幕。可以改选“全部语言”再搜索。")
        case .all: FL("没有找到匹配的字幕")
        }
    }

    /// The text of a network error: nil for any other error, which keeps its own description.
    static func networkMessage(_ error: Error) -> String? {
        guard let error = error as? URLError else { return nil }
        switch error.code {
        case .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost, .dataNotAllowed: return FL("当前无法连接网络。")
        case .timedOut: return FL("连接 OpenSubtitles 超时，请稍后重试。")
        default: return nil
        }
    }

    /// The reason shown after 搜索失败：/下载失败：.
    static func failureReason(_ error: Error) -> String { networkMessage(error) ?? error.localizedDescription }
}

@MainActor
final class OnlineSubtitleState: ObservableObject {
    // Captured when the user invokes a search. A file URL alone is not a playback identity:
    // reopening A after B (or after Stop) must never revive results from the previous A.
    struct Target: Equatable {
        let url: URL
        let generation: UInt64
        let cacheGeneration: UUID?
    }

    private var resultsFor: Target?
    private var searchID: UUID?
    private var downloadID: UUID?
    private(set) var searchTask: Task<Void, Never>?
    private var downloadTask: Task<Void, Never>?

    @Published var apiKey = ""
    @Published private(set) var keyStatus = OpenSubtitlesKeyStatus(source: nil, hasSavedKey: false)
    // Unknown until the local status is read; never flash a key prompt in a bundled build.
    @Published private(set) var keyStatusLoaded = false
    var hasKey: Bool { keyStatus.hasKey }
    var canSearch: Bool { hasKey && downloading == nil }
    var showsAPIKeyRow: Bool { keyStatusLoaded && keyStatus.source != .builtIn && !isolatedBundledBuild }
    var panelStatus: String? {
        guard showsAPIKeyRow, !hasKey else { return message }
        let hint = FlayerL10n.$override.withValue(interfaceLanguage) {
            FL("先填写你自己的 OpenSubtitles API Key。")
        }
        return message.map { $0 + "\n" + hint } ?? hint
    }
    @Published var hasToken = false
    /// The script of the search (remembered in `defaults` when there are any).
    @Published var script: OnlineSubtitleScript = OnlineSubtitleRules.defaultScript {
        didSet { if script != oldValue { defaults?.set(script.rawValue, forKey: OnlineSubtitleRules.scriptDefaultsKey) } }
    }
    @Published var searching = false
    @Published var hits: [OnlineSubtitleHit] = []
    /// What `message` says, so that `refreshKey()` can drop what has stopped being true. Any plain assignment is `.other`.
    private enum MessageKind: Equatable {
        /// The sign-in expired; `rest` is the part of the text that still holds after signing in again.
        case signInExpired(rest: String?)
        /// The result of saving or removing the key in this panel.
        case keyChange
        case other
    }
    private var messageKind = MessageKind.other
    @Published var message: String? { didSet { messageKind = .other } }
    @Published var downloading: String?
    /// What the 当前文件 row shows instead of the playing file (a snapshot only).
    private(set) var currentFileOverride: String?
    private let isolated: Bool
    private let isolatedBundledBuild: Bool
    // The panel's interface language is fixed at launch; keep status composition in it on later AppKit layout passes.
    private let interfaceLanguage: FlayerL10n.Language
    private let makeClient: () throws -> OpenSubtitlesRESTClient
    private let defaults: UserDefaults?
    /// What a finished search tells VoiceOver (a seam: the default posts the announcement).
    var announce: (String) -> Void = { AccessibilityNotification.Announcement($0).post() }

    /// A snapshot supplies the whole state and nothing is read from or written to `defaults`.
    init(snapshot: FlayerOnlineSubtitleSnapshot? = nil, defaults: UserDefaults? = .standard,
         isolated: Bool = ArtworkOnlineEnvironment.isIsolated,
         bundledBuild: Bool? = nil,
         makeClient: @escaping () throws -> OpenSubtitlesRESTClient = { try .init() }) {
        self.isolated = isolated || snapshot != nil
        interfaceLanguage = FlayerL10n.current
        isolatedBundledBuild = snapshot == nil && isolated
            && (bundledBuild ?? OnlineSubtitleSettingsKeyServices.isBundledBuild)
        self.makeClient = makeClient
        if let snapshot {
            self.defaults = nil
            let source = snapshot.keySource ?? (snapshot.hasKey ? .saved : nil)
            keyStatus = .init(source: source, hasSavedKey: snapshot.hasSavedKey ?? (source == .saved))
            keyStatusLoaded = true
            hasToken = snapshot.hasToken; script = snapshot.script
            hits = snapshot.hits; message = snapshot.message
            searching = snapshot.searching; downloading = snapshot.downloading
            currentFileOverride = snapshot.currentFile
            return
        }
        self.defaults = defaults
        if let raw = defaults?.string(forKey: OnlineSubtitleRules.scriptDefaultsKey), let saved = OnlineSubtitleScript(rawValue: raw) { script = saved }
    }

    func refreshKey() {
        defer { if !keyStatusLoaded { keyStatusLoaded = true } }
        guard !isolated else {
            keyStatus = .init(source: nil, hasSavedKey: false); hasToken = false
            message = FL("GUI 验收使用隔离数据，尚未配置真实服务凭据"); return
        }
        let service = try? makeClient()
        let wasSignedIn = hasToken, hadSavedKey = keyStatus.hasSavedKey
        keyStatus = service?.keyStatus ?? .init(source: nil, hasSavedKey: false)
        hasToken = service?.hasLoginToken ?? false
        if !wasSignedIn, hasToken, case .signInExpired(let rest) = messageKind { message = rest }
        if keyStatus.hasSavedKey != hadSavedKey, messageKind == .keyChange { message = nil }
    }

    private func show(_ text: String?, as kind: MessageKind) {
        message = text
        messageKind = kind
    }

    func client() throws -> OpenSubtitlesRESTClient {
        guard !isolated else { throw FlayerError(category: .permissionDenied, message: FL("GUI 隔离验收不读取或写入真实服务凭据")) }
        return try makeClient()
    }

    func saveKey(_ key: String?) {
        do {
            try client().saveAPIKey(key)
            apiKey = ""
            refreshKey()
            show(key == nil ? FL("已移除 API Key") : FL("API Key 已保存到钥匙串"), as: .keyChange)
        } catch { message = FL("保存失败：\(error.localizedDescription)") }
    }

    private func target(_ session: FlayerSession) -> Target? {
        let player = session.controller
        guard player.item.stage == .loading || player.item.stage == .ready, let original = player.originalSource else { return nil }
        return Target(url: original.url, generation: player.generation, cacheGeneration: FlayerSubtitleCaches.application.downloadGeneration)
    }

    func currentTitle(_ session: FlayerSession) -> String? {
        guard let media = target(session) else { return nil }
        if OpenSubtitleSearchMetadata.isLocal(media.url) { return media.url.lastPathComponent }
        return OpenSubtitleSearchMetadata.forSource(session.controller.originalSource?.title, url: media.url)?.title
            ?? FL("当前媒体")
    }

    @discardableResult
    func search(_ session: FlayerSession) -> Task<Void, Never>? {
        guard let media = target(session) else { message = FL("请先播放一个媒体项目"); return nil }
        let metadata: OpenSubtitleSearchMetadata?
        if VodURLCodec.decode(media.url) != nil {
            let cached = session.hasVodLoaded ? session.vod : nil
            let store = cached?.itemStore ?? VodItemStore(databaseURL: session.controller.library.databaseURL, readOnly: true)
            metadata = store.subtitleQuery(for: media.url, playingTitle: cached?.playingTitle)
        } else {
            metadata = OpenSubtitleSearchMetadata.forSource(session.controller.originalSource?.title, url: media.url)
        }
        guard metadata != nil || OpenSubtitleSearchMetadata.isLocal(media.url) else {
            cancelSearch(silently: true); cancelDownload(silently: true)
            message = FL("当前媒体没有可用于搜索字幕的片名。")
            return nil
        }
        return search(for: media, current: { self.target(session) }, usingDetails: { url, codes, expired in
            try await self.client().searchDetails(mediaURL: url, languages: codes, metadata: metadata, onExpiry: expired)
        })
    }

    @discardableResult
    func search(for target: Target, current: @escaping @MainActor () -> Target?,
                using fetch: @escaping @MainActor (URL, [String]) async throws -> [OnlineSubtitleHit]) -> Task<Void, Never> {
        search(for: target, current: current, usingDetails: { url, codes, _ in
            .init(hits: try await fetch(url, codes), signInExpired: false)
        })
    }

    @discardableResult
    func search(for target: Target, current: @escaping @MainActor () -> Target?,
                usingDetails fetch: @escaping @MainActor (URL, [String], @MainActor () -> Void) async throws -> OpenSubtitlesSearchResult) -> Task<Void, Never> {
        searchTask?.cancel(); downloadTask?.cancel(); downloadTask = nil
        let id = UUID()
        searchID = id; downloadID = nil; downloading = nil; resultsFor = nil
        searching = true; message = nil; hits = []
        let chosen = script
        let codes = OnlineSubtitleRules.codes(chosen)
        let task = Task { @MainActor in
            defer { if searchID == id { searching = false; searchTask = nil } }
            guard !Task.isCancelled, searchID == id, current() == target else { return }
            do {
                let reply = try await fetch(target.url, codes) {
                    // The client has expired this account's bearer, even if the media has since changed.
                    self.hasToken = false
                }
                guard !Task.isCancelled, searchID == id, current() == target else { return }
                let found = reply.hits
                hits = found; resultsFor = target
                let expired = reply.signInExpired ? OpenSubtitlesRESTError.signInExpired.localizedDescription : nil
                if found.isEmpty {
                    let nothing = OnlineSubtitleRules.emptyMessage(chosen)
                    let text = [expired, nothing].compactMap { $0 }.joined(separator: " ")
                    show(text, as: reply.signInExpired ? .signInExpired(rest: nothing) : .other)
                    announce(text)
                } else {
                    show(expired, as: reply.signInExpired ? .signInExpired(rest: nil) : .other)
                    announce(FL("找到 \(found.count) 条字幕"))
                }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled, searchID == id, current() == target else { return }
                message = FL("搜索失败：\(OnlineSubtitleRules.failureReason(error))")
            }
        }
        searchTask = task
        return task
    }

    /// Stops the search that is going: its result never shows, the results list is emptied and (unless `silently`) the status says so.
    func cancelSearch(silently: Bool = false) {
        searchTask?.cancel(); searchTask = nil
        searchID = nil; searching = false; hits = []; resultsFor = nil
        if !silently { message = FL("已取消搜索") }
    }

    /// Stops the download that is going: nothing is written or loaded, the results stay and (unless `silently`) the status says so.
    func cancelDownload(silently: Bool = false) {
        downloadTask?.cancel(); downloadTask = nil
        downloadID = nil; downloading = nil
        if !silently { message = FL("已取消下载") }
    }

    static func cacheFileName(_ target: Target, hit: OnlineSubtitleHit) -> String {
        let stem: String
        if OpenSubtitleSearchMetadata.isLocal(target.url) {
            stem = target.url.deletingPathExtension().lastPathComponent
        } else {
            // VOD targets carry their stable identity, never the transient playback address.
            let digest = SHA256.hash(data: Data(target.url.absoluteString.utf8)).prefix(12)
            stem = "subtitle-" + digest.map { String(format: "%02x", $0) }.joined()
        }
        // Reserve the entire valid ID/language/extension suffix before truncating the media.
        let prefix = ".\(hit.downloadID).\(hit.language)."
        let rawExtension = hit.format.isEmpty ? "srt" : hit.format.lowercased()
        let ext = prefix.utf8.count + rawExtension.utf8.count < 200 ? rawExtension : "srt"
        let suffix = prefix + ext, room = max(1, 200 - suffix.utf8.count)
        var media = WebDAVClient.safeFileName(stem)
        while !media.isEmpty, media.utf8.count > room { media.removeLast() }
        return WebDAVClient.safeFileName((media.isEmpty ? String("subtitle".prefix(room)) : media) + suffix)
    }

    @discardableResult
    func download(_ hit: OnlineSubtitleHit, session: FlayerSession,
                  attaching: (@MainActor (URL, UInt64) async throws -> UInt64)? = nil) -> Task<Void, Never>? {
        let folder = FlayerSubtitleCaches.application.online
        return download(hit, current: { self.target(session) }, fetchDetails: { hit, expired in
                    try await self.client().downloadDetails(hit, onExpiry: expired)
                 }, persist: { data, target in
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let url = folder.appendingPathComponent(Self.cacheFileName(target, hit: hit))
                    try data.write(to: url, options: .atomic)
                    return url
                 }, lookup: { folder.appendingPathComponent(Self.cacheFileName($0, hit: hit)) }, attach: attaching ?? { url, generation in
                    try await session.controller.addExternalTrack(url, kind: .subtitle, expectedGeneration: generation)
                 }, didAttach: {
                    session.ui.showOSD(FL("已加载字幕：\(hit.language)"), symbol: "captions.bubble")
                 })
    }

    @discardableResult
    func download(_ hit: OnlineSubtitleHit, current: @escaping @MainActor () -> Target?,
                  fetch: @escaping @MainActor (OnlineSubtitleHit) async throws -> Data,
                  persist: @escaping @MainActor (Data, Target) throws -> URL,
                  lookup: @escaping @MainActor (Target) -> URL? = { _ in nil },
                  attach: @escaping @MainActor (URL, UInt64) async throws -> UInt64,
                  didAttach: @escaping @MainActor () -> Void) -> Task<Void, Never>? {
        download(hit, current: current, fetchDetails: { hit, _ in .init(data: try await fetch(hit)) },
                 persist: persist, lookup: lookup, attach: attach, didAttach: didAttach)
    }

    @discardableResult
    func download(_ hit: OnlineSubtitleHit, current: @escaping @MainActor () -> Target?,
                  fetchDetails fetch: @escaping @MainActor (OnlineSubtitleHit, @MainActor () -> Void) async throws -> OpenSubtitlesDownloadResult,
                  persist: @escaping @MainActor (Data, Target) throws -> URL,
                  lookup: @escaping @MainActor (Target) -> URL? = { _ in nil },
                  inspectCache: @escaping @MainActor (OnlineSubtitleCacheEntry) async -> Bool = { await $0.contentIsUsable() },
                  attach: @escaping @MainActor (URL, UInt64) async throws -> UInt64,
                  didAttach: @escaping @MainActor () -> Void) -> Task<Void, Never>? {
        guard let target = resultsFor, current() == target else {
            hits = []; resultsFor = nil; return nil
        }
        guard hits.contains(hit), downloading == nil else { return nil }
        let id = UUID()
        downloadID = id; downloading = hit.id
        let task = Task { @MainActor in
            defer { if downloadID == id { downloading = nil; downloadTask = nil } }
            @MainActor func isCurrent() -> Bool { !Task.isCancelled && downloadID == id && current() == target }
            guard isCurrent() else { return }
            let cached = lookup(target).flatMap(OnlineSubtitleCacheEntry.init)
            guard isCurrent() else { return }
            do {
                var usableCache: URL?
                if let cached {
                    let usable = await inspectCache(cached)
                    guard isCurrent(), cached.isUnchanged else { return }
                    if usable { usableCache = cached.url }
                    else if !cached.removeIfUnchanged() {
                        if cached.isUnchanged { throw OpenSubtitlesRESTError.invalidResponse }
                        return
                    }
                }

                let url: URL, remaining: Int?
                if let usableCache {
                    url = usableCache; remaining = nil
                } else {
                    let reply = try await fetch(hit) {
                        self.hasToken = false
                    }
                    guard isCurrent() else { return }
                    let usable = await DownloadedSubtitleContent.isSubtitle { reply.data }
                    // No suspension between the last ownership check and the write.
                    guard isCurrent() else { return }
                    guard usable else { throw OpenSubtitlesRESTError.invalidResponse }
                    url = try persist(reply.data, target); remaining = reply.remaining
                }
                guard isCurrent() else { return }
                // The AV -> mpv transition for an external subtitle legally reopens this
                // same media. Only the generation attested by the player may publish success.
                let committed = try await attach(url, target.generation)
                let installed = Target(url: target.url, generation: committed, cacheGeneration: target.cacheGeneration)
                guard !Task.isCancelled, downloadID == id, current() == installed else { return }
                // An attested carrier reopen need not force a second search to choose
                // another subtitle from this same result batch.
                resultsFor = installed
                didAttach()
                if let remaining { message = FL("已加载 \(hit.fileName)，剩余下载次数：\(remaining)") }
                else { message = FL("已加载 \(hit.fileName)") }
            } catch is CancellationError {
            } catch let error as FlayerError where error.category == .cancelled {
            } catch let error as URLError where error.code == .cancelled {
            } catch {
                guard isCurrent() else { return }
                let expired = error as? OpenSubtitlesRESTError == .signInExpired
                show(FL("下载失败：\(OnlineSubtitleRules.failureReason(error))"), as: expired ? .signInExpired(rest: nil) : .other)
            }
        }
        downloadTask = task
        return task
    }
}

/// What a snapshot puts into the online subtitle panel instead of reading the keychain (nothing else reads it).
struct FlayerOnlineSubtitleSnapshot {
    var hasKey = false
    var hits: [OnlineSubtitleHit] = []
    var message: String?
    var searching = false
    var downloading: String?
    var script = OnlineSubtitleScript.both
    var hasToken = false
    /// The name the 当前文件 row shows instead of the file that plays (the render surfaces).
    var currentFile: String?
    var keySource: MetadataKeyOrigin?
    var hasSavedKey: Bool?
}

/// Required service credit, deliberately verbatim in every language. A native Link is separately focusable.
struct OpenSubtitlesAttribution: View {
    static let prefix = "Subtitles provided by"
    static let site = "OpenSubtitles.com"
    static let url = URL(string: "https://www.opensubtitles.com")!

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.xs) {
            Text(verbatim: Self.prefix).foregroundStyle(FlayerPalette.textSecondary)
            Link(destination: Self.url) { Text(verbatim: Self.site) }
                .buttonStyle(.link)
                .tint(Color(nsColor: .linkColor))
                .flayerLayoutProbe("osub.attribution.link")
        }
        .flayerFont(.caption)
        .accessibilityElement(children: .contain)
    }
}

struct FlayerOnlineSubtitlePanel: View {
    let session: FlayerSession
    @StateObject private var state: OnlineSubtitleState
    private let isSnapshot: Bool
    @Environment(\.flayerTextScale) private var textScale
    @Environment(\.flayerLayoutProbe) private var layoutProbe

    init(session: FlayerSession, snapshot: FlayerOnlineSubtitleSnapshot? = nil,
         makeState: @escaping @MainActor (FlayerOnlineSubtitleSnapshot?) -> OnlineSubtitleState = { OnlineSubtitleState(snapshot: $0) }) {
        self.session = session
        _state = StateObject(wrappedValue: makeState(snapshot))
        isSnapshot = snapshot != nil
    }

    static let windowSizingOptions: NSHostingSizingOptions? = nil

    static func show(session: FlayerSession) {
        FlayerUtilityWindows.present(id: "online-subtitles", title: FL("在线字幕"), size: FlayerMetrics.utilityOnlineSubtitlesSize.nsSize, minSize: FlayerMetrics.utilityOnlineSubtitlesMinimum.nsSize, sizingOptions: windowSizingOptions, parent: session.window, stage: session.ui.stage) {
            FlayerOnlineSubtitlePanel(session: session)
        }
    }

    var body: some View {
        let column = PanelFieldRow.column(for: ["API Key"], textScale: textScale)
        let page = UtilityPanelPage(title: FL("在线字幕"), status: state.panelStatus, inRoom: true) {
            Section(FL("OpenSubtitles 账号")) {
                if state.showsAPIKeyRow {
                    if state.keyStatus.hasSavedKey {
                        FlayerSettingsActionRow(title: "API Key") {
                            HStack(spacing: FlayerSpace.md) {
                                PanelDoneLabel(title: FL("已保存"))
                                SettingsButton(FL("移除")) { state.saveKey(nil) }
                            }
                        }
                        .flayerLayoutProbe("osub.panel.key.saved")
                    } else {
                        PanelFieldRow(label: "API Key", column: column, placeholder: FL("在 opensubtitles.com 免费申请后粘贴"), text: $state.apiKey, isSecure: true,
                                      trailing: AnyView(SettingsButton(FL("保存")) { state.saveKey(state.apiKey) }.disabled(state.apiKey.isEmpty)))
                            .flayerLayoutProbe("osub.panel.key.input")
                    }
                }
                if state.keyStatusLoaded {
                    if state.hasToken {
                        accountRow(signedIn: true).flayerLayoutProbe("osub.panel.account.signedIn")
                    } else {
                        accountRow(signedIn: false).flayerLayoutProbe("osub.panel.account.signedOut")
                    }
                }
            }
            Section(FL("搜索")) {
                UtilityValueRow(FL("当前文件"), value: state.currentFileOverride ?? state.currentTitle(session) ?? FL("未播放媒体"))
                scriptChoiceRow
                    .disabled(state.searching)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(FL("字幕语言"))
                    .accessibilityValue(OnlineSubtitleRules.spokenName(state.script))
                HStack(spacing: FlayerSpace.sm) {
                    Spacer()
                    if state.searching {
                        ProgressView().controlSize(.small).accessibilityHidden(true)
                        Text(FL("正在搜索…")).settingsCaption()
                        SettingsButton(FL("取消搜索"), isCancel: true) { state.cancelSearch() }
                    } else {
                        SettingsButton(FL("搜索字幕"), prominent: true, isDefault: true) { state.search(session) }
                            .disabled(!state.canSearch)
                            .flayerLayoutProbe("osub.panel.search")
                    }
                }
                OpenSubtitlesAttribution()
                    .flayerLayoutProbe("osub.panel.attribution")
            }
            if !state.hits.isEmpty {
                Section(FL("结果（\(state.hits.count)）")) {
                    ForEach(state.hits) { hit in resultRow(hit) }
                }
            }
        }
        return page.background {
            // Observe the exact notice supplied by the mounted page, not the model's proposed text.
            if layoutProbe != nil, let status = page.status {
                Color.clear.frame(width: 1, height: 1).flayerLayoutProbe("osub.panel.notice." + status).id(status)
            }
        }
        .onAppear { if !isSnapshot { state.refreshKey() } }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            if !isSnapshot { state.refreshKey() }
        }
        .onDisappear {
            guard !isSnapshot else { return }
            state.cancelSearch(silently: true)
            state.cancelDownload(silently: true)
        }
    }

    private func accountRow(signedIn: Bool) -> some View {
        FlayerSettingsActionRow(title: FL("状态")) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: FlayerSpace.md) {
                    accountStatus(signedIn: signedIn); accountButton(signedIn: signedIn)
                }
                .fixedSize()
                VStack(alignment: .trailing, spacing: FlayerSpace.xs) {
                    accountStatus(signedIn: signedIn); accountButton(signedIn: signedIn)
                }
            }
        }
    }

    @ViewBuilder private func accountStatus(signedIn: Bool) -> some View {
        if signedIn {
            PanelDoneLabel(title: FL("已登录"))
        } else {
            Text(FL("未登录（可选）")).foregroundStyle(FlayerPalette.textSecondary)
        }
    }

    private func accountButton(signedIn: Bool) -> some View {
        SettingsButton(signedIn ? FL("在设置中管理…") : FL("在设置中登录…")) { session.onShowSettings?(.subtitles) }
    }

    private var scriptChoiceRow: some View {
        let label = FL("字幕语言")
        let items = OnlineSubtitleRules.scriptItems
        let text = Text(label).flayerDisabledLabel()
        let segmented = FlayerFittingPicker(label: label, selection: $state.script, items: items).segmented
        let menu = Picker(label, selection: $state.script) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in Text(verbatim: item.1).tag(item.0) }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .fixedSize(horizontal: true, vertical: false)
        .roomPopUpValue()

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: FlayerSpace.md) {
                text.fixedSize()
                Spacer(minLength: 0)
                segmented
            }
            HStack(spacing: FlayerSpace.md) {
                text.fixedSize()
                Spacer(minLength: 0)
                // The painted system pop-up is inset another four points inside its view.
                // Match the trailing edge of the section's values without moving other settings pickers.
                menu.padding(.trailing, -FlayerSpace.xs)
            }
            VStack(alignment: .leading, spacing: FlayerSpace.xs) {
                text.fixedSize(horizontal: false, vertical: true)
                FlayerSegmentPopup(label: label, selection: $state.script, items: items, form: .fullWidth)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func resultRow(_ hit: OnlineSubtitleHit) -> some View {
        let isDownloading = state.downloading == hit.id
        let info = VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
            Text(verbatim: hit.release.isEmpty ? hit.fileName : hit.release).lineLimit(1)
            Text(FL("\(OnlineSubtitleRules.languageName(hit.language)) · \(hit.format.uppercased()) · 下载 \(hit.downloads) · 评分 \(FlayerL10n.decimal("%.1f", hit.rating))"))
                .settingsCaption()
        }
        let action = HStack(spacing: FlayerSpace.sm) {
            if isDownloading {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                SettingsButton(FL("取消下载"), isCancel: true) { state.cancelDownload() }
            } else {
                SettingsButton(FL("下载并加载")) { state.download(hit, session: session) }.disabled(state.downloading != nil)
            }
        }
        ViewThatFits(in: .horizontal) {
            HStack { info; Spacer(minLength: FlayerSpace.md); action }
            VStack(alignment: .leading, spacing: FlayerSpace.sm) { info; action.frame(maxWidth: .infinity, alignment: .trailing) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityValue(isDownloading ? FL("正在下载") : "")
    }
}

// MARK: - AI transcription (Whisper / Apple Speech)

@MainActor
protocol TranscriptionStateDefaults {
    func bool(forKey key: String) -> Bool
    func string(forKey key: String) -> String?
    func set(_ value: Any?, forKey key: String)
}

extension UserDefaults: TranscriptionStateDefaults {}

@MainActor
final class TranscriptionState: ObservableObject {
    enum Engine: String, CaseIterable { case whisper, apple }
    /// The remembered choices of the translation after the transcription (the switch, the language, the output).
    enum Remembered {
        static let translates = "flayer.transcribe.translate"
        static let target = "flayer.transcribe.target"
        static let mode = "flayer.transcribe.translateMode"
        static let model = "flayer.transcribe.model"
        static let quality = "flayer.transcribe.quality"
        static let prompt = "flayer.transcribe.initialPrompt"
        static func language(_ engine: Engine) -> String { "flayer.transcribe.language." + engine.rawValue }
    }
    @Published var engine: Engine = .whisper {
        didSet {
            if engine != oldValue {
                installationProblem = nil
                language = defaultLanguage(for: engine)
            }
        }
    }
    @Published var models: [URL] = []
    @Published private(set) var availableModels: [WhisperAvailableModel] = []
    @Published private(set) var isRefreshingModels = false
    @Published var model: URL? {
        didSet {
            guard remembers, !applyingInventory, model != oldValue else { return }
            if let model, !availableModels.contains(where: { $0.url == model }) {
                manuallyChosenModel = model
                refreshModels()
            } else {
                rememberModel()
            }
        }
    }
    @Published var language = "auto" {
        didSet {
            guard !AppleSpeechTranscriber.requiresLanguage(language) else { return }
            chosenLanguages[engine] = language
            if remembers { defaults?.set(language, forKey: Remembered.language(engine)) }
        }
    }
    @Published var quality: TranscriptionQuality = .balanced {
        didSet { if remembers { defaults?.set(quality.rawValue, forKey: Remembered.quality) } }
    }
    @Published var initialPrompt = "" {
        didSet {
            let prompt = TranscriptionPrompt.limited(initialPrompt)
            if initialPrompt != prompt { initialPrompt = prompt }
            if remembers { defaults?.set(prompt, forKey: Remembered.prompt) }
        }
    }
    @Published var message: String? { didSet { if message != nil, oldValue == nil { needsRoom?() } } }
    /// Whisper installation problem (missing bundled whisper-cli or FFmpeg); blocks Whisper runs and shows a warning card.
    @Published private(set) var installationProblem: String? { didSet { if installationProblem != nil, oldValue == nil { needsRoom?() } } }
    @Published var translates = false { didSet { if remembers { defaults?.set(translates, forKey: Remembered.translates) } } }
    @Published var targetLanguage = "zh-Hans" { didSet { if remembers { defaults?.set(targetLanguage, forKey: Remembered.target) } } }
    @Published var mode: FlayerTranslationMode = .bilingual { didSet { if remembers { defaults?.set(mode.rawValue, forKey: Remembered.mode) } } }
    /// The steps of the run that is going or ended, as the pipeline reports them.
    @Published private(set) var run: TranscriptionPipelineState?
    @Published private(set) var isProvisioning = false
    /// What the panel will recognise (read from the player when the panel opens and when the media changes).
    @Published private(set) var source: TranscriptionSourceStatus = .none("")
    /// The stored result of this video made with the choices on the panel; nil when there is none.
    @Published private(set) var stored: StoredTranscriptInfo?
    /// A cancel was asked for and the run has not stopped yet.
    @Published private(set) var isCancelling = false
    /// 使用已有结果 is being carried out: a second press must not attach the file a second time.
    @Published private(set) var isAttachingStored = false
    private var cancelRequested = false
    /// The window asks for more room when something appears in it after it opened (the step list, a status).
    var needsRoom: (() -> Void)?
    private var job: PlaybackTranscriptionJob?
    private var pipeline: TranscriptionPipeline?
    private var provisioning: Task<Void, Never>?
    private let discovery: WhisperModelDiscovery
    private var inventory: WhisperModelInventory?
    private var modelRefresh: Task<Void, Never>?
    private var manuallyChosenModel: URL?
    private var applyingInventory = false
    private let defaults: (any TranscriptionStateDefaults)?
    private var remembers = false
    private var chosenLanguages: [Engine: String] = [:]

    /// `defaults` holds the remembered choices.
    init(snapshot: FlayerTranscriptionSnapshot? = nil, defaults: (any TranscriptionStateDefaults)? = nil,
         discovery: WhisperModelDiscovery = .shared) {
        self.defaults = snapshot == nil ? (defaults ?? UserDefaults.standard) : nil
        self.discovery = discovery
        guard let snapshot else {
            translates = self.defaults?.bool(forKey: Remembered.translates) ?? false
            targetLanguage = self.defaults?.string(forKey: Remembered.target) ?? self.defaults?.string(forKey: "flayer.translate.target") ?? "zh-Hans"
            mode = self.defaults?.string(forKey: Remembered.mode).flatMap(FlayerTranslationMode.init(rawValue:))
                ?? (defaults == nil ? FlayerPreferencesStore.shared.value.translationMode : .bilingual)
            quality = self.defaults?.string(forKey: Remembered.quality).flatMap(TranscriptionQuality.init(rawValue:)) ?? .balanced
            initialPrompt = TranscriptionPrompt.limited(self.defaults?.string(forKey: Remembered.prompt) ?? "")
            for engine in Engine.allCases {
                if let chosen = self.defaults?.string(forKey: Remembered.language(engine)),
                   !AppleSpeechTranscriber.requiresLanguage(chosen) { chosenLanguages[engine] = chosen }
            }
            language = defaultLanguage(for: engine)
            remembers = true
            return
        }
        engine = snapshot.usesAppleSpeech ? .apple : .whisper; models = snapshot.models; model = snapshot.model
        availableModels = snapshot.available.isEmpty ? snapshot.models.map(Self.snapshotModel) : snapshot.available
        if !snapshot.available.isEmpty { models = snapshot.available.map(\.url) }
        isRefreshingModels = snapshot.searchingModels
        if snapshot.usesAppleSpeech { language = snapshot.language ?? "" } else if let chosen = snapshot.language { language = chosen }
        if !AppleSpeechTranscriber.requiresLanguage(language) { chosenLanguages[engine] = language }
        quality = snapshot.quality; initialPrompt = snapshot.prompt
        source = snapshot.source ?? .ready(name: "Alpine Trail 4K.mkv", kind: .localFile)
        stored = snapshot.stored
        snapshotCanDownload = snapshot.canDownload
        isCancelling = snapshot.cancelling
        if let problem = snapshot.installationProblem {
            installationProblem = problem
            message = snapshot.message
        } else if snapshot.message == Self.damagedInstallationMessage {
            installationProblem = snapshot.message
            message = nil
        } else {
            message = snapshot.message
        }
        run = snapshot.run
        translates = snapshot.translates; targetLanguage = snapshot.targetLanguage; mode = snapshot.mode
        snapshotProgress = snapshot.progress
        snapshotRunning = snapshot.run.map { $0.outcome == nil } ?? false
    }

    deinit { modelRefresh?.cancel() }

    /// Snapshots only: a catalogue model entry stands in for a discovered one, and the download action is offered.
    private var snapshotCanDownload = false
    private static func snapshotModel(_ url: URL) -> WhisperAvailableModel {
        let entry = WhisperModelCatalog.entry(forFileName: url.lastPathComponent)
        return WhisperAvailableModel(url: url, bytes: entry?.bytes ?? 0, source: .flayer, entry: entry, vadURL: nil)
    }

    /// Snapshots only: a running job that has no task behind it.
    private var snapshotProgress: Double?
    private var snapshotRunning = false

    var modelFolder: URL { discovery.modelFolder }
    var supportsAutomaticLanguage: Bool { engine == .whisper }
    var automaticLanguageNote: String? {
        guard supportsAutomaticLanguage, AppleSpeechTranscriber.requiresLanguage(language) else { return nil }
        return FL("自动检测只听前 30 秒，知道语言时请直接选择")
    }

    private func defaultLanguage(for engine: Engine) -> String {
        chosenLanguages[engine] ?? (engine == .whisper ? "auto" : "")
    }
    var spokenLanguageProblem: String? {
        guard !supportsAutomaticLanguage, AppleSpeechTranscriber.requiresLanguage(language) else { return nil }
        return AITranscriberError.spokenLanguageRequired.errorDescription
    }

    /// The languages the picker offers. Apple speech cannot detect the language: no 自动检测, and while nothing is chosen the picker
    /// stands on an entry that says so.
    static func languageChoices(_ all: [(String, String)], supportsAutomatic: Bool, current: String) -> [(String, String)] {
        guard !supportsAutomatic else { return all }
        var items = all.filter { $0.0 != "auto" }
        if AppleSpeechTranscriber.requiresLanguage(current) { items.insert(("", FL("未选择")), at: 0) }
        return items
    }

    /// The target language equals the language the person said the video is in (only knowable when the spoken language is explicit):
    /// the back end's own sentence, so that the refusal is seen before the start and not after the run.
    var targetLanguageProblem: String? {
        guard translates, !AppleSpeechTranscriber.requiresLanguage(language) else { return nil }
        return TranscriptionPipelineLanguage.sameLanguageFailure(source: language, target: targetLanguage)
    }

    /// The same for the retry of a translation: the language that was detected by the run counts when none was chosen.
    var retryLanguageProblem: String? {
        guard translates else { return nil }
        let spoken = AppleSpeechTranscriber.requiresLanguage(language) ? run?.detectedLanguage : language
        guard let spoken, !AppleSpeechTranscriber.requiresLanguage(spoken) else { return nil }
        return TranscriptionPipelineLanguage.sameLanguageFailure(source: spoken, target: targetLanguage)
    }

    /// The damaged-installation wording when bundled `whisper-cli` or `ffmpeg` is missing.
    static var damagedInstallationMessage: String { FL("Flayer 的安装已损坏：缺少 whisper-cli 或 FFmpeg。请重新安装 Flayer。") }

    /// The active installation warning: only applies to the Whisper engine (Apple Speech does not need whisper-cli/FFmpeg).
    var effectiveInstallationProblem: String? { engine == .whisper ? installationProblem : nil }

    /// Why 开始 cannot be pressed for what the panel itself knows (installation, language rules); nil when nothing is in the way.
    var startBlockReason: String? { effectiveInstallationProblem ?? spokenLanguageProblem ?? targetLanguageProblem }

    /// What lets 开始 down, for the tooltip and the disabled state: the source (a live stream, an unsupported address), the language
    /// rules, the model search. nil when nothing is in the way.
    var startBlock: String? {
        switch source {
        case .refused(let reason), .failed(let reason): return reason
        case .none(let reason): return reason.isEmpty ? nil : reason
        // While the item is resolved there is nothing to recognise yet; once its name is known a run can start (the subtitle is
        // loaded after the video).
        case .loading(nil, _): return TranscriptionInputError.loading.errorDescription
        case .ready, .loading: break
        }
        if let reason = startBlockReason { return reason }
        if engine == .whisper, isRefreshingModels { return whisperModelsProblem }
        return nil
    }

    /// 开始 is offered as the primary action only while no stored result is on the panel (then 使用已有结果 is, and 重新识别 starts a run).
    /// While the item is still loading the stored result cannot be used, so 开始 stays.
    var showsStartButton: Bool { stored == nil || !source.isReady }

    /// Why a Whisper run cannot start yet: the folders are still being searched (hashing a large model takes a while), or no
    /// search has produced a list.
    var whisperModelsProblem: String? {
        if isRefreshingModels { return FL("正在查找 Whisper 模型，请稍后再试") }
        return inventory == nil ? FL("请先选择 Whisper 模型") : nil
    }

    @discardableResult
    func refreshModels() -> Task<Void, Never> {
        modelRefresh?.cancel()
        installationProblem = nil
        let explicit = manuallyChosenModel, discovery = self.discovery
        isRefreshingModels = true
        let task = Task { [weak self] in
            let current = try? await discovery.refresh(including: explicit)
            guard let self, !Task.isCancelled else { return }
            self.modelRefresh = nil
            self.isRefreshingModels = false
            guard let current else { return }
            self.inventory = current
            self.availableModels = current.models
            self.models = current.models.map(\.url)
            if let explicit, !self.models.contains(where: { $0.standardizedFileURL == explicit.standardizedFileURL }) {
                self.manuallyChosenModel = nil
            }
            let remembered = self.defaults?.string(forKey: Remembered.model).map { URL(fileURLWithPath: $0) }
            let preferred = self.model.flatMap { candidate in
                self.models.first { $0.standardizedFileURL == candidate.standardizedFileURL }
            } ?? remembered
            self.applyingInventory = true
            self.model = current.selected(remembered: preferred)?.url
            self.applyingInventory = false
            self.rememberModel()
        }
        modelRefresh = task
        return task
    }

    private func rememberModel() {
        if remembers { defaults?.set(model?.path, forKey: Remembered.model) }
    }

    func requestModelDownload(window: NSWindow?) {
        guard !isRunning, let requirement = inventory?.downloadRequirement() else { return }
        provision(requirement, window: window, isManual: true)
    }

    var downloadableWhisperAddOns: [WhisperModelEntry] {
        guard let inventory, !inventory.models.isEmpty else { return [] }
        return inventory.availableAddOns
    }

    func requestAddOnDownload(_ entry: WhisperModelEntry, window: NSWindow?) {
        guard !isRunning, let requirement = inventory?.downloadRequirement(forAddOn: entry, selected: model) else { return }
        provision(requirement, window: window)
    }

    var canDownloadModels: Bool { !isRunning && (inventory?.downloadRequirement() != nil || snapshotCanDownload) }

    /// The catalogue files the model search found on this Mac, by entry id, with their verification (the dialog lists them, not for download).
    var catalogueFilesOnDisk: [String: WhisperAvailableModel.Verification] {
        var files: [String: WhisperAvailableModel.Verification] = [:]
        for model in availableModels {
            guard let entry = model.entry ?? WhisperModelCatalog.entry(forFileName: model.url.lastPathComponent), entry.kind == .speech else { continue }
            if files[entry.id] != .verified { files[entry.id] = model.verification }
        }
        return files
    }

    private func provision(_ requirement: WhisperDownloadRequirement, window: NSWindow?, isManual: Bool = false,
                           onReady: ((URL, URL?) -> Void)? = nil) {
        isProvisioning = true
        message = nil
        let onDisk = catalogueFilesOnDisk
        provisioning = Task { @MainActor [weak self] in
            let outcome = await WhisperModelDownloadDialog.present(requirement, window: window, onDisk: onDisk, isManual: isManual)
            guard let self else { return }
            switch outcome {
            case .ready(let ready, let vad):
                self.applyingInventory = true
                self.model = ready
                self.applyingInventory = false
                await self.refreshModels().value
                self.isProvisioning = false
                self.provisioning = nil
                if !Task.isCancelled { onReady?(ready, vad) }
            case .cancelled:
                self.isProvisioning = false
                self.provisioning = nil
            case .failed(let error):
                self.isProvisioning = false
                self.provisioning = nil
                self.message = error.errorDescription
            }
        }
    }


    var isRunning: Bool { pipeline?.isRunning == true || isProvisioning || snapshotProgress != nil || snapshotRunning }

    /// The progress of the whole run (audio, then speech) for the plain progress bar of a run without translation.
    var progress: Double? {
        if let snapshotProgress { return snapshotProgress }
        guard pipeline?.isRunning == true, let run else { return nil }
        return Self.overall(run)
    }

    static func overall(_ state: TranscriptionPipelineState) -> Double? {
        // An extraction without a position yet (preparing, connecting, analysing) counts as 0, as it did before detail existed.
        if case .running(let fraction, _) = state.steps[.extractAudio] { return (fraction ?? 0) * TranscriptionPipelineState.extractionShare }
        if case .running(let value?, _) = state.steps[.transcribe] {
            return state.steps[.extractAudio] != nil ? TranscriptionPipelineState.extractionShare + value * (1 - TranscriptionPipelineState.extractionShare) : value
        }
        return 0
    }

    var canRetryTranslation: Bool { !isRunning && run?.translates == true && run?.transcriptFile != nil && run?.failedStep == .translate }
    var whisperSummary: WhisperRunSummary? { run?.whisperSummary }
    var audioProgressDetail: TranscriptionProgressDetail? { run?.audioProgressDetail }

    // MARK: Source and stored result

    func refreshSource(_ backend: any TranscriptionBackend) { source = .resolve(backend) }

    /// The generation of the item the panel shows; another one clears what belonged to the previous item.
    private var itemGeneration: UInt64?

    /// The player's item changed (another generation) or moved to another stage: the source is read again. A new item clears the stored
    /// result and the message and step list of an ended run; a run that is going stays tied to the item it started on.
    func itemChanged(_ backend: any TranscriptionBackend, generation: UInt64) {
        if let itemGeneration, itemGeneration != generation, !isRunning {
            stored = nil
            message = nil
            run = nil
        }
        itemGeneration = generation
        refreshSource(backend)
    }

    /// What a stored result of this video must have been made with: the choices on the panel, the way the job keys its result.
    func storedVariant(translation: FlayerTranslationEngine) -> TranscriptVariant? {
        let options = pipelineOptions(translation: translation)
        switch engine {
        case .apple:
            return AppleSpeechTranscriber.requiresLanguage(language) ? nil : TranscriptVariant(engine: .apple, model: nil, options: options)
        case .whisper:
            return model.map {
                TranscriptVariant(engine: .whisper, model: $0, options: options,
                                  vadEnabled: inventory?.vadResolver.resolve(for: $0) != nil)
            }
        }
    }

    private func pipelineOptions(translation: FlayerTranslationEngine) -> TranscriptionPipelineOptions {
        TranscriptionPipelineOptions(translates: translates, targetLanguage: targetLanguage, mode: mode, engine: translation,
                                     speechEngine: engine == .apple ? .apple : .whisper, spokenLanguage: language,
                                     quality: quality, promptDigest: TranscriptionPrompt.digest(initialPrompt))
    }

    var whisperSettingsLookupKey: [String] {
        guard engine == .whisper else { return [] }
        return [quality.rawValue, TranscriptionPrompt.digest(initialPrompt) ?? "",
                String(availableModels.first { $0.url == model }?.vadURL != nil)]
    }

    /// Looks for the stored result of the playing video made with the current choices. Nothing is looked up while a run is going
    /// (its own result is not stored yet) or when the source cannot be recognised.
    func refreshStored(_ backend: any TranscriptionBackend, translation: FlayerTranslationEngine) async {
        guard !isRunning else { return }
        guard let input = try? backend.transcriptionInput(), let variant = storedVariant(translation: translation) else { stored = nil; return }
        let entry = await backend.cachedTranscript(for: input, variant: variant)
        guard !Task.isCancelled, storedVariant(translation: translation) == variant else { return }
        guard let entry else { stored = nil; return }
        let facts = backend.storedTranscriptFacts(entry)
        stored = StoredTranscriptInfo(name: facts.name, date: entry.manifest.createdAt, lineCount: entry.manifest.lineCount,
                                      inUse: facts.inUse, entry: entry)
    }

    /// 使用已有结果: attaches the stored result to the playing video instead of recognising again.
    func useStored(_ backend: any TranscriptionBackend) async {
        guard !isRunning, !isAttachingStored, source.isReady, let info = stored, let entry = info.entry,
              let input = try? backend.transcriptionInput() else { return }
        isAttachingStored = true
        defer { isAttachingStored = false }
        do {
            let attached = try await backend.useCachedTranscript(entry, for: input)
            stored?.inUse = attached
            message = attached ? nil : FL("已有识别好的字幕，切换到 mpv 内核后显示。")
        } catch is CancellationError {
            return
        } catch {
            message = TranscriptionPipelineMessages.reason(error)
        }
    }

    /// 重新识别: a new run; its result replaces the stored one (the newest result of a video is the one that is reused).
    func redo(start: () -> Void) {
        start()
        if isRunning { stored = nil }
    }

    // MARK: Start

    func start(_ session: FlayerSession, translation: FlayerTranslationEngine, window: NSWindow?) {
        guard !isRunning else { return }
        if let startBlockReason { run = nil; message = startBlockReason; return }
        let input: TranscriptionInput
        do { input = try session.transcriptionInput() }
        catch { message = TranscriptionPipelineMessages.reason(error); return }
        switch engine {
        case .whisper:
            if let problem = whisperModelsProblem { message = problem; return }
            guard let inventory else { return }
            let selected = availableModels.first { $0.url == model }
            switch inventory.provisioning(selected: selected) {
            case .ready(let ready, let vad):
                begin(session, input: input, whisperModel: ready, vad: vad, translation: translation)
            case .download(let requirement):
                provision(requirement, window: window) { [weak self] ready, vad in
                    self?.begin(session, input: input, whisperModel: ready, vad: vad, translation: translation)
                }
            }
        case .apple:
            begin(session, input: input, whisperModel: nil, vad: nil, translation: translation)
        }
    }

    private func begin(_ session: FlayerSession, input: TranscriptionInput, whisperModel: URL?, vad: URL?, translation: FlayerTranslationEngine) {
        let speech: AITranscriber
        if let whisperModel {
            let entry = availableModels.first { $0.url == whisperModel }?.entry
            speech = WhisperCLITranscriber(modelURL: whisperModel, vad: vad == nil ? .disabled : .automatic,
                                           quality: quality, initialPrompt: initialPrompt,
                                           vadResolver: inventory?.vadResolver ?? .current, catalogueEntry: entry)
        } else {
            speech = AppleSpeechTranscriber()
        }
        guard speech.isAvailable else {
            if whisperModel != nil {
                // The program ships inside the application: when it cannot be found the installation is damaged.
                let toolsThere = BackendToolLocator.executable("whisper-cli") != nil && BackendToolLocator.executable("ffmpeg") != nil
                if toolsThere {
                    message = FL("请先选择 Whisper 模型")
                } else {
                    installationProblem = Self.damagedInstallationMessage
                    run = nil
                    message = nil
                }
            } else {
                message = FL("语音识别不可用，请在系统设置 › 隐私与安全性中允许 Flayer 使用语音识别")
            }
            return
        }
        let options = pipelineOptions(translation: translation)
        configureTranslation(session, engine: translation)
        let job = session.makeTranscriptionJob(for: input, speech: speech, engine: whisperModel == nil ? .apple : .whisper,
                                               model: whisperModel, options: options)
        observe(job.pipeline, session: session)
        self.job = job
        message = nil; run = nil
        job.start(options: options)
        needsRoom?()
    }

    /// Follows a pipeline: its state and message are the panel's, and a cancel that went through returns the panel to idle.
    private func observe(_ pipeline: TranscriptionPipeline, session: FlayerSession?) {
        self.pipeline = pipeline
        pipeline.onChange = { [weak self, weak pipeline, weak session] in
            guard let self, let pipeline else { return }
            let hadRun = self.run != nil
            if pipeline.state.transcriptLoaded, self.run?.transcriptLoaded != true {
                session?.ui.showOSD(FL("AI 字幕已生成并加载（\(pipeline.state.lineCount) 句）"), symbol: "waveform.badge.mic")
            }
            if self.cancelRequested, !pipeline.isRunning {
                // The cancel went through: the panel is idle again, with no step list and nothing left from the run.
                self.cancelRequested = false; self.isCancelling = false
                self.run = nil; self.message = nil; self.job = nil; self.pipeline = nil
                self.needsRoom?()
                return
            }
            self.run = pipeline.state; self.message = pipeline.message
            if !hadRun || pipeline.state.isFinished { self.needsRoom?() }
        }
    }

    /// Tests: follow a pipeline that was started without a player (its doubles stand in for the job).
    func adopt(_ pipeline: TranscriptionPipeline) {
        observe(pipeline, session: nil)
        message = nil; run = nil
    }

    /// 重试翻译: the translation step alone, on the transcript that was written.
    func retryTranslation(_ session: FlayerSession, translation: FlayerTranslationEngine) {
        guard let job, job.pipeline.canRetryTranslation else { return }
        let options = TranscriptionPipelineOptions(translates: true, targetLanguage: targetLanguage, mode: mode, engine: translation,
                                                   spokenLanguage: language)
        configureTranslation(session, engine: translation)
        job.retryTranslation(options: options)
    }

    /// The same preparation the translate sheet does before it starts a job with DeepLX (the address of 设置 › 字幕翻译).
    private func configureTranslation(_ session: FlayerSession, engine: FlayerTranslationEngine) {
        guard translates, engine == .deepLX else { return }
        let service = session.controller.translationService
        let address = UserDefaults.standard.string(forKey: "flayer.translate.deeplxEndpoint") ?? ""
        let endpoint = DeepLXConfiguration.validatedEndpoint(address)
        service.configuration.deepLXEndpoint = endpoint
        service.configuration.deepLXTokenAccount = endpoint.flatMap { DeepLXConfiguration.tokenAccount(for: $0) }
    }

    func cancel() {
        if let pipeline, pipeline.isRunning { cancelRequested = true; isCancelling = true; pipeline.cancel(); return }
        // Before the files came (the consent dialog is open): nothing to stop here; the dialog has its own cancel.
        provisioning?.cancel()
    }

}

/// What a snapshot puts into the transcription panel (model files, a running job, a message) instead of reading the disk.
struct FlayerTranscriptionSnapshot {
    var usesAppleSpeech = false
    var models: [URL] = []
    var model: URL?
    var progress: Double?
    var message: String?
    /// The translation after the transcription: the switch, its choices and the engine row's text.
    var translates = false
    var targetLanguage = "zh-Hans"
    var mode: FlayerTranslationMode = .bilingual
    var engine: FlayerTranslationEngine = .openAICompatible
    /// The step list of a run that is going or ended.
    var run: TranscriptionPipelineState?
    /// The models the folders search found (the picker lists them with where they were found and whether they are verified); when
    /// empty the file names in `models` stand in for them.
    var available: [WhisperAvailableModel] = []
    /// The folders are being searched right now.
    var searchingModels = false
    /// The download action is offered (true by default: once model discovery completes, the real app offers downloads whenever any catalogue model is not yet installed).
    var canDownload = true
    /// Whisper installation problem (missing bundled whisper-cli or FFmpeg).
    var installationProblem: String? = nil
    /// The spoken language; nil keeps the engine's default ("auto" for Whisper, none chosen for Apple speech).
    var language: String?
    /// What would be recognised and the stored result of it; nil: a local file, nothing stored.
    var source: TranscriptionSourceStatus?
    var stored: StoredTranscriptInfo?
    /// A cancel was asked for and the run has not stopped yet.
    var cancelling = false
    /// 识别质量, the prompt of 高级 and whether 高级 is open.
    var quality: TranscriptionQuality = .balanced
    var prompt = ""
    var advancedExpanded = false
    /// Fixture flag for `panel-transcription-running-settings-expanded`: shows the disabled settings sections under 本次识别.
    var runSettingsExpanded = false
}

struct FlayerTranscriptionPanel: View {
    let session: FlayerSession
    @ObservedObject private var state: TranscriptionState
    @AppStorage("flayer.translate.engine") private var storedEngine = "apple"
    /// 高级 open or closed, kept per user (closed by default).
    @AppStorage("transcription.advancedExpanded") private var storedAdvanced = false
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @StateObject private var runSettingsExpanded: FlayerLocal<Bool>
    @FocusState private var focusedBarButton: TranscriptionRunBarButton.Kind?
    private let snapshot: FlayerTranscriptionSnapshot?
    private var isSnapshot: Bool { snapshot != nil }
    private let languages: [(String, String)] = [("auto", FL("自动检测")), ("zh", FL("中文")), ("en", FL("英语")), ("ja", FL("日语")), ("ko", FL("韩语")),
                                                 ("fr", FL("法语")), ("de", FL("德语")), ("es", FL("西班牙语")), ("ru", FL("俄语"))]

    init(session: FlayerSession, snapshot: FlayerTranscriptionSnapshot? = nil) {
        self.session = session
        self.snapshot = snapshot
        _state = ObservedObject(wrappedValue: TranscriptionState(snapshot: snapshot))
        _runSettingsExpanded = StateObject(wrappedValue: FlayerLocal(snapshot?.runSettingsExpanded ?? false))
    }

    fileprivate init(session: FlayerSession, state: TranscriptionState) {
        self.session = session
        self.snapshot = nil
        _state = ObservedObject(wrappedValue: state)
        _runSettingsExpanded = StateObject(wrappedValue: FlayerLocal(false))
    }

    /// The state of the open panel window, so that opening it again refreshes it for the current item instead of a new state.
    @MainActor private static weak var openState: TranscriptionState?

    /// The transcription panel pins a capped run bar outside the scrolling form, so its window keeps `minSize` directly rather than
    /// letting SwiftUI's intrinsic sizing override the 480 x 460 minimum.
    static let windowSizingOptions: NSHostingSizingOptions? = []

    static func show(session: FlayerSession) {
        if FlayerUtilityWindows.window(id: "transcription") != nil, let open = openState {
            open.itemChanged(session, generation: session.controller.item.generation)
            FlayerUtilityWindows.window(id: "transcription")?.makeKeyAndOrderFront(nil)
            return
        }
        let state = TranscriptionState()
        openState = state
        FlayerUtilityWindows.present(id: "transcription", title: FL("AI 字幕识别"), size: FlayerMetrics.utilityTranscriptionSize.nsSize, minSize: FlayerMetrics.utilityTranscriptionMinimum.nsSize, sizingOptions: windowSizingOptions, parent: session.window, stage: session.ui.stage) {
            FlayerTranscriptionPanel(session: session, state: state)
        }
        // The step list and the status appear after the window is open: the window grows to show them, never shrinks.
        state.needsRoom = { [weak state] in
            guard let state else { return }
            FlayerUtilityWindows.growToFit(id: "transcription") { FlayerTranscriptionPanel(session: session, state: state) }
        }
    }

    /// The engine a translation after the transcription would use: the one last chosen for translation.
    private var translationEngine: FlayerTranslationEngine { snapshot?.engine ?? FlayerTranslationEngine(rawValue: storedEngine) ?? .apple }

    /// Why a translation could not start with the chosen engine (nothing entered in 设置 › 字幕翻译 yet); nil when nothing is missing.
    private var engineProblem: String? {
        switch translationEngine {
        case .openAICompatible: return OpenAICompatiblePreferences.summary() == nil ? FL("还没有填写接口地址和模型名，请先在设置中填写。") : nil
        case .deepLX:
            let address = UserDefaults.standard.string(forKey: "flayer.translate.deeplxEndpoint") ?? ""
            return DeepLXConfiguration.validatedEndpoint(address) == nil && !isSnapshot ? FL("请配置有效的 DeepLX HTTPS 地址；本机服务可使用 HTTP。") : nil
        case .apple: return nil
        }
    }

    /// The remote kinds list their stages (fetch the audio, recognise, translate); a run with the translation does too.
    private var remoteSource: Bool {
        state.source.kind.map(TranscriptionSourceStatus.isRemote) ?? false
    }

    /// The summary of a finished Whisper run (spec 3.3); nil while a run goes or when there is nothing to say.
    private var runSummary: (parts: [String], warning: Bool)? {
        state.run?.isFinished == true ? TranscriptionPanelText.summaryParts(state.whisperSummary) : nil
    }

    /// The status row under the form: the message, with the run summary appended for a run that does not show its steps.
    private var pageStatus: String? {
        guard !reportsInCard, let message = state.message else { return nil }
        return runSummary.map { message + "\n" + $0.parts.joined(separator: " · ") } ?? message
    }

    /// What the window does, naming the file once there is one. Only the recognition is promised to stay on this Mac: a
    /// translation may use a service.
    private var subtitle: String {
        switch state.source {
        case .ready(let name, _): return FL("听“\(verbatim: name)”里的对白，生成一份字幕。识别在这台 Mac 上完成。")
        default: return FL("听对白，生成一份字幕。识别在这台 Mac 上完成。")
        }
    }

    /// 高级 open or closed: the snapshot's fixed value, else the per-user stored one (opening and closing animate unless Reduce Motion).
    private var advancedExpanded: Binding<Bool> {
        if let snapshot { return .constant(snapshot.advancedExpanded) }
        return Binding(get: { storedAdvanced }, set: { value in
            withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion)) { storedAdvanced = value }
        })
    }

    /// The stage list shows for a run with the translation switched on and for any run on a remote source.
    private var showsSteps: Bool { state.run.map { $0.translates || remoteSource } ?? false }

    /// A run that shows its steps reports in the card of its steps; everything else in the status row under the form.
    private var reportsInCard: Bool { showsSteps && state.message != nil }

    private var languageItems: [(String, String)] {
        TranscriptionState.languageChoices(languages, supportsAutomatic: state.supportsAutomaticLanguage, current: state.language)
    }

    private var lookupKey: [String] {
        [state.engine.rawValue, state.model?.path ?? "", state.language, String(state.translates), state.targetLanguage, state.mode.rawValue,
         translationEngine.rawValue, String(state.isRunning), String(state.run?.isFinished ?? false), String(describing: state.source),
         session.model.tracks.filter { $0.id.kind == .subtitle }.map { "\($0.id.raw)" }.joined(separator: ","),
         String(session.controller.item.generation), String(describing: session.controller.item.stage)] + state.whisperSettingsLookupKey
    }

    private var runBarButtons: [TranscriptionRunBarButton] {
        let noModel = state.engine == .whisper && state.availableModels.isEmpty && !state.isRefreshingModels
        return TranscriptionRunBarModel.buttons(
            isRunning: state.isRunning, isCancelling: state.isCancelling, showsStartButton: state.showsStartButton,
            canRetryTranslation: state.canRetryTranslation, run: state.run, noModel: noModel,
            startBlock: state.startBlock, translates: state.translates, engineProblem: engineProblem,
            retryLanguageProblem: state.retryLanguageProblem
        )
    }

    private var runBarCaption: String? {
        TranscriptionRunBarModel.caption(
            isRunning: state.isRunning, startBlock: state.startBlock, translates: state.translates,
            engineProblem: engineProblem, installationProblem: state.effectiveInstallationProblem,
            sourceIsLoading: state.source.isLoading
        )
    }

    private var showsRunBar: Bool {
        TranscriptionRunBarModel.showsBar(
            showsStartButton: state.showsStartButton, isRunning: state.isRunning, run: state.run,
            pageStatus: pageStatus, installationProblem: state.effectiveInstallationProblem,
            canRetryTranslation: state.canRetryTranslation
        )
    }

    private var runSummaryRows: [TranscriptionRunSummaryRow] {
        TranscriptionRunSettingsSummary.rows(
            engine: state.engine, model: state.model, availableModels: state.availableModels,
            quality: state.quality, language: state.language, languageItems: languageItems,
            initialPrompt: state.initialPrompt, translates: state.translates, targetLanguage: state.targetLanguage,
            mode: state.mode, translationEngine: translationEngine, openAISummary: OpenAICompatiblePreferences.summary()
        )
    }

    var body: some View {
        UtilityPanelPage(title: FL("AI 字幕识别"), status: nil, inRoom: true, subtitle: subtitle) {
            if let info = state.stored, !state.isRunning {
                if state.source.isReady {
                    let storedDefault = TranscriptionRunBarModel.storedCardHasDefault(
                        stored: info, sourceIsReady: state.source.isReady,
                        isRunning: state.isRunning, canRetryTranslation: state.canRetryTranslation
                    )
                    TranscriptionStoredSection(info: info, isBusy: state.isAttachingStored,
                                               allowsDefaultAction: storedDefault,
                                               use: { Task { await state.useStored(session) } },
                                               redo: { state.redo { startRun() } })
                } else if state.source.isLoading {
                    // The stored result can be used only once the video is loaded: one caption in place of the card.
                    Section {
                        Text(FL("已有识别结果：正在载入，载入后可用")).settingsCaption().fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if state.isRunning {
                TranscriptionRunSettingsSummary(rows: runSummaryRows, expanded: runSettingsExpanded.value) {
                    withAnimation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion)) {
                        runSettingsExpanded.value.toggle()
                    }
                }
                if runSettingsExpanded.value {
                    engineSection
                        .disabled(true)
                    translateSection
                        .disabled(true)
                }
            } else {
                engineSection
                translateSection
            }
            Section(FL("当前媒体")) {
                sourceRows
            }
        } footer: {
            if showsRunBar {
                TranscriptionRunBar(
                    run: state.run, showsSteps: showsSteps, remoteSource: remoteSource, isRunning: state.isRunning,
                    progress: state.progress, reportsInCard: reportsInCard, message: state.message, runSummary: runSummary,
                    pageStatus: pageStatus, installationProblem: state.effectiveInstallationProblem,
                    caption: runBarCaption, buttons: runBarButtons, focusedButton: $focusedBarButton,
                    onAction: handleRunBarAction,
                    close: { FlayerUtilityWindows.close(id: "transcription") }
                )
            }
        }
        .animation(FlayerMotion.optional(FlayerMotion.standard, reduceMotion: reduceMotion), value: state.isRunning)
        .onAppear {
            guard !isSnapshot else { return }
            state.refreshModels()
            state.itemChanged(session, generation: session.controller.item.generation)
        }
        // The item (its generation and its stage), not the media's address: a panel that is open while a video loads follows it.
        .onChange(of: session.controller.item.snapshot) { _, item in
            if !isSnapshot { state.itemChanged(session, generation: item.generation) }
        }
        .onChange(of: state.isRunning) { _, running in
            if running {
                if !isSnapshot { runSettingsExpanded.value = false }
                if focusedBarButton == .start { focusedBarButton = .cancel }
            } else if focusedBarButton == .cancel || focusedBarButton == .cancelling {
                focusedBarButton = runBarButtons.first?.kind
            }
        }
        .onChange(of: state.run) { oldRun, newRun in
            guard !isSnapshot, FlayerUtilityWindows.window(id: "transcription")?.isVisible == true else { return }
            if let text = TranscriptionAnnouncements.combinedAnnouncement(old: oldRun, new: newRun, remote: remoteSource, message: state.message) {
                AccessibilityNotification.Announcement(text).post()
            }
        }
        .onChange(of: state.isCancelling) { wasCancelling, isCancelling in
            guard !isSnapshot, FlayerUtilityWindows.window(id: "transcription")?.isVisible == true else { return }
            if let text = TranscriptionAnnouncements.cancellingText(wasCancelling: wasCancelling, isCancelling: isCancelling) {
                AccessibilityNotification.Announcement(text).post()
            }
        }
        .task(id: lookupKey) { if !isSnapshot { await state.refreshStored(session, translation: translationEngine) } }
    }

    private var engineSection: some View {
        Section(FL("识别引擎")) {
            // The pop-ups decide together whether they sit on the row or stack (D5); the long engine name is never cut.
            FlayerArrangementGroup {
                SettingsPickerRow(title: FL("引擎"), selection: $state.engine,
                                  items: [(TranscriptionState.Engine.whisper, FL("Whisper.cpp（本机，支持 Metal 加速）")),
                                          (TranscriptionState.Engine.apple, FL("Apple 语音识别（本机）"))])
            }
            if state.engine == .whisper { modelPart } else {
                SettingsNote(text: FL("Apple 语音识别使用系统自带的识别功能，不需要下载模型。"))
            }
            if state.engine == .whisper { qualityPart }
            FlayerArrangementGroup {
                SettingsPickerRow(title: FL("语言"), selection: $state.language, items: languageItems)
            }
            if let note = state.automaticLanguageNote {
                HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.gap) {
                    Image(systemName: "info.circle.fill").foregroundStyle(FlayerPalette.info).accessibilityHidden(true)
                    Text(note).settingsCaption().fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
            if let problem = state.spokenLanguageProblem { TranscriptionWarningLine(text: problem) }
            // Quality and the prompt only change what Whisper does: Apple speech has neither.
            if state.engine == .whisper { advancedPart }
        }
    }

    private var translateSection: some View {
        TranscriptionTranslateSection(session: session, translates: $state.translates, target: $state.targetLanguage, mode: $state.mode,
                                      engine: translationEngine, problem: engineProblem,
                                      languageProblem: state.targetLanguageProblem ?? (state.canRetryTranslation ? state.retryLanguageProblem : nil))
    }

    private func handleRunBarAction(_ kind: TranscriptionRunBarButton.Kind) {
        switch kind {
        case .start: startRun()
        case .cancel: state.cancel()
        case .cancelling: break
        case .retryTranslation: state.retryTranslation(session, translation: translationEngine)
        }
    }

    // MARK: Source

    /// What will be recognised: its name and where it comes from, or why it cannot be (a live stream, an unsupported address).
    @ViewBuilder private var sourceRows: some View {
        switch state.source {
        case .ready(let name, let kind):
            UtilityValueRow(title: FL("文件")) { Text(verbatim: name).lineLimit(2).truncationMode(.middle).help(name) }
            UtilityValueRow(FL("来源"), value: TranscriptionSourceStatus.kindText(kind))
        case .none(let text):
            Text(text.isEmpty ? FL("未播放本地文件") : text).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
        case .refused(let reason), .failed(let reason):
            FlayerFormMessage(text: reason)
        case .loading(let name, let kind):
            if let name {
                UtilityValueRow(title: FL("文件")) { Text(verbatim: name).lineLimit(2).truncationMode(.middle).help(name) }
            }
            if let kind { UtilityValueRow(FL("来源"), value: TranscriptionSourceStatus.kindText(kind)) }
            LabeledContent(FL("状态")) {
                HStack(spacing: FlayerSpace.sm) {
                    ProgressView().controlSize(.small)
                    Text(FL("正在载入…")).foregroundStyle(FlayerPalette.textSecondary)
                }
            }
            .accessibilityElement(children: .combine)
        }
    }

    // MARK: Quality and 高级 (Whisper only)

    /// 识别质量: three segments and the note of the chosen level (the note changes without animation).
    @ViewBuilder private var qualityPart: some View {
        FlayerChoiceRow(label: TranscriptionQuality.title, selection: $state.quality,
                        items: TranscriptionQuality.allCases.map { FlayerSegmentItem(value: $0, title: $0.label) }, control: .system) {
            Text(TranscriptionQuality.title)
        }
        SettingsNote(text: TranscriptionPanelText.qualityNote(state.quality))
            .transaction { $0.animation = nil }
    }

    /// 高级: the prompt (names, titles, terms), at most `TranscriptionPrompt.maximumCharacters` characters with a counter.
    private var advancedPart: some View {
        DisclosureGroup(isExpanded: advancedExpanded) {
            VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                HStack(alignment: .firstTextBaseline) {
                    Text(FL("提示词"))
                    Spacer()
                    Text(verbatim: "\(state.initialPrompt.count) / \(TranscriptionPrompt.maximumCharacters)").settingsCaption().monospacedDigit()
                        .accessibilityHidden(true)
                }
                TextField("", text: $state.initialPrompt, prompt: Text(FL("例如：人名、作品名、专有名词")), axis: .vertical)
                    .lineLimit(2...4)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel(FL("提示词"))
                    .accessibilityValue(Text(verbatim: "\(state.initialPrompt) \(state.initialPrompt.count) / \(TranscriptionPrompt.maximumCharacters)"))
                Text(FL("写下人名、作品名等专有名词，帮助识别。不会写进字幕。")).settingsCaption()
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, FlayerSpace.xs)
        } label: {
            Text(FL("高级")).flayerDisabledLabel()
        }
    }

    // MARK: Model

    @ViewBuilder private var modelPart: some View {
        if state.availableModels.isEmpty {
            if state.isRefreshingModels {
                searching
            } else {
                noModel
            }
        } else {
            VStack(spacing: FlayerSpace.xxs) {
                ForEach(state.availableModels) { model in
                    TranscriptionModelRow(model: model, isSelected: state.model == model.url) { state.model = model.url }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(FL("模型"))
            if state.isRefreshingModels { searching }
            // Capsules, each as wide as its text; a row too narrow for them wraps (G2c).
            FlayerFlowLayout(spacing: FlayerSpace.sm) {
                SettingsButton(FL("下载模型…")) { download() }.disabled(!state.canDownloadModels)
                SettingsButton(FL("选择文件…")) { chooseModel() }
                SettingsButton(FL("刷新")) { state.refreshModels() }
            }
        }
    }

    /// The folders are being searched: a small spinner and the back end's own sentence.
    private var searching: some View {
        HStack(spacing: FlayerSpace.sm) {
            ProgressView().controlSize(.small)
            Text(FL("正在查找 Whisper 模型…")).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
        }
        .accessibilityElement(children: .combine)
    }

    /// No model anywhere on this Mac: one line saying so, the download as the primary action, a file chosen elsewhere as the other.
    private var noModel: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            Label { Text(FL("没有在这台 Mac 上找到 Whisper 模型。")).fixedSize(horizontal: false, vertical: true) }
                icon: { Image(systemName: "waveform.badge.magnifyingglass").accessibilityHidden(true) }
                .flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
            FlayerFlowLayout(spacing: FlayerSpace.sm) {
                SettingsButton(FL("下载模型…"), prominent: state.effectiveInstallationProblem == nil) { download() }.disabled(!state.canDownloadModels)
                SettingsButton(FL("选择文件…")) { chooseModel() }
            }
        }
    }

    private func download() { state.requestModelDownload(window: FlayerUtilityWindows.window(id: "transcription")) }

    // MARK: Actions

    private func startRun() {
        state.start(session, translation: translationEngine, window: FlayerUtilityWindows.window(id: "transcription"))
    }

    private func chooseModel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.data]
        panel.directoryURL = state.modelFolder
        if panel.runModal() == .OK, let url = panel.url { state.model = url }
    }
}

// MARK: - 弹弹play

@MainActor
final class DandanplayState: ObservableObject {
    @Published var appID = ""
    @Published var appSecret = ""
    @Published var configured = false
    @Published var busy = false
    @Published var candidates: [DandanplayMatchCandidate] = []
    /// The file a fingerprint match was made for; loading those candidates onto another file is
    /// refused. Name searches are not tied to a file (nil).
    var candidatesMedia: URL?
    @Published var selected: Int64?
    /// During a result replacement, keep the picker's value in its current set of tags.
    var pickerSelection: Int64? {
        get { selected.flatMap { id in candidates.contains { $0.episodeID == id } ? id : nil } }
        set { selected = newValue }
    }
    var searchIsPrimary: Bool { candidates.isEmpty }
    var pickerRows: [(id: Int64?, title: String)] {
        let episodes = candidates.map { (id: Optional($0.episodeID), title: $0.animeTitle + " · " + $0.episodeTitle) }
        return pickerSelection == nil ? [(nil, FL("请选择"))] + episodes : episodes
    }
    @Published var query = ""
    @Published var episode = ""
    @Published var message: String?
    let store = DandanplayKeychainStore()
    lazy var service = DandanplayService(credentials: store)

    init(snapshot: FlayerDandanplaySnapshot? = nil) {
        guard let snapshot else { return }
        configured = snapshot.configured; busy = snapshot.busy; candidates = snapshot.candidates; selected = snapshot.selected
        query = snapshot.query; episode = snapshot.episode; message = snapshot.message
    }

    func refresh() {
        guard !FlayerUITestEnvironment.requested else { configured = false; message = FL("GUI 验收使用隔离数据，尚未配置真实服务凭据"); return }
        Task { @MainActor in configured = ((try? await store.loadCredentials()) ?? nil) != nil }
    }

    func save() {
        guard !FlayerUITestEnvironment.requested else { message = FL("GUI 隔离验收不读取或写入真实服务凭据"); return }
        do {
            try store.save(DandanplayCredentials(appID: appID.trimmingCharacters(in: .whitespaces), appSecret: appSecret.trimmingCharacters(in: .whitespaces)))
            appID = ""; appSecret = ""
            message = FL("凭据已保存到钥匙串")
            refresh()
        } catch { message = FL("保存失败：\(error.localizedDescription)") }
    }

    func remove() {
        guard !FlayerUITestEnvironment.requested else { message = FL("GUI 隔离验收不读取或写入真实服务凭据"); return }
        do { try store.save(nil); message = FL("凭据已移除"); refresh() } catch { message = FL("移除失败：\(error.localizedDescription)") }
    }

    func match(_ session: FlayerSession) {
        guard let media = currentLocalMedia(session) else { message = FL("请先播放一个本地视频文件"); return }
        let playing = session.model.media?.sourceURL
        run {
            let result = try await self.service.match(file: media, duration: session.model.duration ?? 0)
            self.candidates = result.candidates
            self.candidatesMedia = playing
            self.selected = result.isMatched ? result.candidates.first?.episodeID : nil
            self.message = result.candidates.isEmpty ? FL("没有匹配结果，可以按作品名搜索") : (result.isMatched ? FL("已精确匹配") : FL("请从候选中选择剧集"))
        }
    }

    func search() {
        let name = query.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        run {
            let result = try await self.service.search(anime: name, episode: self.episode.isEmpty ? nil : self.episode)
            self.candidates = result.candidates
            self.candidatesMedia = nil
            self.selected = nil
            self.message = result.candidates.isEmpty ? FL("没有搜索结果") : FL("找到 \(result.candidates.count) 个剧集")
        }
    }

    func load(_ session: FlayerSession) {
        guard let id = selected, let candidate = candidates.first(where: { $0.episodeID == id }),
              let media = session.model.media?.sourceURL else { return }
        guard candidatesMedia == nil || media == candidatesMedia else {
            message = FL("播放的文件已经变了，请为当前文件重新匹配或搜索")
            return
        }
        let load = session.beginDanmakuLoad()
        run {
            let result = try await self.service.comments(episodeID: id, shift: candidate.shift)
            // The download can outlast the episode: comments only attach to the file they were requested for.
            guard session.applyDanmaku(result.items, title: candidate.animeTitle + " " + candidate.episodeTitle, for: media, load: load) else {
                self.message = FL("播放的文件已经变了，没有加载这批弹幕")
                return
            }
            session.controller.commandRuntime?.videoService?.pictureEffects.noteDandanplayMatch(type: candidate.type, media: media)
            self.message = FL("已加载 \(result.items.count) 条弹幕") + (result.rejectedCount > 0 ? FL("（过滤 \(result.rejectedCount) 条）") : "")
        }
    }

    private func run(_ body: @escaping @MainActor () async throws -> Void) {
        guard !FlayerUITestEnvironment.requested else { message = FL("GUI 隔离验收尚未配置真实服务凭据"); return }
        busy = true; message = nil
        Task { @MainActor in
            defer { busy = false }
            do { try await body() } catch { message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
        }
    }
}

/// What a snapshot puts into the dandanplay panel (saved credentials, candidates, a message) instead of reading the keychain.
struct FlayerDandanplaySnapshot {
    var configured = false
    var busy = false
    var candidates: [DandanplayMatchCandidate] = []
    var selected: Int64?
    var query = ""
    var episode = ""
    var message: String?
}

struct FlayerDandanplayPanel: View {
    let session: FlayerSession
    @StateObject private var state: DandanplayState
    private let isSnapshot: Bool
    @Environment(\.flayerTextScale) private var textScale

    init(session: FlayerSession, snapshot: FlayerDandanplaySnapshot? = nil) {
        self.session = session
        _state = StateObject(wrappedValue: DandanplayState(snapshot: snapshot))
        isSnapshot = snapshot != nil
    }

    static let windowSizingOptions: NSHostingSizingOptions? = nil

    static func show(session: FlayerSession) {
        FlayerUtilityWindows.present(id: "dandanplay", title: FL("弹弹play 弹幕"), size: FlayerMetrics.utilityDandanplaySize.nsSize, minSize: FlayerMetrics.utilityDandanplayMinimum.nsSize, sizingOptions: windowSizingOptions, parent: session.window, stage: session.ui.stage) {
            FlayerDandanplayPanel(session: session)
        }
    }

    var body: some View {
        let column = PanelFieldRow.column(for: ["AppId", "AppSecret", FL("作品名"), FL("集数")], textScale: textScale)
        UtilityPanelPage(title: FL("弹弹play 弹幕"), isBusy: state.busy, status: state.message, inRoom: true) {
            Section(FL("开放平台凭据")) {
                if state.configured {
                    FlayerSettingsActionRow(title: "AppId / AppSecret") {
                        HStack(spacing: FlayerSpace.md) {
                            PanelDoneLabel(title: FL("已保存"))
                            SettingsButton(FL("移除")) { state.remove() }
                        }
                    }
                } else {
                    PanelFieldRow(label: "AppId", column: column, placeholder: FL("开放平台 AppId"), text: $state.appID)
                    PanelFieldRow(label: "AppSecret", column: column, placeholder: FL("开放平台 AppSecret"), text: $state.appSecret, isSecure: true)
                    HStack {
                        Spacer()
                        SettingsButton(FL("保存到钥匙串"), prominent: true) { state.save() }.disabled(state.appID.isEmpty || state.appSecret.isEmpty)
                    }
                }
            }
            Section(FL("匹配剧集")) {
                UtilityValueRow(FL("当前文件"), value: currentLocalMedia(session)?.lastPathComponent ?? FL("未播放本地文件"))
                HStack {
                    Spacer()
                    SettingsButton(FL("按文件指纹自动匹配")) { state.match(session) }.disabled(!state.configured || state.busy)
                }
                PanelFieldRow(label: FL("作品名"), column: column, placeholder: FL("作品名，例如 葬送的芙莉莲"), text: $state.query)
                PanelFieldRow(label: FL("集数"), column: column, placeholder: FL("集数"), text: $state.episode, fieldWidth: FlayerMetrics.utilityShortFieldWidth,
                                trailing: AnyView(SettingsButton(FL("搜索"), prominent: state.searchIsPrimary) { state.search() }
                                    .disabled(!state.configured || state.busy || state.query.isEmpty)))
            }
            if !state.candidates.isEmpty {
                Section(FL("候选剧集")) {
                    Picker(FL("剧集"), selection: $state.pickerSelection) {
                        ForEach(state.pickerRows, id: \.id) { row in
                            Text(verbatim: row.title).tag(row.id)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                    HStack {
                        Spacer()
                        SettingsButton(FL("加载弹幕"), prominent: true, isDefault: true) { state.load(session) }.disabled(state.pickerSelection == nil || state.busy)
                    }
                }
            }
            if let current = session.ui.vodDanmaku {
                Section(FL("已加载")) {
                    UtilityValueRow(current.title, value: FL("\(current.items.count) 条"))
                    HStack {
                        Spacer()
                        SettingsButton(FL("卸载弹幕")) { session.ui.vodDanmaku = nil }
                    }
                }
            }
        }
        .onAppear { if !isSnapshot { state.refresh() } }
    }
}

/// "Saved" and "signed in": the words in the colour made for text, the symbol in the status colour.
private struct PanelDoneLabel: View {
    let title: String

    var body: some View {
        Label {
            Text(title).foregroundStyle(FlayerPalette.successText)
        } icon: {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(FlayerPalette.success)
        }
    }
}

private extension CGSize {
    var nsSize: NSSize { NSSize(width: width, height: height) }
}
