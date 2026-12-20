import Foundation
import AppKit

public enum CommandInteraction: Sendable {
    case settings(FlayerSettingsPane)
    case frontend(String)
    case command(FlayerCommandID)
}

/// Typed dispatch only: this never calls controller.perform(), so installing it
/// as the coordinator's commandHandler cannot create a recursion cycle.
@MainActor
public final class CommandCatalogRuntime {
    public let catalog: CommandCatalog
    public weak var controller: (any FlayerPlayerControlling)?
    public var interactionHandler: ((CommandInteraction) -> Bool)?
    public var errorHandler: ((FlayerError) -> Void)?
    public var readVideoAdjustments: (() -> FlayerVideoAdjustments)?
    public var readAudioSettings: (() -> FlayerAudioSettings)?
    public var rangeServices: PlaybackRangeController?
    public var captureServices: PlaybackCaptureController?
    public var navigationServices: PlaybackNavigationController?
    public var timelineServices: PlaybackTimelineController?
    public var subtitleEditingServices: PlaybackSubtitleEditingController?
    public var advancedMediaServices: PlaybackAdvancedMedia?
    public var playlistServices: CommandPlaylistServices?
    public var inputHandler: (@MainActor (CommandInputRequest) async throws -> CommandInputValue?)?
    /// Takes magnet links, `.torrent` files and share links out of what the add and open commands receive and hands them to another
    /// application (set by the session). Without it nothing is taken out.
    var handoffHandler: (@MainActor ([HandoffItem]) -> Void)?
    /// Whether share links in a text may be recognised (the cloud mode exists); set by the session.
    var handoffCloudAvailable: (@MainActor (String) -> Bool)?
    public var selectionProvider: (@MainActor () -> Set<UUID>)?
    public var mediaIdentity: (@MainActor () -> String)?
    public var subtitleSelectionIdentity: (@MainActor () -> String)?
    public var secondarySubtitleLoader: (@MainActor (URL) async throws -> Void)?
    public var selectedAlbumProvider: (@MainActor () -> Int64?)?
    /// Active mpv core, auxiliary filter slots and per-generation value cache.
    public var mpvServices: CommandMPVServices?
    /// Area services owned by the coordinator (state + native application).
    public var videoService: FlayerVideoCommandService?
    public var mediaService: FlayerMediaCommandService?
    public var systemService: FlayerSystemCommandService?
    /// Informational OSD text (not an error).
    public var messageHandler: ((String) -> Void)?
    /// Observation only; optional packaged QA instrumentation supplies it.
    public var didAcceptCommand: ((FlayerCommandID) -> Void)?
    public private(set) var snapshotFormat: PlaybackImageFormat = .png
    public private(set) var lastError: FlayerError?
    var video = FlayerVideoAdjustments()
    var audio = FlayerAudioSettings()
    // Engine track IDs and timed points are local to one open. This is deliberately
    // separate from persisted per-show language preferences.
    private struct ToggleScope: Equatable {
        let generation: String?
        let source: URL?
        let anonymousTitle: String?
        let engine: FlayerEngineKind
    }
    private func toggleScope(_ model: FlayerPlayerModel) -> ToggleScope {
        let generation = mediaIdentity?()
        let source = generation == nil ? model.media?.sourceURL : nil
        return .init(generation: generation, source: source,
                     anonymousTitle: generation == nil && source == nil ? model.media?.title : nil,
                     engine: model.engine)
    }
    private var savedSubtitle: (scope: ToggleScope, id: FlayerTrackID)?
    private var savedLoop: (scope: ToggleScope, loop: FlayerABLoop)?
    private var tasks: [UUID: Task<Void, Never>] = [:]
    /// Read-only work state for presentation and acceptance; an early model
    /// publication does not imply its asynchronous command has completed.
    public var hasPendingCommands: Bool { !tasks.isEmpty }
    /// Presentation boundary. Backend acceptance can inspect the actual output
    /// files without launching another application or changing the user's focus.
    public var revealFiles: ([URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) }
    /// Hosts may isolate the writable shader directory from the user's library.
    var shaderFolderOverride: URL?

    public init(controller: any FlayerPlayerControlling, catalog: CommandCatalog,
                readVideoAdjustments: (() -> FlayerVideoAdjustments)? = nil,
                readAudioSettings: (() -> FlayerAudioSettings)? = nil) {
        self.controller = controller; self.catalog = catalog
        self.readVideoAdjustments = readVideoAdjustments; self.readAudioSettings = readAudioSettings
    }
    deinit { for task in tasks.values { task.cancel() } }
    public func shutdown() { for task in tasks.values { task.cancel() }; tasks.removeAll() }

    @discardableResult
    public func perform(_ command: FlayerCommandID) -> Bool {
        guard let record = catalog.record(for: command) else { return false }
        guard let c = controller else { return true }
        if let action = record.action, action.name == "seekRelative", let coordinator = c as? PlaybackCoordinator,
           coordinator.seekRefusalReason != nil {
            lastError = nil
            coordinator.seek(.relative(action.number ?? 0))
            return true
        }
        guard let action = record.action, state(of: command)?.isEnabled == true else {
            report(.init(category: .unsupportedFormat, message: state(of: command)?.disabledReason ?? FL("该命令尚未实现。")))
            return true
        }
        lastError = nil
        didAcceptCommand?(command)
        let m = c.model
        video = readVideoAdjustments?() ?? video
        audio = readAudioSettings?() ?? audio
        let number = action.number ?? 0
        do { switch action.name {
        case "requestUI":
            if let purpose = Self.inputPurpose(forFrontend: action.parameter), inputHandler != nil {
                launch { [weak self] c in try await self?.performInput(purpose, controller: c) }
            } else if interactionHandler?(.frontend(action.parameter ?? "")) != true {
                report(.init(category: .unsupportedFormat, message: FL("前端尚未接入该交互入口。")))
            }
        case "requestSettings":
            if let pane = FlayerSettingsPane(rawValue: action.parameter ?? ""), interactionHandler?(.settings(pane)) == true { }
            else { report(.init(category: .unsupportedFormat, message: FL("前端尚未接入该设置页面。"))) }
        case "requestPresentation":
            if interactionHandler?(.command(command)) != true { report(.init(category: .unsupportedFormat, message: FL("前端尚未接入此界面操作。"))) }
        case "skipToggle":
            guard let rangeServices else { throw invalidInput() }
            var settings = rangeServices.settings(); settings.enabled.toggle(); try rangeServices.updateSettings(settings)
        case "keyframePrevious", "keyframeNext":
            guard let navigationServices else { throw invalidInput() }
            launch { _ in try await navigationServices.seekKeyframe(action.name == "keyframePrevious" ? .previous : .next) }
        case "subtitlePrevious", "subtitleNext", "subtitleCurrent":
            guard let navigationServices else { throw invalidInput() }
            launch { _ in try await navigationServices.seekSubtitle(action.name == "subtitleNext" ? .next : action.name == "subtitleCurrent" ? .current : .previous) }
        case "recordStop":
            guard let captureServices else { throw invalidInput() }
            launch { _ in _ = try await captureServices.stopRecording() }
        case "recordCancel":
            guard let captureServices else { throw invalidInput() }
            launch { _ in await captureServices.cancelRecording() }
        case "advancedDeinterlace":
            guard let service = advancedMediaServices else { throw invalidInput() }
            let modes: [AdvancedDeinterlaceMode] = [.off,.automatic,.on]
            let mode = action.parameter.flatMap(AdvancedDeinterlaceMode.init(rawValue:)) ?? modes[((modes.firstIndex(of: service.deinterlace) ?? 0) + 1) % modes.count]
            launch { _ in try await service.applyDeinterlace(mode) }
        case "engineAutomatic":
            guard let service = advancedMediaServices else { throw invalidInput() }
            launch { _ in try await service.selectEnginePreference(.automatic) }
        case "close": c.close()
        case "stop": c.stop()
        case "play": c.play()
        case "pause": c.pause()
        case "togglePlay": c.togglePlayPause()
        case "seekRelative": c.seek(.relative(number))
        case "beginning": c.seek(.absolute(0))
        case "middle": if let duration = m.duration { c.seek(.absolute(duration / 2)) }
        case "beforeEnd": if let duration = m.duration { c.seek(.absolute(max(0, duration - 30))) }
        case "previousFrame": c.seek(.frames(-1))
        case "nextFrame": c.seek(.frames(1))
        case "resetRate": c.setRate(1)
        case "increaseRate": c.setRate(min(16, m.rate + 0.1))
        case "decreaseRate": c.setRate(max(0.0625, m.rate - 0.1))
        case "setRate": c.setRate(number)
        case "volumeUp": c.setVolume(min(2, m.volume + 0.05))
        case "volumeDown": c.setVolume(max(0, m.volume - 0.05))
        case "mute": c.setMuted(!m.isMuted)
        case "markA": savedLoop = nil; c.setABLoop(.init(start: m.position, end: m.abLoop.end.flatMap { $0 > m.position ? $0 : nil }))
        case "markB": savedLoop = nil; c.setABLoop(.init(start: m.abLoop.start.flatMap { $0 < m.position ? $0 : nil }, end: m.position))
        case "clearA": savedLoop = nil; c.setABLoop(.init(start: nil, end: m.abLoop.end))
        case "clearB": savedLoop = nil; c.setABLoop(.init(start: m.abLoop.start, end: nil))
        case "clearAB": savedLoop = nil; c.setABLoop(.init())
        case "toggleAB":
            if let a = m.abLoop.start, let b = m.abLoop.end, b > a {
                savedLoop = (toggleScope(m), m.abLoop); c.setABLoop(.init())
            } else if let savedLoop, savedLoop.scope == toggleScope(m) {
                c.setABLoop(savedLoop.loop)
                self.savedLoop = nil
            }
        case "moveA": if let a = m.abLoop.start { c.setABLoop(.init(start: max(0, a + number), end: m.abLoop.end)) }
        case "moveB": if let b = m.abLoop.end { c.setABLoop(.init(start: m.abLoop.start, end: max(0, b + number))) }
        case "moveAB": if let a = m.abLoop.start, let b = m.abLoop.end { let delta = max(-a, number); c.setABLoop(.init(start: a + delta, end: b + delta)) }
        case "cycleSubtitle": cycle(.subtitle, controller: c)
        case "cycleVideo": cycle(.video, controller: c)
        case "cycleAudio": cycle(.audio, controller: c)
        case "subtitleOff", "toggleSubtitles":
            if let selected = m.selectedTracks[.subtitle] {
                savedSubtitle = (toggleScope(m), selected)
                c.select(track: nil, kind: .subtitle)
            } else if action.name == "toggleSubtitles" {
                let tracks = m.tracks.filter { $0.id.kind == .subtitle }
                let sameTrack = savedSubtitle.flatMap { saved in
                    saved.scope == toggleScope(m) ? tracks.first(where: { $0.id == saved.id }) : nil
                }
                if let track = sameTrack ?? tracks.first(where: { $0.isDefault }) ?? tracks.first {
                    c.select(track: track.id, kind: .subtitle)
                }
            } else {
                c.select(track: nil, kind: .subtitle)
            }
        case "subtitleLarger", "subtitleSmaller", "subtitleUp", "subtitleDown", "subtitlePositionReset":
            var style = m.subtitleStyle
            if action.name == "subtitleLarger" { style.fontSize = min(200, style.fontSize + 2) }
            if action.name == "subtitleSmaller" { style.fontSize = max(4, style.fontSize - 2) }
            if action.name == "subtitleUp" { style.bottomMarginPercent = min(90, style.bottomMarginPercent + 1) }
            if action.name == "subtitleDown" { style.bottomMarginPercent = max(0, style.bottomMarginPercent - 1) }
            if action.name == "subtitlePositionReset" { style.bottomMarginPercent = 6 }
            c.setSubtitleStyle(style)
        case "subtitleDelayPlus": c.setSubtitleDelay(m.subtitleDelay + 0.5)
        case "subtitleDelayMinus": c.setSubtitleDelay(m.subtitleDelay - 0.5)
        case "subtitleDelayReset": c.setSubtitleDelay(0)
        case "audioDelayPlus": c.setAudioDelay(m.audioDelay + 0.05)
        case "audioDelayMinus": c.setAudioDelay(m.audioDelay - 0.05)
        case "audioDelayReset": c.setAudioDelay(0)
        case "rotation": video.rotationDegrees = Int(number); c.setVideoAdjustments(video)
        case "rotateCycle": video.rotationDegrees = (video.rotationDegrees + 90) % 360; c.setVideoAdjustments(video)
        case "flipHorizontal": video.flipHorizontal.toggle(); c.setVideoAdjustments(video)
        case "flipVertical": video.flipVertical.toggle(); c.setVideoAdjustments(video)
        case "sharpenToggle": video.sharpen = video.sharpen == 0 ? 20 : 0; c.setVideoAdjustments(video)
        case "denoiseToggle": video.denoise = video.denoise == 0 ? 20 : 0; c.setVideoAdjustments(video)
        case "debandToggle": video.deband.toggle(); c.setVideoAdjustments(video)
        case "deinterlace": video.deinterlace = number < 0 ? !video.deinterlace : number != 0; c.setVideoAdjustments(video)
        case "videoReset": video = .init(); c.setVideoAdjustments(video)
        case "videoDelta":
            switch action.parameter {
            case "brightness": video.brightness = clamp(video.brightness + number)
            case "contrast": video.contrast = clamp(video.contrast + number)
            case "saturation": video.saturation = clamp(video.saturation + number)
            case "hue": video.hue = clamp(video.hue + number)
            default: return true
            }
            c.setVideoAdjustments(video)
        case "zoomIn": video.zoom = min(16, video.zoom + 0.1); c.setVideoAdjustments(video)
        case "zoomOut": video.zoom = max(0.0625, video.zoom - 0.1); c.setVideoAdjustments(video)
        case "zoomReset": video.zoom = 1; c.setVideoAdjustments(video)
        case "zoom": video.zoom = number; c.setVideoAdjustments(video)
        case "aspect": video.aspectRatio = action.number; c.setVideoAdjustments(video)
        case "aspectCycle":
            let ratios: [Double?] = [nil, 4/3, 16/9, 16/10, 1.85, 2.35]
            let index = ratios.firstIndex { lhs in if let lhs, let rhs = video.aspectRatio { return abs(lhs - rhs) < 0.001 }; return lhs == nil && video.aspectRatio == nil } ?? 0
            video.aspectRatio = ratios[(index + 1) % ratios.count]; c.setVideoAdjustments(video)
        case "equalizerToggle": audio.equalizerEnabled.toggle(); c.setAudioSettings(audio)
        case "normalizeToggle":
            // Loudness belongs to the sound modes now (the legacy flag is migrated and suppressed): the command switches that on or off.
            // Without attached settings (no preferences store) the legacy flag is all there is.
            if mediaService?.audioEffects.toggleLoudness() != true { audio.normalize.toggle(); c.setAudioSettings(audio) }
        case "preservePitch": audio.preservePitch = number != 0; c.setAudioSettings(audio)
        case "audioDefaultDevice": audio.outputDeviceUID = nil; c.setAudioSettings(audio)
        case "switchEngine": if let engine = FlayerEngineKind(rawValue: action.parameter ?? "") { launch { try await $0.switchEngine(engine) } }
        case "addBookmark": c.addBookmark(title: nil)
        case "playlistNext", "playlistPrevious":
            guard let service = playlistServices else { throw missingPlaylist() }
            let source = action.name == "playlistNext" ? service.playlist.next() : service.playlist.previous()
            if let source { launch { try await $0.open(.init(source: .url(source.url))) } }
        case "playlistReopen":
            guard let source = playlistServices?.currentSource() else { throw missingPlaylist() }
            launch { try await $0.open(.init(source: .url(source.url))) }
        case "playlistRepeat":
            guard let store = playlistServices?.playlist else { throw missingPlaylist() }
            switch action.parameter {
            case "none": store.repeatMode = .none
            case "all": store.repeatMode = .all
            case "one": store.repeatMode = .one
            default: store.cycleRepeatMode()
            }
        case "playlistShuffle": playlistServices?.playlist.toggleShuffle()
        case "playlistRandomize": playlistServices?.playlist.randomize()
        case "playlistClear": playlistServices?.playlist.clear()
        case "playlistRemoveMissing": playlistServices?.removeMissingLocalItems()
        case "playlistRemoveSelected", "playlistRemoveUnselected":
            guard let store = playlistServices?.playlist, let selectionProvider else { throw missingPlaylist() }
            let selected = selectionProvider()
            let ids = action.name == "playlistRemoveSelected" ? selected : Set(store.items.map(\.id)).subtracting(selected)
            store.remove(ids: ids)
        case "playlistPlaySelected":
            guard let store = playlistServices?.playlist, let selected = selectionProvider?(),
                  let source = store.items.first(where: { selected.contains($0.id) }) else { throw missingPlaylist() }
            store.setCurrent(source)
            launch { try await $0.open(.init(source: .url(source.url))) }
        case "playlistSort":
            guard let service = playlistServices else { throw missingPlaylist() }
            if action.parameter == "ascending" { service.sort(ascending: true) }
            else if action.parameter == "descending" { service.sort(ascending: false) }
            else if let order = PlaylistSortOrder(rawValue: action.parameter ?? "") { service.sort(by: order) }
        case "playlistFavorite":
            if let coordinator = controller as? PlaybackCoordinator, try coordinator.toggleCurrentOfflineFavoriteIfNeeded() != nil { break }
            guard let service = playlistServices, let source = service.currentSource(), let saved = MediaPersistence.source(source) else {
                throw FlayerError(category: .permissionDenied, message: FL("当前媒体身份不能保存到收藏"))
            }
            _ = try service.library.toggleFavoritePersisted(url: saved.url)
        case "input":
            guard let purpose = CommandInputPurpose(rawValue: action.parameter ?? "") else { throw invalidInput() }
            launch { [weak self] c in try await self?.performInput(purpose, controller: c) }
        case "chapterLoop":
            let chapters = m.chapters.sorted { $0.start < $1.start }
            guard let index = chapters.lastIndex(where: { $0.start <= m.position }),
                  let end = index + 1 < chapters.count ? chapters[index + 1].start : m.duration,
                  end > chapters[index].start else { throw invalidInput() }
            c.setABLoop(.init(start: chapters[index].start, end: end))
        case "captureFormat":
            guard let format = PlaybackImageFormat(rawValue: action.parameter ?? "") else { throw invalidInput() }; snapshotFormat = format
        case "shaderOff": c.setShaderPreset(nil)
        case "sourceSnapshot", "screenSnapshot", "copySourceSnapshot", "copyScreenSnapshot":
            let include = action.name.contains("Screen") || action.name == "screenSnapshot"
            let copy = action.name.hasPrefix("copy")
            if let captureServices {
                let format = snapshotFormat
                launch { _ in
                    let folder = self.systemService?.captureFolder(.image) ?? FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first!.appendingPathComponent("Flayer")
                    let name = self.systemService?.reserveCaptureFileName(extension: format.rawValue) ?? ("Flayer-" + UUID().uuidString + "." + format.rawValue)
                    defer { self.systemService?.releaseCaptureFileName(name) }
                    let file = folder.appendingPathComponent(name)
                    let saved = try await captureServices.snapshot(.init(destination: file, format: format, includeSubtitles: include, renderedDisplay: include))
                    self.systemService?.noteCapture(saved)
                    if copy, let image = NSImage(contentsOf: saved) { NSPasteboard.general.clearContents(); NSPasteboard.general.writeObjects([image]) }
                }
            } else { launch { _ = try await $0.snapshot(.init(includeSubtitles: include, copyToPasteboard: copy)) } }
        default:
            if try !performExtended(action, command: command, controller: c) {
                report(.init(category: .unsupportedFormat, message: FL("该命令尚未实现。")))
            }
        } } catch let error as FlayerError { report(error) }
        catch { report(Self.commandFailure(error)) }
        return true
    }

    /// Readable (Chinese) descriptions are shown as they are; anything else stays in detail.
    static func commandFailure(_ error: Error) -> FlayerError {
        let text = error.localizedDescription
        let readable = text.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
        return .init(category: .internalError, message: readable ? text : FL("命令执行失败，请重试。"), detail: readable ? nil : text)
    }

    public func state(of command: FlayerCommandID) -> FlayerCommandState? {
        guard let record = catalog.record(for: command) else { return nil }
        guard let c = controller else { return .init(isEnabled: false, disabledReason: FL("播放控制器已关闭")) }
        if record.availability == "notApplicable" || record.availability == "planned" || record.action == nil {
            return .init(isEnabled: false, disabledReason: record.reason ?? FL("尚未实现"))
        }
        let action = record.action!, m = c.model, name = action.name
        if name == "requestUI" || name == "requestSettings" || name == "requestPresentation" {
            let available = interactionHandler != nil || (name == "requestUI" && Self.inputPurpose(forFrontend: action.parameter) != nil && inputHandler != nil)
            return .init(isEnabled: available, disabledReason: available ? nil : FL("等待前端交互入口"))
        }
        if let extended = extendedState(action, controller: c) { return extended }
        if name.hasPrefix("playlist") {
            guard let service = playlistServices else { return .init(isEnabled: false, disabledReason: FL("播放列表服务尚未连接")) }
            let store = service.playlist
            if name == "playlistNext" { return .init(isEnabled: service.canGoNext, disabledReason: service.canGoNext ? nil : FL("没有下一播放项")) }
            if name == "playlistPrevious" { return .init(isEnabled: service.canGoPrevious, disabledReason: service.canGoPrevious ? nil : FL("没有上一播放项")) }
            if name == "playlistReopen" { return .init(isEnabled: service.currentSource() != nil, disabledReason: service.currentSource() == nil ? FL("当前媒体已关闭，没有保留可重开的来源") : nil) }
            if ["playlistRemoveSelected", "playlistRemoveUnselected", "playlistPlaySelected"].contains(name) {
                guard let selectionProvider else { return .init(isEnabled: false, disabledReason: FL("等待前端提供播放列表选区")) }
                let selected = selectionProvider().intersection(Set(store.items.map(\.id)))
                return .init(isEnabled: !selected.isEmpty, disabledReason: selected.isEmpty ? FL("请先选择播放列表项目") : nil)
            }
            if name == "playlistFavorite" {
                if let checked = (c as? PlaybackCoordinator)?.currentOfflineFavoriteState {
                    return .init(isEnabled: true, isChecked: checked)
                }
                guard let source = service.currentSource(), let saved = MediaPersistence.source(source) else { return .init(isEnabled: false, disabledReason: FL("当前媒体不能持久收藏")) }
                return .init(isEnabled: true, isChecked: service.library.isFavorite(url: saved.url))
            }
            if name == "playlistShuffle" { return .init(isEnabled: true, isChecked: store.shuffleEnabled) }
            if name == "playlistRepeat" { return .init(isEnabled: true, isChecked: action.parameter == store.repeatMode.rawValue) }
            if name == "playlistSort" {
                let checked = action.parameter == "ascending" ? service.ascending : action.parameter == "descending" ? !service.ascending : action.parameter == service.sortOrder.rawValue
                return .init(isEnabled: store.items.count > 1, isChecked: checked, disabledReason: store.items.count > 1 ? nil : FL("至少需要两个播放项"))
            }
            return .init(isEnabled: !store.items.isEmpty, disabledReason: store.items.isEmpty ? FL("播放列表为空") : nil)
        }
        if name == "input" {
            guard inputHandler != nil else { return .init(isEnabled: false, disabledReason: FL("等待前端提供命令参数输入")) }
            guard let purpose = CommandInputPurpose(rawValue: action.parameter ?? "") else { return .init(isEnabled: false, disabledReason: FL("命令参数类型无效")) }
            if [.createAlbum,.renameAlbum,.deleteAlbum,.renamePlaylistItems,.appendText].contains(purpose) {
                guard let service = playlistServices else { return .init(isEnabled:false,disabledReason:FL("播放列表服务尚未连接")) }
                if [.renameAlbum,.deleteAlbum].contains(purpose) {
                    guard let id = selectedAlbumProvider?(), service.library.playlists.contains(where: { $0.id == id }) else { return .init(isEnabled:false,disabledReason:FL("请先选择一个专辑")) }
                }
                if purpose == .renamePlaylistItems {
                    guard let selected = selectionProvider?(), !selected.intersection(Set(service.playlist.items.map(\.id))).isEmpty else { return .init(isEnabled:false,disabledReason:FL("请先选择列表项目")) }
                }
                return .init(isEnabled:true)
            }
            if purpose == .savePlaylist { return .init(isEnabled: playlistServices?.playlist.isEmpty == false, disabledReason: playlistServices == nil ? FL("播放列表服务尚未连接") : FL("播放列表为空")) }
            if purpose == .mergeTimeline { return .init(isEnabled: timelineServices != nil, disabledReason: FL("合并时间线服务尚未连接")) }
            if [.openFiles,.openFolder,.openURL,.openPlaylist,.appendFiles,.appendFolder,.appendURL].contains(purpose) { return .init(isEnabled: true) }
            guard m.media != nil else { return .init(isEnabled: false, disabledReason: FL("请先打开媒体")) }
            if purpose == .subtitleTiming { return .init(isEnabled: subtitleEditingServices?.canExportTiming == true,
                disabledReason: subtitleEditingServices?.unavailableReason ?? FL("字幕编辑服务尚未连接")) }
            if [.audioDelay,.subtitleDelay].contains(purpose), m.engine != .mpv { return .init(isEnabled: false, disabledReason: FL("当前内核不支持延迟调整")) }
            if purpose == .aspectRatio, !m.capabilities.supportsVideoFilters { return .init(isEnabled: false, disabledReason: FL("当前内核不支持比例调整")) }
            if purpose == .shaderStack, !m.capabilities.supportsShaders { return .init(isEnabled: false, disabledReason: FL("当前显示面不支持GPU着色器")) }
            if [.recordVideo,.recordAudio,.recordPackets,.saveSnapshot,.saveDisplaySnapshot,.exportFrames].contains(purpose), captureServices == nil { return .init(isEnabled: false, disabledReason: FL("捕获服务尚未连接")) }
            if [.recordVideo,.recordAudio,.recordPackets].contains(purpose), !m.capabilities.canRecord || captureServices?.isRecording == true { return .init(isEnabled: false, disabledReason: FL("当前媒体不能启动新的录制")) }
            if [.skipSettings,.introSeconds,.outroSeconds,.editABPresets,.saveABPreset,.applyABPreset].contains(purpose), rangeServices == nil || !m.capabilities.canSeek || m.live != nil { return .init(isEnabled: false, disabledReason: FL("播放区间服务需要可定位的点播媒体")) }
            if purpose == .saveABPreset, m.abLoop.start == nil || m.abLoop.end == nil { return .init(isEnabled: false, disabledReason: FL("请先设定有效A-B区间")) }
            if purpose == .applyABPreset, rangeServices?.presets().isEmpty != false { return .init(isEnabled: false, disabledReason: FL("当前媒体没有已保存区间")) }
            if purpose == .saveDisplaySnapshot, captureServices?.supportsRenderedSnapshot != true { return .init(isEnabled: false, disabledReason: FL("显示效果截图需要mpv OpenGL")) }
            if purpose == .seekTime, !m.capabilities.canSeek { return .init(isEnabled:false,disabledReason:FL("当前媒体不可定位")) }
            if purpose == .loadSecondarySubtitle, secondarySubtitleLoader == nil { return .init(isEnabled: false, disabledReason: FL("次字幕加载服务尚未连接")) }
            return .init(isEnabled: true)
        }
        if ["keyframePrevious","keyframeNext","subtitlePrevious","subtitleNext","subtitleCurrent"].contains(name) {
            guard navigationServices != nil, m.capabilities.canSeek, m.media?.sourceURL?.isFileURL == true else { return .init(isEnabled: false, disabledReason: FL("索引定位需要已加载的本地可定位媒体")) }
            if name.hasPrefix("subtitle"), m.selectedTracks[.subtitle] == nil { return .init(isEnabled: false, disabledReason: FL("请先选择文本字幕轨")) }
            return .init(isEnabled: true)
        }
        if name == "recordStop" || name == "recordCancel" {
            let enabled = captureServices?.isRecording == true
                || (name == "recordCancel" && captureServices?.isFinishingPackets == true)
            return .init(isEnabled: enabled, disabledReason: FL("当前没有活动录制"))
        }
        if name == "advancedDeinterlace" {
            return .init(isEnabled: advancedMediaServices?.capabilities.deinterlace.supported == true,
                         isChecked: advancedMediaServices?.deinterlace.rawValue == action.parameter,
                         disabledReason: advancedMediaServices?.capabilities.deinterlace.reason ?? FL("高级媒体服务尚未连接"))
        }
        if name == "skipToggle" { return .init(isEnabled: rangeServices != nil && m.capabilities.canSeek && m.live == nil, isChecked: rangeServices?.settings().enabled == true, disabledReason: FL("跳略播放需要可定位的点播媒体")) }
        if name == "engineAutomatic" { return .init(isEnabled: advancedMediaServices != nil, isChecked: advancedMediaServices?.enginePreference == .automatic, disabledReason: FL("高级媒体服务尚未连接")) }
        if name == "close" || name == "stop" { return .init(isEnabled: true) }
        if let coordinator = c as? PlaybackCoordinator {
            if name == "togglePlay", coordinator.hasOpenInFlight { return .init(isEnabled: true) }
            if name == "seekRelative", let reason = coordinator.seekRefusalReason {
                return .init(isEnabled: false, disabledReason: reason.message)
            }
            if name == "seekRelative", coordinator.webQuality.isSwitching { return .init(isEnabled: true) }
        }
        guard m.media != nil else { return .init(isEnabled: false, disabledReason: FL("请先打开媒体")) }
        let seekActions = ["seekRelative", "beginning", "middle", "beforeEnd", "markA", "markB", "clearA", "clearB", "clearAB", "toggleAB", "moveA", "moveB", "moveAB"]
        if seekActions.contains(name), !m.capabilities.canSeek { return .init(isEnabled: false, disabledReason: FL("当前媒体不可定位")) }
        if ["previousFrame", "nextFrame"].contains(name), !m.capabilities.canStepFrame { return .init(isEnabled: false, disabledReason: FL("当前内核不支持逐帧定位")) }
        if ["subtitleDelayPlus", "subtitleDelayMinus", "subtitleDelayReset", "audioDelayPlus", "audioDelayMinus", "audioDelayReset"].contains(name), m.engine != .mpv {
            return .init(isEnabled: false, disabledReason: FL("当前内核不支持延迟调整，请切换至 mpv"))
        }
        if name.lowercased().contains("rate"), !m.capabilities.canChangeRate { return .init(isEnabled: false, disabledReason: FL("当前媒体不支持变速")) }
        if ["sourceSnapshot", "screenSnapshot", "copySourceSnapshot", "copyScreenSnapshot"].contains(name), !m.capabilities.canSnapshot { return .init(isEnabled: false, disabledReason: FL("当前内核无法截图")) }
        if ["equalizerToggle", "normalizeToggle", "preservePitch", "audioDefaultDevice"].contains(name), !m.capabilities.supportsAudioFilters { return .init(isEnabled: false, disabledReason: FL("当前内核未启用音频处理链")) }
        let videoActions = ["rotation", "rotateCycle", "flipHorizontal", "flipVertical", "sharpenToggle", "denoiseToggle", "debandToggle", "deinterlace", "videoReset", "videoDelta", "zoomIn", "zoomOut", "zoomReset", "zoom", "aspect", "aspectCycle"]
        if videoActions.contains(name), m.media?.isAudioOnly == true { return .init(isEnabled: false, disabledReason: FL("纯音频媒体没有画面")) }
        if videoActions.contains(name), !m.capabilities.supportsVideoFilters { return .init(isEnabled: false, disabledReason: FL("当前内核不支持此画面调节")) }
        if ["subtitleLarger", "subtitleSmaller", "subtitleUp", "subtitleDown", "subtitlePositionReset"].contains(name), !m.capabilities.supportsSubtitleStyleOverride { return .init(isEnabled: false, disabledReason: FL("当前内核不支持字幕样式覆盖")) }
        if name == "chapterLoop", !m.capabilities.canSeek || m.chapters.isEmpty { return .init(isEnabled: false, disabledReason: FL("当前媒体没有可循环的章节")) }
        if name == "shaderOff", !m.capabilities.supportsShaders { return .init(isEnabled: false, disabledReason: FL("当前显示面不支持GPU着色器")) }
        if ["screenSnapshot","copyScreenSnapshot"].contains(name), let captureServices, !captureServices.supportsRenderedSnapshot { return .init(isEnabled: false, disabledReason: FL("显示效果截图需要 mpv OpenGL")) }
        if name == "captureFormat" { return .init(isEnabled: true, isChecked: snapshotFormat.rawValue == action.parameter) }
        if name == "middle" || name == "beforeEnd", m.duration == nil { return .init(isEnabled: false, disabledReason: FL("当前媒体没有可定位的完整时长")) }
        if name == "moveA", m.abLoop.start == nil { return .init(isEnabled: false, disabledReason: FL("尚未设置 A 点")) }
        if name == "moveB", m.abLoop.end == nil { return .init(isEnabled: false, disabledReason: FL("尚未设置 B 点")) }
        if name == "moveAB", m.abLoop.start == nil || m.abLoop.end == nil { return .init(isEnabled: false, disabledReason: FL("请先设置 A、B 点")) }
        if name == "toggleAB" {
            let activeValid = m.abLoop.start.flatMap { a in m.abLoop.end.map { $0 > a } } ?? false
            let savedValid = savedLoop?.scope == toggleScope(m)
            if !activeValid && !savedValid { return .init(isEnabled: false, disabledReason: FL("请先设置有效的 A、B 点")) }
        }
        let trackKinds: [String: FlayerTrackKind] = ["cycleSubtitle": .subtitle, "cycleVideo": .video, "cycleAudio": .audio,
                                                      "toggleSubtitles": .subtitle, "subtitleOff": .subtitle]
        if let kind = trackKinds[name], !m.tracks.contains(where: { $0.id.kind == kind }) {
            return .init(isEnabled: false, disabledReason: FL("当前媒体没有可用的对应轨道"))
        }
        var checked = false
        if name == "mute" { checked = m.isMuted }
        if name == "toggleSubtitles" { checked = m.selectedTracks[.subtitle] != nil }
        if name == "switchEngine" { checked = m.engine.rawValue == action.parameter }
        if name == "setRate", let value = action.number { checked = abs(m.rate - value) < 0.00001 }
        return .init(isEnabled: true, isChecked: checked)
    }
    private func cycle(_ kind: FlayerTrackKind, controller: any FlayerPlayerControlling) {
        let model = controller.model, tracks = controller.model.tracks.filter { $0.id.kind == kind }
        guard !tracks.isEmpty else { return }
        let current = tracks.firstIndex { $0.id == model.selectedTracks[kind] }
        let next = current.map { ($0 + 1) % tracks.count } ?? 0
        controller.select(track: tracks[next].id, kind: kind)
    }
    func launch(_ operation: @escaping @MainActor (any FlayerPlayerControlling) async throws -> Void) {
        let id = UUID()
        tasks[id] = Task { [weak self] in
            guard let self, let controller = self.controller else { return }
            defer { self.tasks[id] = nil }
            do { try await operation(controller) }
            catch is CancellationError { }
            catch let error as FlayerError { report(error) }
            catch { report(Self.commandFailure(error)) }
        }
    }
    func report(_ error: FlayerError) { lastError = error; errorHandler?(error) }
    func notify(_ text: String) { messageHandler?(text) }
    func clamp(_ number: Double) -> Double { min(100, max(-100, number)) }

    static func inputPurpose(forFrontend name: String?) -> CommandInputPurpose? {
        switch name {
        case "openFile": .openFiles
        case "openURL": .openURL
        case "openFolder": .openFolder
        case "loadSubtitle": .loadSubtitle
        case "loadSecondarySubtitle": .loadSecondarySubtitle
        case "loadAudio": .loadAudio
        default: nil
        }
    }
    private func missingPlaylist() -> FlayerError { .init(category: .internalError, message: FL("播放列表服务或选区尚未连接")) }
    /// The address a typed or pasted text opens: the web address inside a shared sentence (`LinkExtractor`), or the
    /// text itself as a URL of another scheme (rtsp://, srt://); text with control characters is never one.
    static func addressOrURL(from text: String) -> URL? {
        // A magnet link carries tracker addresses that would be taken for the link; it is handed off elsewhere, never opened here.
        guard !HandoffRecogniser.mentionsMagnet(in: text) else { return nil }
        switch LinkExtractor.target(of: text) {
        case .address(let url): return url
        case .refused: return nil
        case .other:
            guard !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && !CharacterSet.whitespacesAndNewlines.contains($0) }) else { return nil }
            return URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
    /// Opens `request` on the player after the recognised items in it are handed off (`HandoffRecogniser.split(request:)`, the same
    /// split every entry point uses). Without a hand-off connection a recognised item is refused: it never reaches the player.
    func openAfterHandOff(_ request: FlayerOpenRequest, on c: any FlayerPlayerControlling) async throws {
        let split = HandoffRecogniser.split(request: request, cloudAvailable: { handoffCloudAvailable?(HandoffRecogniser.shareHost) ?? false })
        if !split.items.isEmpty || split.invalidMagnets > 0 {
            guard let handoffHandler, !split.items.isEmpty else {
                throw FlayerError(category: .unsupportedFormat, message: split.items.isEmpty ? FL("这不是有效的磁力链接") : FL("不支持此链接格式"))
            }
            handoffHandler(split.items)
        }
        guard let remaining = split.remaining else { return }
        try await c.open(remaining)
    }
    /// Hands off the recognised items in `text` (magnet links, share links in the cloud mode, `.torrent` paths); `rest` is the text
    /// without the lines that held them or an extraction code. Throws when the text holds a magnet link that is not valid and
    /// nothing could be handed off.
    private func handingOffLines(of text: String) throws -> (rest: String, handedOff: Bool) {
        let split = HandoffRecogniser.split(text: text, cloudAvailable: handoffCloudAvailable?(text) ?? false)
        // Without a hand-off connection the lines are still not queued (the playlist refuses them), and nothing is handed off.
        guard let handoffHandler else { return (split.rest, false) }
        if !split.items.isEmpty { handoffHandler(split.items) }
        else if split.invalidMagnetLines > 0 { throw FlayerError(category: .unsupportedFormat, message: FL("这不是有效的磁力链接")) }
        return (split.rest, !split.items.isEmpty)
    }
    private func invalidInput() -> FlayerError { .init(category: .unsupportedFormat, message: FL("命令参数不符合要求")) }
    private func performInput(_ purpose: CommandInputPurpose, controller c: any FlayerPlayerControlling) async throws {
        guard let inputHandler else { throw invalidInput() }
        let identity = mediaIdentity?() ?? c.model.media?.sourceURL?.absoluteString
        let subtitle = c.model.selectedTracks[.subtitle]
        let subtitleIdentity = subtitleSelectionIdentity?()
        let current: Double?
        switch purpose {
        case .aspectRatio: current = readVideoAdjustments?().aspectRatio
        case .subtitleDelay: current = c.model.subtitleDelay
        case .audioDelay: current = c.model.audioDelay
        case .seekTime: current = c.model.position
        case .introSeconds: current = rangeServices?.settings().introSeconds
        case .outroSeconds: current = rangeServices?.settings().outroSeconds
        default: current = nil
        }
        let request = CommandInputRequest(purpose, currentNumber: current,
            allowedExtensions: [.openPlaylist,.savePlaylist].contains(purpose) ? PlaylistFormat.allCases.map(\.fileExtension) : [],
            shaderPresets: purpose == .shaderStack ? MPVShaderLibrary.presets : [],
            currentText: [.renameAlbum,.deleteAlbum].contains(purpose) ? playlistServices?.library.playlists.first(where: { $0.id == selectedAlbumProvider?() })?.name : nil,
            rangeSettings: rangeServices?.settings(), abPresets: rangeServices?.presets() ?? [],
            currentList: purpose == .shaderStack ? videoService?.preferences.preShaders ?? [] : [],
            currentLevels: purpose == .shaderStack ? Dictionary((videoService?.preferences.preShaders ?? []).compactMap { id in videoService?.sharpenLevel(of: id).map { (id, $0) } }, uniquingKeysWith: { first, _ in first }) : [:])
        let selectedAlbum = selectedAlbumProvider?()
        let selectedItems = selectionProvider?() ?? []
        guard let value = try await inputHandler(request) else { return }
        try Task.checkCancellation()
        guard identity == (mediaIdentity?() ?? c.model.media?.sourceURL?.absoluteString) else { throw CancellationError() }
        if purpose == .subtitleTiming {
            guard subtitle == c.model.selectedTracks[.subtitle], subtitleIdentity == subtitleSelectionIdentity?() else { throw CancellationError() }
        }
        func urls(_ value: CommandInputValue) throws -> [URL] {
            guard case .urls(let values) = value, !values.isEmpty, values.count <= 10000,
                  values.allSatisfy(\.isFileURL) else { throw invalidInput() }
            return values
        }
        switch purpose {
        case .framePresets, .saveSubtitle, .equalizerPresetName, .chooseFolder, .captureDevice, .shutdownTask, .renameFile, .confirmAction:
            throw invalidInput()     // handled by area actions (video./subtitle./audio.)
        case .subtitleTiming:
            guard let subtitleEditingServices, case .subtitleTiming(let adjustment, let destination, let loadResult) = value else { throw invalidInput() }
            _ = try await subtitleEditingServices.exportTiming(adjustment: adjustment, destination: destination, loadResult: loadResult)
        case .mergeTimeline:
            guard let timelineServices, case .timeline(let segments, let title) = value else { throw invalidInput() }
            _ = try await timelineServices.open(segments, title: title)
        case .skipSettings:
            guard let rangeServices, case .ranges(let settings) = value else { throw invalidInput() }
            try rangeServices.updateSettings(settings)
        case .introSeconds, .outroSeconds:
            guard let rangeServices, case .number(let seconds) = value, seconds.isFinite, seconds >= 0 else { throw invalidInput() }
            var settings = rangeServices.settings()
            if purpose == .introSeconds { settings.introSeconds = seconds } else { settings.outroSeconds = seconds }
            try rangeServices.updateSettings(settings)
        case .editABPresets:
            guard let rangeServices, case .abPresets(let presets) = value else { throw invalidInput() }
            try rangeServices.replaceABPresets(presets)
        case .saveABPreset:
            guard let rangeServices, case .text(let title) = value, let a = c.model.abLoop.start, let b = c.model.abLoop.end else { throw invalidInput() }
            try rangeServices.saveABPreset(.init(title: title, start: a, end: b))
        case .applyABPreset:
            guard let rangeServices, case .abPresetID(let id) = value else { throw invalidInput() }
            _ = try await rangeServices.applyABPreset(id)
        case .recordVideo, .recordAudio, .recordPackets:
            guard let captureServices, case .recording(let request) = value,
                  purpose == .recordVideo && request.format == .mp4 || purpose == .recordAudio && [.audioM4A,.audioWAV].contains(request.format) || purpose == .recordPackets && request.format == .nativePackets else { throw invalidInput() }
            try await captureServices.startRecording(request)
        case .saveSnapshot, .saveDisplaySnapshot:
            guard let captureServices, case .snapshot(let request) = value, request.renderedDisplay == (purpose == .saveDisplaySnapshot) else { throw invalidInput() }
            _ = try await captureServices.snapshot(request)
        case .exportFrames:
            guard let captureServices, case .frames(let request) = value else { throw invalidInput() }
            _ = try await captureServices.exportFrames(request)
        case .openFiles: try await openAfterHandOff(.init(source: .files(try urls(value))), on: c)
        case .openFolder: try await openAfterHandOff(.init(source: .folder(try urls(value)[0])), on: c)
        case .openPlaylist: try await openAfterHandOff(.init(source: .playlist(try urls(value)[0])), on: c)
        case .appendFiles: try await openAfterHandOff(.init(source: .files(try urls(value)), appendToPlaylist: true), on: c)
        case .appendFolder: try await openAfterHandOff(.init(source: .folder(try urls(value)[0]), appendToPlaylist: true), on: c)
        case .openURL, .appendURL:
            guard case .text(let text) = value, text.utf8.count <= 16384 else { throw invalidInput() }
            // A magnet link (or, with the cloud mode, a share link) is handed off; one that is not valid is refused with its own message.
            if let handoffHandler {
                let items = HandoffRecogniser.recognise(in: text, cloudAvailable: handoffCloudAvailable?(text) ?? false)
                if !items.isEmpty { handoffHandler(items); return }
                if HandoffRecogniser.mentionsMagnet(in: text) { throw FlayerError(category: .unsupportedFormat, message: FL("这不是有效的磁力链接")) }
            }
            guard let url = Self.addressOrURL(from: text),
                  ["https","http","rtsp","rtmp","rtmps","srt","udp","rtp"].contains(url.scheme?.lowercased() ?? ""),
                  url.user == nil, url.password == nil else { throw invalidInput() }
            try await openAfterHandOff(.init(source: .url(url), appendToPlaylist: purpose == .appendURL), on: c)
        case .savePlaylist:
            guard case .destination(let destination, let overwrite) = value, let service = playlistServices else { throw invalidInput() }
            try service.export(to: destination, allowOverwrite: overwrite)
        case .loadSubtitle, .loadSecondarySubtitle, .loadAudio:
            let file = try urls(value)[0]
            if purpose == .loadSecondarySubtitle {
                guard let secondarySubtitleLoader else { throw invalidInput() }
                try await secondarySubtitleLoader(file)
            } else { try await c.addExternalTrack(file, kind: purpose == .loadAudio ? .audio : .subtitle) }
        case .aspectRatio, .subtitleDelay, .audioDelay, .seekTime:
            guard case .number(let number) = value, number.isFinite else { throw invalidInput() }
            switch purpose {
            case .aspectRatio:
                guard number > 0 && number <= 10 else { throw invalidInput() }
                var adjusted = readVideoAdjustments?() ?? video; adjusted.aspectRatio = number
                c.setVideoAdjustments(adjusted)
            case .subtitleDelay: c.setSubtitleDelay(number)
            case .audioDelay: c.setAudioDelay(number)
            default: guard number >= 0 else { throw invalidInput() }; c.seek(.absolute(number))
            }
        case .shaderStack:
            switch value {
            case .shaderPreset(let preset): c.setShaderPreset(preset)
            case .shaderChain(let preset, let levels):
                for (id, level) in levels { videoService?.setSharpenLevel(level, for: id) }
                c.setShaderPreset(preset)
            default: throw invalidInput()
            }
        case .createAlbum:
            guard case .text(let name) = value, let service = playlistServices else { throw invalidInput() }
            try service.createAlbum(name:name)
        case .renameAlbum:
            guard case .text(let name) = value, let service = playlistServices, let selectedAlbum else { throw invalidInput() }
            try service.renameAlbum(id:selectedAlbum,name:name)
        case .deleteAlbum:
            guard case .confirmation(let confirmed) = value, let service = playlistServices, let selectedAlbum else { throw invalidInput() }
            if confirmed { service.library.deletePlaylist(id:selectedAlbum) }
        case .renamePlaylistItems:
            guard case .text(let title) = value, title.count <= 500, let service = playlistServices else { throw invalidInput() }
            service.playlist.setTitle(title,for:selectedItems)
        case .appendText:
            guard case .text(let text) = value, text.utf8.count <= 65536, let service = playlistServices else { throw invalidInput() }
            // Magnet and share links go to another application; only the other lines are queued.
            let split = try handingOffLines(of: text)
            if split.handedOff && split.rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
            guard service.playlist.handleDroppedText(split.rest, afterCurrent: false) || split.handedOff else { throw invalidInput() }
        }
    }
}
