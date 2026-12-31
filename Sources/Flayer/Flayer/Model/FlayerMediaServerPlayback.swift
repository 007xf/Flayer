import Foundation

/// The Jellyfin/Emby item the session is playing or preparing.
struct FlayerMediaServerState {
    struct Request {
        let item: MediaServerItemRef
        let client: MediaServerClient
        /// nil until a plan exists.
        var streamURL: URL?
        /// The error this request reported before a plan existed; 重试 belongs to it only while
        /// the home page still shows that error.
        var failure: FlayerError?
    }
    var active: FlayerMediaServerStream?
    var last: Request?
    /// The most recently registered stream. 重试 of its URL fetches a fresh plan, also after a
    /// later request for another item failed or is still being prepared.
    var lastStream: Request?
    var pending: Task<Void, Never>?
    /// Subtitle folders of requests still downloading; quitting removes them, as their tasks may not run again.
    var preparingFolders: Set<URL> = []
}

/// One registered media-server stream: its plan, private subtitle folder and progress reporter.
@MainActor
final class FlayerMediaServerStream {
    let item: MediaServerItemRef
    let client: MediaServerClient
    let plan: MediaServerPlaybackPlan
    private let subtitleDirectory: URL?
    private(set) var reporter: MediaServerPlaybackReporter?
    /// Set while the server should hear about playback (progress sync on).
    private var reportInterval: TimeInterval?
    /// While the open runs, media changes belong to the open itself.
    var isOpening = true

    init(item: MediaServerItemRef, client: MediaServerClient, plan: MediaServerPlaybackPlan, subtitleDirectory: URL?) {
        self.item = item; self.client = client; self.plan = plan; self.subtitleDirectory = subtitleDirectory
    }

    func startReporting(model: FlayerPlayerModel, interval: TimeInterval = 10) {
        reportInterval = interval
        resumeReporting(model: model)
    }

    /// Playing again after the end (a seek back, 单曲循环): a new start report and progress.
    func resumeReporting(model: FlayerPlayerModel) {
        guard reporter == nil, let reportInterval else { return }
        let reporter = MediaServerPlaybackReporter(client: client, plan: plan, interval: reportInterval)
        self.reporter = reporter
        reporter.start(model: model)
    }

    /// The end of the file: the server hears stopped at the final position. The stream stays
    /// registered, so it can still play again.
    func suspendReporting(model: FlayerPlayerModel) {
        reporter?.stop(sampling: model); reporter = nil
    }

    /// Returns the stopped report, if one is sent.
    @discardableResult
    func finish(model: FlayerPlayerModel? = nil) -> Task<Void, Never>? {
        let stopped = reporter?.stop(sampling: model)
        reporter = nil; reportInterval = nil
        if let subtitleDirectory { try? FileManager.default.removeItem(at: subtitleDirectory) }
        return stopped
    }
}

/// Tells the server where playback is, so its 继续观看 list and played state stay
/// current: start, progress every `interval` seconds and on pause or seek, stopped
/// at the last position seen. Failures are ignored; reporting is best effort.
@MainActor
final class MediaServerPlaybackReporter {
    private let client: MediaServerClient
    private let plan: MediaServerPlaybackPlan
    private let interval: TimeInterval
    private var task: Task<Void, Never>?
    private(set) var lastPosition: Double = 0
    private var lastPaused = false

    init(client: MediaServerClient, plan: MediaServerPlaybackPlan, interval: TimeInterval = 10) {
        self.client = client; self.plan = plan; self.interval = max(1, interval)
    }

    func start(model: FlayerPlayerModel) {
        task?.cancel()
        sample(model)
        task = Task { [weak self, weak model] in
            guard let self else { return }
            try? await self.client.report(.start, plan: self.plan, position: self.lastPosition, paused: self.lastPaused)
            var lastReport = Date()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, let model else { return }
                let previous = self.lastPosition, wasPaused = self.lastPaused
                self.sample(model)
                let expected = previous + (wasPaused ? 0 : model.rate)
                // At the end of the file the stream reports stopped instead.
                if case .ended = model.phase { continue }
                let changed = self.lastPaused != wasPaused || abs(self.lastPosition - expected) > 5
                guard changed || Date().timeIntervalSince(lastReport) >= self.interval else { continue }
                try? await self.client.report(.progress, plan: self.plan, position: self.lastPosition, paused: self.lastPaused)
                lastReport = Date()
            }
        }
    }

    /// Reports stopped at the last position seen (`model` is sampled first while it still plays
    /// this stream). Returns that report; nil when reporting never started.
    @discardableResult
    func stop(sampling model: FlayerPlayerModel? = nil) -> Task<Void, Never>? {
        guard let task else { return nil }
        task.cancel(); self.task = nil
        if let model { sample(model) }
        let client = client, plan = plan, position = lastPosition
        return Task { try? await client.report(.stopped, plan: plan, position: position, paused: true) }
    }

    private func sample(_ model: FlayerPlayerModel) {
        guard model.media?.sourceURL == plan.streamURL else { return }
        if model.position.isFinite { lastPosition = model.position }
        if case .paused = model.phase { lastPaused = true } else { lastPaused = false }
    }
}

extension FlayerSession {
    /// Plays a Jellyfin/Emby item with this Mac's device identity and the token from the Keychain.
    @discardableResult
    func openMediaServerItem(_ item: MediaServerItemRef, account: MediaServerAccount) -> Task<Void, Never> {
        openMediaServerItem(item, client: MediaServerClient(account: account, deviceID: FlayerPreferencesStore.shared.mediaServerDeviceID()))
    }

    /// Asks the server for a playback plan, downloads its text subtitles into a
    /// private folder, registers the stream as a virtual source (headers kept in
    /// memory, never persisted, never sent to the webpage resolver) and opens it
    /// in mpv: AVFoundation has no header path, and its FFmpeg fallback would put
    /// the URL into a process argument list.
    @discardableResult
    func openMediaServerItem(_ item: MediaServerItemRef, client: MediaServerClient, reportProgress: Bool? = nil,
                             reportInterval: TimeInterval = 10) -> Task<Void, Never> {
        mediaServer.pending?.cancel()
        ui.lastError = nil
        failedOnTheWay = nil
        let mark = openingMark
        mediaServer.last = .init(item: item, client: client, streamURL: nil, failure: nil)
        let report = reportProgress ?? FlayerPreferencesStore.shared.value.mediaServerReportProgress
        let task = Task { [weak self] in
            guard let self else { return }
            var directory: URL?
            defer {
                if let directory {
                    self.mediaServer.preparingFolders.remove(directory)
                    try? FileManager.default.removeItem(at: directory)
                }
            }
            do {
                let plan = try await client.playbackPlan(for: item)
                // mpv writes every property value into its diagnostic log, the request headers included.
                if !plan.headers.isEmpty, self.controller.mpvDiagnosticLogIsOn() {
                    throw FlayerError(category: .permissionDenied, message: FL("已开启 mpv 诊断日志，为避免访问令牌写入日志，不播放需要登录的媒体服务器项目"),
                                      detail: "FLAYER_MPV_LOG_FILE")
                }
                var subtitles: [URL] = []
                if !plan.subtitles.isEmpty {
                    let folder = try MediaServerClient.makeSubtitleDirectory()
                    directory = folder
                    self.mediaServer.preparingFolders.insert(folder)
                    subtitles = (try? await client.downloadSubtitles(plan, into: folder)) ?? []
                }
                try Task.checkCancellation()
                // Something else was opened while the plan was prepared, and that open wins; or the user has gone back since.
                guard self.isStill(mark) else { return }
                self.finishMediaServerStream()
                var source = MediaSource(url: plan.streamURL, kind: .virtual, title: plan.title)
                source.headers = plan.headers
                // Every subtitle loads unselected with its language, on this open and on every reopen of
                // the registered source (单曲循环); the subtitle language preference then picks one.
                var languages: [URL: String] = [:]
                for url in subtitles { languages[url] = MediaServerClient.subtitleLanguage(of: url) }
                let seriesKey = item.seriesID.map { SeriesTrackKey("media-server-v1",
                    [client.account.id.uuidString, client.account.baseURL.absoluteString, client.account.userID, $0]) }
                self.controller.registerVirtualSource(source, subtitles: subtitles, languages: languages, seriesKey:seriesKey)
                let stream = FlayerMediaServerStream(item: item, client: client, plan: plan, subtitleDirectory: directory)
                if let directory { self.mediaServer.preparingFolders.remove(directory) }
                directory = nil
                self.mediaServer.active = stream
                self.mediaServer.last?.streamURL = plan.streamURL
                self.mediaServer.lastStream = .init(item: item, client: client, streamURL: plan.streamURL, failure: nil)
                let opening = self.open(.init(source: .url(plan.streamURL), startTime: plan.startSeconds, enginePreference: .mpv))
                await opening.value
                self.mediaServerStreamOpened(stream, completed: !opening.isCancelled, reportInterval: report ? reportInterval : nil)
            } catch is CancellationError {
            } catch let error as FlayerError {
                if error.category != .cancelled, !Task.isCancelled, self.isStill(mark) { self.reportMediaServerFailure(error) }
            } catch {
                if !Task.isCancelled, self.isStill(mark) { self.reportMediaServerFailure(FlayerError(category: .internalError, message: FL("无法打开媒体服务器中的项目"), recoveries: [.retry])) }
            }
        }
        mediaServer.pending = task
        return task
    }

    /// A failure before the player opened anything. Over other media an error card would cover
    /// it (and its 关闭 would stop it), so it shows as an OSD and 重试 keeps meaning that media.
    /// While the camera is on the way back from other media, the card waits until the player is closed (`closeOnArrival`), also when that
    /// media has failed meanwhile.
    private func reportMediaServerFailure(_ error: FlayerError) {
        if filmIsHere {
            mediaServer.last = nil
            ui.showOSD(error.message, symbol: "exclamationmark.triangle")
        } else {
            mediaServer.last?.failure = error
            if roomCamera?.closesOnArrival ?? false { failedOnTheWay = (error, controller.generation) } else { report(error) }
        }
    }

    /// The open of a registered stream returned. A failed open (also one that failed after mpv had
    /// loaded the stream, leaving it as the current media) or a replaced one finishes the stream;
    /// the error, if any, is already reported by open and 重试 builds a new plan. Otherwise reporting
    /// starts, and a phase the open already reached (the end of a short file) applies now.
    func mediaServerStreamOpened(_ stream: FlayerMediaServerStream, completed: Bool, reportInterval: TimeInterval?) {
        guard mediaServer.active === stream else { return }
        stream.isOpening = false
        var failed = false
        switch model.phase {
        case .idle, .failed: failed = true
        default: break
        }
        guard completed, !failed, model.media?.sourceURL == stream.plan.streamURL else {
            finishMediaServerStream()
            return
        }
        if let reportInterval { stream.startReporting(model: model, interval: reportInterval) }
        controller.commandRuntime?.videoService?.pictureEffects.noteMediaServerGenres(stream.item.genres, media: stream.plan.streamURL)
        controller.commandRuntime?.mediaService?.audioEffects.noteMediaServerGenres(stream.item.genres, media: stream.plan.streamURL)
        mediaServerMediaChanged()
    }

    /// True when FLAYER_MPV_LOG_FILE (developer diagnostics, see MPVBackend) is set.
    static var mpvDiagnosticLogEnabled: Bool {
        guard let path = ProcessInfo.processInfo.environment["FLAYER_MPV_LOG_FILE"] else { return false }
        return path.hasPrefix("/") && !path.contains("\0")
    }

    /// Called whenever the playing media or the phase changes. Once a different source plays,
    /// the player closes or playback fails, the stream reports stopped and its files and virtual
    /// source go. At the end of the file it reports stopped but stays registered, so a seek back
    /// or 单曲循环 can play it again (reporting then starts over).
    func mediaServerMediaChanged() {
        guard let active = mediaServer.active, !active.isOpening else { return }
        if let current = model.media?.sourceURL, current != active.plan.streamURL {
            finishMediaServerStream()
            return
        }
        switch model.phase {
        case .idle, .failed: finishMediaServerStream()
        case .ended: active.suspendReporting(model: model)
        case .playing, .paused: active.resumeReporting(model: model)
        case .opening, .loading, .buffering: break
        }
    }

    /// Returns the stream's stopped report, if one is sent.
    @discardableResult
    func finishMediaServerStream() -> Task<Void, Never>? {
        guard let stream = mediaServer.active else { return nil }
        mediaServer.active = nil
        controller.unregisterVirtualSource(stream.plan.streamURL)
        return stream.finish(model: model)
    }

    /// Quitting: a request still being prepared stops and its subtitle folder goes now, since its
    /// task may not run again before the process exits.
    func discardMediaServerPreparation() {
        mediaServer.pending?.cancel()
        for folder in mediaServer.preparingFolders { try? FileManager.default.removeItem(at: folder) }
        mediaServer.preparingFolders.removeAll()
    }

    /// Quitting: the stream's files go at once; its stopped report gets at most `timeout` seconds.
    func finishMediaServerStreamBeforeQuit(timeout: TimeInterval = 2) async {
        discardMediaServerPreparation()
        guard let stopped = finishMediaServerStream() else { return }
        let deadline = Task { try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000)); stopped.cancel() }
        await stopped.value
        deadline.cancel()
    }

    /// 重试 for a media-server item fetches a fresh plan rather than replaying a stream
    /// URL whose session, headers and subtitles are gone.
    func retryMediaServerItem() -> Bool {
        // A request that failed before a plan existed, while the home page still shows that failure.
        if let last = mediaServer.last, last.streamURL == nil, let failure = last.failure, openFailure == failure {
            openMediaServerItem(last.item, client: last.client)
            return true
        }
        // The last registered stream, while the coordinator's last open is its URL.
        guard let streamed = mediaServer.lastStream, let url = streamed.streamURL,
              case .url(let requested)? = controller.lastOpenRequest?.source, requested == url else { return false }
        openMediaServerItem(streamed.item, client: streamed.client)
        return true
    }
}

extension FlayerPreferencesStore {
    /// Identifies this Mac to Jellyfin/Emby (not a secret); created once and kept in preferences.
    func mediaServerDeviceID() -> String {
        if MediaServerAccount.isSafeIdentifier(value.mediaServerDeviceID) { return value.mediaServerDeviceID }
        let id = UUID().uuidString
        value.mediaServerDeviceID = id
        return id
    }
}
