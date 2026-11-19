import Foundation
import Combine
import CoreGraphics

/// Thread-safe snapshot box shared with JS runtimes (they live on worker queues).
final class ScriptSnapshotBox: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot = ScriptPlayerSnapshot()

    func update(_ value: ScriptPlayerSnapshot) {
        lock.lock()
        snapshot = value
        lock.unlock()
    }

    func read() -> ScriptPlayerSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return snapshot
    }
}

/// Classic-style scripting extension host built on JavaScriptCore.
///
/// Discovers extensions in the bundled Extension/ folder and the user extension
/// folder (Application Support/Flayer/Extension), loads .js scripts with
/// the full Host* API surface, dispatches lifecycle events, and exposes the
/// media URL list / play parse / subtitle search / subtitle translate extension
/// points to the player. Original classic .as (AngelScript) plugins are listed
/// as unsupported with a conversion hint - see Extension/REPORT.md.
@MainActor
public final class ScriptExtensionHost: ObservableObject {
    // MARK: Published state

    @Published public private(set) var extensions: [ScriptExtensionInfo] = []
    @Published public private(set) var console: [ExtensionConsoleEntry] = []
    @Published public private(set) var lastError: String?
    @Published public private(set) var isBusy: Bool = false
    @Published public var isEnabled: Bool = true
    @Published public var showConsole: Bool = false

    // MARK: Configuration

    public private(set) var sandbox = ScriptSandbox()
    public let extensionRoot: URL
    public let dataRoot: URL
    private weak var app: AppState?
    private var settings = ExtensionSettings()
    private var workers: [String: ScriptWorker] = [:]
    private let snapshotBox = ScriptSnapshotBox()
    private var timer: Timer?
    private let maxConsoleEntries = 500

    // MARK: Init

    public init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Flayer", isDirectory: true)
        self.extensionRoot = base.appendingPathComponent("Extension", isDirectory: true)
        self.dataRoot = base.appendingPathComponent("ExtensionData", isDirectory: true)
        try? FileManager.default.createDirectory(at: extensionRoot, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)
    }

    // MARK: Bootstrap

    /// Called by AppState on launch. Discovers, loads and initializes extensions.
    public func bootstrap(app: AppState) {
        self.app = app
        self.settings = app.settings.settings.extensions
        configure(extensions: settings)
        reload()
        startTimer()
        appendConsole(level: .info,
                      message: "Extension host ready (" + String(extensions.filter { $0.status == .loaded }.count) + " loaded)",
                      extensionID: "host",
                      name: "Extension Host")
    }

    /// Applies ExtensionSettings (enabled / disabled scripts / sandbox flags).
    public func configure(extensions newSettings: ExtensionSettings) {
        settings = newSettings
        sandbox = ScriptSandbox(allowNetwork: newSettings.allowNetwork,
                                allowFileSystem: newSettings.allowFileSystem)
        isEnabled = newSettings.enabled
        if !newSettings.enabled {
            unloadAll()
        }
    }

    public func shutdown() {
        timer?.invalidate()
        timer = nil
        unloadAll()
    }

    // MARK: Discovery / loading

    public func reload() {
        unloadAll()
        isBusy = true
        defer { isBusy = false }
        lastError = nil
        let discovered = discoverScripts()
        var infos = discovered
        if !isEnabled {
            for index in infos.indices where infos[index].status != .unsupported {
                infos[index].status = .disabled
            }
            extensions = infos
            return
        }
        for index in infos.indices where settings.disabledScripts.contains(infos[index].id) {
            if infos[index].status != .unsupported { infos[index].status = .disabled }
        }
        extensions = infos
        for info in infos where info.format == .javaScript && info.status != .disabled {
            if let worker = loadWorker(for: info) {
                workers[worker.info.id] = worker
                updateInfo(id: info.id) { updated in
                    updated.status = .loaded
                }
            }
        }
        appendConsole(level: .info,
                      message: "Loaded " + String(workers.count) + " of " + String(infos.count) + " extension script(s)",
                      extensionID: "host",
                      name: "Extension Host")
    }

    public func unloadAll() {
        for worker in workers.values {
            worker.unload()
        }
        workers.removeAll()
        for index in extensions.indices where extensions[index].status == .loaded {
            extensions[index].status = .discovered
        }
    }

    public func availableExtensions(ofType type: ScriptExtensionType) -> [ScriptExtensionInfo] {
        extensions.filter { $0.type == type }
    }

    /// Enables or disables one extension and persists the choice.
    public func setEnabled(_ enabled: Bool, for id: String) {
        guard let index = extensions.firstIndex(where: { $0.id == id }) else { return }
        if enabled {
            settings.disabledScripts.removeAll { $0 == id }
            if extensions[index].format == .javaScript {
                if let worker = loadWorker(for: extensions[index]) {
                    workers[worker.info.id] = worker
                    extensions[index].status = .loaded
                } else {
                    extensions[index].status = .failed
                }
            }
        } else {
            if !settings.disabledScripts.contains(id) { settings.disabledScripts.append(id) }
            workers[id]?.unload()
            workers.removeValue(forKey: id)
            extensions[index].status = .disabled
        }
        persistExtensionSettings()
    }

    // MARK: Events

    /// Dispatches a lifecycle event to every loaded script. Called by AppState.
    public func dispatch(event: String, args: [String]) {
        guard isEnabled, !workers.isEmpty else { return }
        refreshSnapshot()
        let normalized = ScriptEvent(eventName: event)?.rawValue ?? event
        for worker in workers.values where worker.hasFunction(normalized) {
            worker.async {
                worker.dispatchEvent(normalized, arguments: args)
            }
        }
    }

    /// Dispatches an event synchronously to one extension (testing/debug).
    public func dispatch(event: String, args: [String], to id: String) {
        guard let worker = workers[id] else { return }
        _ = worker.dispatchEvent(event, arguments: args)
    }

    private func startTimer() {
        timer?.invalidate()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.timerTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func timerTick() {
        guard isEnabled, !workers.isEmpty else { return }
        refreshSnapshot()
        for worker in workers.values where worker.hasFunction(ScriptEvent.onTimer.rawValue) {
            worker.async {
                worker.dispatchEvent(ScriptEvent.onTimer.rawValue, arguments: [])
            }
        }
    }

    // MARK: Extension APIs (media extensions)

    /// Resolves a playable URL through the Media/PlayParse extensions.
    public func playParse(path: String) async -> PlayItemResult? {
        for info in extensions where info.type == .playParse && info.status == .loaded {
            guard let worker = workers[info.id] else { continue }
            let handled = await runOnWorker(worker) { $0.playItemCheck(path: path) }
            if !handled { continue }
            if let result = await runOnWorker(worker, { $0.playItemParse(path: path) }) {
                return result
            }
        }
        return nil
    }

    /// Expands a playlist/URL through a Media/PlayParse PlaylistParse hook.
    public func playlistParse(path: String) async -> [MediaSource] {
        for info in extensions where info.type == .playParse && info.status == .loaded {
            guard let worker = workers[info.id] else { continue }
            if let sources = await runOnWorker(worker, { $0.playlistParse(path: path) }), !sources.isEmpty {
                return sources
            }
        }
        return []
    }

    /// Returns the broadcast/URL list categories of a Media/UrlList extension.
    public func urlCategories(extensionID: String) async -> [[String: String]] {
        guard let worker = workers[extensionID] else { return [] }
        return await runOnWorker(worker) { $0.urlCategories() ?? [] }
    }

    /// Returns the URL list entries for a category/page.
    public func urlList(extensionID: String,
                        category: String,
                        extra: String = "",
                        pathToken: String = "",
                        query: String = "",
                        pageToken: String = "") async -> [[String: String]] {
        guard let worker = workers[extensionID] else { return [] }
        return await runOnWorker(worker) {
            $0.urlList(category: category, extra: extra, pathToken: pathToken, query: query, pageToken: pageToken) ?? []
        }
    }

    /// Broadcast list injection script for the (future) WebView2-like browser.
    public func broadcastListScript() -> String? {
        for info in extensions where info.status == .loaded {
            guard let url = info.broadcastListURL ?? info.webAccountURL, !url.isEmpty,
                  let worker = workers[info.id] else { continue }
            if let script = worker.broadcastListScript(), !script.isEmpty { return script }
        }
        return nil
    }

    // MARK: Extension APIs (subtitle extensions)

    /// Translates one subtitle line using the loaded translate extensions.
    public func translate(text: String, from sourceLanguage: String, to targetLanguage: String) async -> String? {
        for info in extensions where info.type == .subtitleTranslate && info.status == .loaded {
            guard let worker = workers[info.id] else { continue }
            if let result = await runOnWorker(worker, { $0.translate(text: text, from: sourceLanguage, to: targetLanguage) }),
               !result.isEmpty {
                return result
            }
        }
        return nil
    }

    public func translateLanguages() async -> (sources: [String], targets: [String]) {
        var sources: [String] = []
        var targets: [String] = []
        for info in extensions where info.type == .subtitleTranslate && info.status == .loaded {
            guard let worker = workers[info.id] else { continue }
            if sources.isEmpty { sources = await runOnWorker(worker) { $0.sourceLanguages() } }
            if targets.isEmpty { targets = await runOnWorker(worker) { $0.targetLanguages() } }
            if !sources.isEmpty && !targets.isEmpty { break }
        }
        return (sources, targets)
    }

    /// Searches online subtitles through all loaded SubtitleSearch extensions.
    public func searchSubtitles(fileName: String, metadata: [String: String] = [:]) async -> [ScriptSubtitleCandidate] {
        var results: [ScriptSubtitleCandidate] = []
        for info in extensions where info.type == .subtitleSearch && info.status == .loaded {
            guard let worker = workers[info.id] else { continue }
            let candidates = await runOnWorker(worker) { $0.subtitleSearch(fileName: fileName, metadata: metadata) }
            var tagged = candidates
            for index in tagged.indices {
                tagged[index].extra["extension"] = info.id
                tagged[index].extra["extensionName"] = info.name
            }
            results.append(contentsOf: tagged)
        }
        return results
    }

    /// Downloads a subtitle by id from a specific search extension.
    public func downloadSubtitle(extensionID: String, id: String) async -> String? {
        guard let worker = workers[extensionID] else { return nil }
        return await runOnWorker(worker) { $0.subtitleDownload(id: id) }
    }

    public func subtitleLanguages() async -> [String] {
        for info in extensions where info.type == .subtitleSearch && info.status == .loaded {
            guard let worker = workers[info.id] else { continue }
            let languages = await runOnWorker(worker) { $0.subtitleLanguages() }
            if !languages.isEmpty { return languages }
        }
        return []
    }

    // MARK: Console

    public var consoleText: String {
        console.reversed().map { entry in
            let timestamp = Self.timeFormatter.string(from: entry.date)
            return "[" + timestamp + "] [" + entry.level.rawValue + "] [" + entry.extensionName + "] " + entry.message
        }.joined(separator: "\n")
    }

    public func clearConsole() {
        console.removeAll()
    }

    private func appendConsole(level: ExtensionConsoleLevel,
                               message: String,
                               extensionID: String,
                               name: String) {
        let entry = ExtensionConsoleEntry(extensionID: extensionID,
                                          extensionName: name,
                                          level: level,
                                          message: message)
        console.insert(entry, at: 0)
        if console.count > maxConsoleEntries {
            console.removeLast(console.count - maxConsoleEntries)
        }
        switch level {
        case .error:
            Log.extensions.error("\(message, privacy: .public)")
        case .warning:
            Log.extensions.warning("\(message, privacy: .public)")
        case .print, .info:
            Log.extensions.debug("\(message, privacy: .public)")
        }
    }

    // MARK: Player integration

    private func refreshSnapshot() {
        guard let app else { return }
        let playback = app.playback
        var snapshot = ScriptPlayerSnapshot()
        snapshot.position = playback.currentTime
        snapshot.duration = playback.duration
        snapshot.volume = Double(playback.volume)
        snapshot.muted = playback.muted
        snapshot.title = app.currentSourceTitle
        snapshot.videoWidth = Int(playback.videoNaturalSize.width)
        snapshot.videoHeight = Int(playback.videoNaturalSize.height)
        switch playback.state {
        case .playing:
            snapshot.isPlaying = true
            snapshot.state = "playing"
        case .paused:
            snapshot.isPaused = true
            snapshot.state = "paused"
        case .loading:
            snapshot.state = "loading"
        case .ended:
            snapshot.state = "ended"
        case .failed:
            snapshot.state = "failed"
        case .idle:
            snapshot.state = "stopped"
        }
        if let source = playback.currentSource {
            snapshot.fileName = source.url.lastPathComponent
            snapshot.sourceURL = source.url.absoluteString
        }
        snapshotBox.update(snapshot)
    }

    private func perform(_ action: ScriptPlayerAction) {
        guard let app else { return }
        switch action {
        case .play:
            app.playback.play()
        case .pause:
            app.playback.pause()
        case .togglePlay:
            app.playback.togglePlay()
        case .stop:
            app.stop()
        case .seek(let seconds):
            app.seek(to: seconds)
        case .command(let raw):
            handleCommand(raw)
        case .setSubtitle(let path):
            app.subtitles.load(url: URL(fileURLWithPath: (path as NSString).expandingTildeInPath))
        case .notify(let text, _):
            app.osd(text)
        }
    }

    private func handleCommand(_ raw: String) {
        guard let app else { return }
        if raw.hasPrefix("volume="), let value = Double(raw.dropFirst("volume=".count)) {
            app.playback.volume = Float(max(0, min(1, value)))
            return
        }
        if let command = CommandID(rawValue: raw) {
            app.handle(command)
            return
        }
        if let command = CommandID.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(raw) == .orderedSame }) {
            app.handle(command)
            return
        }
        Log.extensions.info("Extension command not mapped: \(raw, privacy: .public)")
    }

    // MARK: Worker helpers

    private func loadWorker(for info: ScriptExtensionInfo) -> ScriptWorker? {
        let worker = ScriptWorker(info: info,
                                  extensionRoot: extensionRoot,
                                  configFolder: dataRoot,
                                  scriptFolder: info.scriptURL.deletingLastPathComponent(),
                                  sandbox: sandbox)
        let snapshotBox = self.snapshotBox
        worker.consoleHandler = { [weak self] level, message in
            Task { @MainActor in
                self?.appendConsole(level: level, message: message, extensionID: info.id, name: info.name)
            }
        }
        worker.snapshotProvider = { snapshotBox.read() }
        worker.actionHandler = { [weak self] action in
            Task { @MainActor in self?.perform(action) }
        }
        do {
            try worker.load()
        } catch {
            lastError = error.localizedDescription
            updateInfo(id: info.id) { failed in
                failed.status = .failed
                failed.error = error.localizedDescription
            }
            appendConsole(level: .error, message: error.localizedDescription, extensionID: info.id, name: info.name)
            return nil
        }
        if let title = worker.callString("GetTitle") {
            let resolved = ClassicText.resolve(title)
            if !resolved.isEmpty {
                updateInfo(id: info.id) { $0.name = resolved }
            }
        }
        if let version = worker.callString("GetVersion") { updateInfo(id: info.id) { $0.version = version } }
        if let description = worker.callString("GetDesc") {
            let resolved = ClassicText.stripHTMLTags(ClassicText.resolve(description))
            updateInfo(id: info.id) { $0.description = resolved }
        }
        if let accountURL = worker.webAccountURL(), !accountURL.isEmpty {
            worker.accountURL = accountURL
            updateInfo(id: info.id) { $0.webAccountURL = accountURL }
        }
        if let accountDomain = worker.webAccountDomain(), !accountDomain.isEmpty {
            worker.accountDomain = accountDomain
            updateInfo(id: info.id) { $0.webAccountDomain = accountDomain }
        }
        if let broadcast = worker.broadcastListURL(), !broadcast.isEmpty {
            worker.broadcastScriptURL = broadcast
            updateInfo(id: info.id) { $0.broadcastListURL = broadcast }
        }
        if worker.hasLogin() { updateInfo(id: info.id) { $0.requiresLogin = true } }
        let languages = worker.sourceLanguages()
        if !languages.isEmpty { updateInfo(id: info.id) { $0.languages = languages } }
        updateInfo(id: info.id) { $0.loadedAt = Date() }
        return worker
    }

    /// Runs a synchronous worker call on a background thread so the main actor is
    /// never blocked by extension network/file work.
    private func runOnWorker<T>(_ worker: ScriptWorker, _ body: @escaping (ScriptWorker) -> T) async -> T {
        await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = worker.onQueue { body(worker) }
                continuation.resume(returning: result)
            }
        }
    }

    private func updateInfo(id: String, _ mutate: (inout ScriptExtensionInfo) -> Void) {
        guard let index = extensions.firstIndex(where: { $0.id == id }) else { return }
        mutate(&extensions[index])
    }

    // MARK: Discovery

    private static func bundledExtensionRoot() -> URL? {
        if let url = FlayerResources.bundle.url(forResource: "Resources/Extension", withExtension: nil) { return url }
        if let url = FlayerResources.bundle.url(forResource: "Extension", withExtension: nil) { return url }
        if let resourceURL = FlayerResources.bundle.resourceURL?.appendingPathComponent("Extension"),
           FileManager.default.fileExists(atPath: resourceURL.path) {
            return resourceURL
        }
        return nil
    }

    private func discoverScripts() -> [ScriptExtensionInfo] {
        var results: [ScriptExtensionInfo] = []
        var roots: [(root: URL, prefix: String)] = []
        if let bundled = ScriptExtensionHost.bundledExtensionRoot() {
            roots.append((bundled, "bundled"))
        }
        roots.append((extensionRoot, "user"))
        for entry in roots {
            guard let enumerator = FileManager.default.enumerator(at: entry.root,
                                                                  includingPropertiesForKeys: [.isRegularFileKey],
                                                                  options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let url as URL in enumerator {
                let fileExtension = url.pathExtension.lowercased()
                guard fileExtension == "js" || fileExtension == "as" else { continue }
                let relative = relativePath(of: url, in: entry.root)
                let format: ScriptFileFormat = fileExtension == "js" ? .javaScript : .angelScript
                if format == .angelScript {
                    let ported = url.deletingPathExtension().appendingPathExtension("js")
                    if FileManager.default.fileExists(atPath: ported.path) { continue }
                }
                let type = ScriptExtensionType(relativePath: relative)
                var info = ScriptExtensionInfo(id: entry.prefix + "/" + relative,
                                               scriptURL: url,
                                               type: type,
                                               format: format)
                if format == .angelScript {
                    info.status = .unsupported
                    info.error = "AngelScript (.as) plugins require the classic Windows script engine. Port the script to .js using the same Host* API to run it here."
                }
                results.append(info)
            }
        }
        return results.sorted { lhs, rhs in
            if lhs.type.rawValue != rhs.type.rawValue { return lhs.type.rawValue < rhs.type.rawValue }
            return lhs.id < rhs.id
        }
    }

    private func relativePath(of url: URL, in root: URL) -> String {
        let rootPath = root.standardizedFileURL.path
        let urlPath = url.standardizedFileURL.path
        guard urlPath.hasPrefix(rootPath) else { return url.lastPathComponent }
        var relative = String(urlPath.dropFirst(rootPath.count))
        if relative.hasPrefix("/") { relative.removeFirst() }
        return relative
    }

    private func persistExtensionSettings() {
        guard let app else { return }
        app.settings.settings.extensions = settings
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
}
