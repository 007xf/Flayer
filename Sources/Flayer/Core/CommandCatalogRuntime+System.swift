import AppKit
import AVFoundation
import Foundation

/// "system." catalog actions. Mapping data: the catalog action maps (development files, not part of the public source).
extension CommandCatalogRuntime {
    func performSystemAction(_ action: CommandCatalog.Action, controller c: any FlayerPlayerControlling) throws -> Bool {
        guard let system = systemService else { report(.init(category: .engineUnavailable, message: FL("系统命令服务尚未连接"))); return true }
        let p = action.parameter ?? ""
        switch action.name {
        // 打开
        case "system.openRemote":
            guard let inputHandler else { throw systemInputMissing() }
            launch { c in
                guard let value = try await inputHandler(.init(.openURL, currentText: "ftp://")), case .text(let text) = value else { return }
                guard let url = Self.addressOrURL(from: text),
                      ["ftp", "ftps", "sftp", "dav", "davs", "http", "https"].contains(url.scheme?.lowercased() ?? "") else {
                    throw FlayerError(category: .unsupportedFormat, message: FL("请输入 ftp://、sftp://、dav://、davs:// 或 http(s):// 开头的地址"))
                }
                try await self.openAfterHandOff(.init(source: .url(url)), on: c)
            }
        case "system.openDevice":
            guard let inputHandler else { throw systemInputMissing() }
            let devices = p == "screen" ? Self.screenCaptureNames() : Self.cameraNames()
            guard !devices.isEmpty else { throw FlayerError(category: .fileNotFound, message: p == "screen" ? FL("没有可采集的屏幕") : FL("没有找到摄像头或采集设备")) }
            launch { c in
                let name: String
                if devices.count == 1 { name = devices[0] }
                else {
                    guard let value = try await inputHandler(.init(.captureDevice, currentText: p == "screen" ? FL("选择要采集的屏幕") : FL("选择摄像头或采集设备"),
                                                                   presetNames: devices)), case .text(let picked) = value else { return }
                    name = picked
                }
                guard let url = URL(string: "av://avfoundation:" + (name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name)) else { return }
                try await c.open(.init(source: .url(url)))
            }
        case "system.deviceSettings":
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")!)
        case "system.openBluray":
            guard let inputHandler else { throw systemInputMissing() }
            launch { c in
                if p == "mpls" {
                    guard let value = try await inputHandler(.init(.openPlaylist, allowedExtensions: ["mpls"])), case .urls(let urls) = value,
                          let file = urls.first else { return }
                    let number = Int(file.deletingPathExtension().lastPathComponent) ?? 0
                    let root = file.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                    guard let url = URL(string: "bd://mpls/\(number)/" + (root.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? root.path)) else { return }
                    try await c.open(.init(source: .url(url)))
                } else {
                    guard let value = try await inputHandler(.init(.chooseFolder, currentText: FL("选择蓝光光盘或包含 BDMV 的文件夹"))), case .urls(let urls) = value,
                          let folder = urls.first else { return }
                    guard let url = URL(string: "bd://longest/" + (folder.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? folder.path)) else { return }
                    try await c.open(.init(source: .url(url)))
                }
            }
        case "system.reloadSubtitle":
            launch { [weak self] _ in try await self?.mpvServices?.command(["sub-reload"]) }
        case "system.favoriteFolder":
            guard let folder = c.model.media?.sourceURL?.deletingLastPathComponent(), let library = playlistServices?.library else { return true }
            if !library.isFavorite(url: folder) { _ = try library.toggleFavoritePersisted(url: folder) }
            notify(FL("已把“\(folder.lastPathComponent)”加入收藏夹"))
        // 播放
        case "system.keyframeSeek":
            system.update { $0.keyframeSeek.toggle() }
            let on = system.preferences.keyframeSeek
            launch { [weak self] _ in try await self?.mpvServices?.set("hr-seek", on ? "no" : "default") }
        case "system.skipChapters":
            system.update { $0.skipChapters.toggle() }
            notify(system.preferences.skipChapters ? FL("将自动跳过片头、片尾、预告等章节") : FL("不再跳过章节"))
        case "system.abSubtitle":
            launch { [weak self] c in
                guard let services = self?.mpvServices else { return }
                guard let start = await services.double("sub-start"), let end = await services.double("sub-end"), end > start else {
                    self?.notify(FL("当前没有显示中的字幕")); return
                }
                c.setABLoop(.init(start: start, end: end))
                c.seek(.absolute(start))
            }
        case "system.abListInFolder":
            system.update { $0.abListInFolder.toggle() }
            if system.preferences.abListInFolder { try system.exportABList(); notify(FL("A-B 区段列表将保存在媒体所在文件夹")) }
        case "system.seamless":
            launch { _ in try await system.setSeamless(FlayerSystemCommandService.Seamless(rawValue: p) ?? .none) }
        case "system.screensaver":
            system.update { $0.preventScreensaver.toggle() }
        case "system.closeAtEnd":
            system.update { $0.closeAtEnd.toggle() }
        case "system.deleteAfterPlay":
            if system.preferences.deleteAfterPlay { system.update { $0.deleteAfterPlay = false }; return true }
            guard let inputHandler else { throw systemInputMissing() }
            launch { _ in
                guard let value = try await inputHandler(.init(.confirmAction, currentText: FL("播放完的文件和同名字幕会被移到废纸篓。确定开启“播放完删除相关文件”？"))),
                      case .confirmation(true) = value else { return }
                system.update { $0.deleteAfterPlay = true }
            }
        // 收尾处理
        case "system.finish":
            system.update { prefs in
                if p == "cycle" {
                    let order: [FlayerSystemCommandService.FinishAction] = [.none, .exitAfterCurrent, .exitAfterAll, .powerAfterCurrent, .powerAfterAll]
                    prefs.finishAction = order[((order.firstIndex(of: prefs.finishAction) ?? 0) + 1) % order.count]
                } else {
                    let target = FlayerSystemCommandService.FinishAction(rawValue: p) ?? .none
                    prefs.finishAction = prefs.finishAction == target ? .none : target
                }
            }
            notify(FL("收尾处理：") + finishTitle(system.preferences))
        case "system.powerAction":
            system.update { $0.powerAction = p == "shutdown" ? .shutdown : .sleep }
        case "system.rememberFinish":
            system.update { $0.rememberFinishAction.toggle() }
        case "system.timer":
            let configured = p == "at" ? system.preferences.timerAt != nil : true
            if p != "settings", configured {
                if p == "at" { system.setTimer(at: system.preferences.timerAt, enabled: !system.preferences.timerAtEnabled, action: system.preferences.timedAction) }
                else { system.setIdle(minutes: system.preferences.idleMinutes, enabled: !system.preferences.idleEnabled, action: system.preferences.timedAction) }
                notify(p == "at" ? system.timerTitle() : system.idleTitle())
                return true
            }
            guard let inputHandler else { throw systemInputMissing() }
            launch { _ in
                guard let value = try await inputHandler(.init(.shutdownTask, currentNumber: Double(system.preferences.idleMinutes))),
                      case .shutdownTask(let task) = value else { return }
                switch task.mode {
                case .at: system.setTimer(at: task.date, enabled: true, action: task.action)
                case .idle: system.setIdle(minutes: task.minutes, enabled: true, action: task.action)
                case .off: system.setTimer(at: nil, enabled: false, action: task.action); system.setIdle(minutes: task.minutes, enabled: false, action: task.action)
                }
            }
        case "system.similarFiles":
            let policy = SimilarFilesPolicy(rawValue: p) ?? .similar
            system.update { $0.similarFiles = policy }
            (c as? PlaybackCoordinator)?.configuration.similarFiles = policy
        case "system.copyName":
            guard let url = c.model.media?.sourceURL else { return true }
            let text: String
            switch p {
            case "name": text = url.isFileURL ? url.lastPathComponent : (url.host ?? url.absoluteString)
            case "folder": text = url.isFileURL ? url.deletingLastPathComponent().path : url.deletingLastPathComponent().absoluteString
            default: text = url.isFileURL ? url.path : url.absoluteString
            }
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
            notify(FL("已复制到剪贴板"))
        case "system.clearURLHistory":
            playlistServices?.library.clearURLHistory()
            NSDocumentController.shared.clearRecentDocuments(nil)
            notify(FL("已清空打开记录"))
        // 截图 / 录制目录
        case "system.captureFolder":
            let parts = p.split(separator: ":").map(String.init)
            guard parts.count == 2, let kind = FlayerSystemCommandService.CaptureKind(rawValue: parts[0]) else { return false }
            if parts[1] == "open" {
                let folder = system.captureFolder(kind)
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                NSWorkspace.shared.open(folder)
            } else if parts[1] == "playFolder" {
                system.update {
                    switch kind {
                    case .image: $0.imageInPlayFolder.toggle()
                    case .video: $0.videoInPlayFolder.toggle()
                    case .audio: $0.audioInPlayFolder.toggle()
                    }
                }
            } else {
                guard let inputHandler else { throw systemInputMissing() }
                launch { _ in
                    guard let value = try await inputHandler(.init(.chooseFolder, currentText: FL("选择保存位置"))), case .urls(let urls) = value, let folder = urls.first else { return }
                    system.setCaptureFolder(kind, folder)
                }
            }
        case "system.captureOption":
            system.update { prefs in
                switch p {
                case "dateTime": prefs.imageNameDateTime.toggle()
                case "playbackTime": prefs.imageNamePlaybackTime.toggle()
                case "subtitles": prefs.imageIncludeSubtitles.toggle()
                default: prefs.imageCorrectAspect.toggle()
                }
            }
        case "system.deleteLastCapture":
            if let url = try system.deleteLastCapture() { notify(FL("已把 \(url.lastPathComponent) 移到废纸篓")) } else { notify(FL("没有可删除的最近截图")) }
        // VapourSynth
        case "system.vapoursynth":
            switch p {
            case "folder":
                try? FileManager.default.createDirectory(at: FlayerSystemCommandService.vapoursynthFolder, withIntermediateDirectories: true)
                NSWorkspace.shared.open(FlayerSystemCommandService.vapoursynthFolder)
            case "toggle" where system.preferences.vapoursynthScript != nil:
                let on = !system.preferences.vapoursynthEnabled
                launch { _ in try await system.setVapoursynth(enabled: on, script: nil) }
            default:
                guard let inputHandler else { throw systemInputMissing() }
                launch { _ in
                    guard let value = try await inputHandler(.init(.openPlaylist, allowedExtensions: ["vpy"])), case .urls(let urls) = value, let script = urls.first else { return }
                    try await system.setVapoursynth(enabled: true, script: script)
                }
            }
        case "system.filterManager":
            _ = interactionHandler?(.settings(.engine))
        // 播放列表
        case "system.playlist":
            try performPlaylistSystem(p, system: system, controller: c)
        default:
            return false
        }
        return true
    }

    func systemActionState(_ action: CommandCatalog.Action, controller c: any FlayerPlayerControlling) -> FlayerCommandState? {
        guard let system = systemService else { return .init(isEnabled: false, disabledReason: FL("系统命令服务尚未连接")) }
        let p = action.parameter ?? ""
        let prefs = system.preferences
        let hasMedia = c.model.media != nil
        func needsInput(_ checked: Bool = false) -> FlayerCommandState {
            inputHandler == nil ? .init(isEnabled: false, disabledReason: FL("等待前端参数界面")) : .init(isEnabled: true, isChecked: checked)
        }
        func media(_ checked: Bool = false) -> FlayerCommandState { .init(isEnabled: hasMedia, isChecked: checked, disabledReason: hasMedia ? nil : FL("请先打开媒体")) }
        switch action.name {
        case "system.openRemote", "system.openBluray": return needsInput()
        case "system.openDevice":
            if p == "camera", Bundle.main.object(forInfoDictionaryKey: "NSCameraUsageDescription") == nil {
                return .init(isEnabled: false, disabledReason: FL("摄像头需要从打包好的 Flayer.app 启动（含相机权限说明）"))
            }
            return needsInput()
        case "system.deviceSettings", "system.filterManager", "system.clearURLHistory", "system.similarFiles", "system.powerAction", "system.rememberFinish":
            switch action.name {
            case "system.similarFiles": return .init(isEnabled: true, isChecked: prefs.similarFiles.rawValue == p)
            case "system.powerAction": return .init(isEnabled: true, isChecked: prefs.powerAction.rawValue == p)
            case "system.rememberFinish": return .init(isEnabled: true, isChecked: prefs.rememberFinishAction)
            default: return .init(isEnabled: true)
            }
        case "system.reloadSubtitle":
            if let blocked = mpvState(c) { return blocked }
            return .init(isEnabled: c.model.selectedTracks[.subtitle] != nil, disabledReason: FL("请先选择一条字幕"))
        case "system.favoriteFolder": return .init(isEnabled: c.model.media?.sourceURL?.isFileURL == true, disabledReason: FL("仅本地文件可以收藏所在文件夹"))
        case "system.keyframeSeek":
            if let blocked = mpvState(c) { return blocked }
            return .init(isEnabled: true, isChecked: prefs.keyframeSeek)
        case "system.skipChapters": return .init(isEnabled: true, isChecked: prefs.skipChapters)
        case "system.abSubtitle":
            if let blocked = mpvState(c) { return blocked }
            return .init(isEnabled: c.model.selectedTracks[.subtitle] != nil && c.model.capabilities.canSeek, disabledReason: FL("需要可定位的媒体和一条字幕"))
        case "system.abListInFolder": return .init(isEnabled: c.model.media?.sourceURL?.isFileURL == true || prefs.abListInFolder, isChecked: prefs.abListInFolder, disabledReason: FL("仅本地文件可以把列表存放在所在文件夹"))
        case "system.seamless": return .init(isEnabled: true, isChecked: prefs.seamless.rawValue == p)
        case "system.screensaver": return .init(isEnabled: true, isChecked: prefs.preventScreensaver)
        case "system.closeAtEnd": return .init(isEnabled: true, isChecked: prefs.closeAtEnd)
        case "system.deleteAfterPlay": return prefs.deleteAfterPlay ? .init(isEnabled: true, isChecked: true) : needsInput()
        case "system.finish": return .init(isEnabled: true, isChecked: p != "cycle" && prefs.finishAction.rawValue == p)
        case "system.timer":
            var state = p == "settings" ? needsInput() : .init(isEnabled: true, isChecked: p == "at" ? prefs.timerAtEnabled : prefs.idleEnabled)
            if p == "at" { state.title = system.timerTitle() } else if p == "idle" { state.title = system.idleTitle() }
            return state
        case "system.copyName": return media()
        case "system.captureFolder":
            let parts = p.split(separator: ":")
            guard parts.count == 2, let kind = FlayerSystemCommandService.CaptureKind(rawValue: String(parts[0])) else { return nil }
            if parts[1] == "playFolder" {
                let on: Bool
                switch kind { case .image: on = prefs.imageInPlayFolder; case .video: on = prefs.videoInPlayFolder; case .audio: on = prefs.audioInPlayFolder }
                return .init(isEnabled: true, isChecked: on)
            }
            return parts[1] == "choose" ? needsInput() : .init(isEnabled: true)
        case "system.captureOption":
            switch p {
            case "dateTime": return .init(isEnabled: true, isChecked: prefs.imageNameDateTime)
            case "playbackTime": return .init(isEnabled: true, isChecked: prefs.imageNamePlaybackTime)
            case "subtitles": return .init(isEnabled: true, isChecked: prefs.imageIncludeSubtitles)
            default: return .init(isEnabled: true, isChecked: prefs.imageCorrectAspect)
            }
        case "system.deleteLastCapture": return .init(isEnabled: system.lastCapture != nil, disabledReason: FL("本次运行还没有截图"))
        case "system.vapoursynth":
            if p == "toggle" {
                guard system.preferences.vapoursynthScript != nil else { return needsInput() }
                return .init(isEnabled: true, isChecked: prefs.vapoursynthEnabled)
            }
            return p == "folder" ? .init(isEnabled: true) : needsInput()
        case "system.playlist": return playlistSystemState(p, system: system, controller: c)
        default: return nil
        }
    }

    private func finishTitle(_ prefs: FlayerSystemCommandService.Preferences) -> String {
        let power = prefs.powerAction == .sleep ? FL("睡眠") : FL("关机")
        switch prefs.finishAction {
        case .none: return FL("不处理")
        case .exitAfterCurrent: return FL("播放完当前后退出")
        case .exitAfterAll: return FL("播放完全部后退出")
        case .powerAfterCurrent: return FL("播放完当前后\(power)")
        case .powerAfterAll: return FL("播放完全部后\(power)")
        }
    }

    // MARK: Playlist operations on the selection

    private func selectedSources() -> [MediaSource] {
        guard let playlist = playlistServices?.playlist else { return [] }
        let selected = selectionProvider?() ?? []
        let items = playlist.items.filter { selected.contains($0.id) }
        if !items.isEmpty { return items }
        return playlist.currentItem.map { [$0] } ?? []
    }

    private func performPlaylistSystem(_ p: String, system: FlayerSystemCommandService, controller c: any FlayerPlayerControlling) throws {
        guard let services = playlistServices else { throw FlayerError(category: .internalError, message: FL("播放列表服务尚未连接")) }
        let playlist = services.playlist
        switch p {
        case "playAlbum":
            guard let id = selectedAlbumProvider?() else { notify(FL("请先在简索中选择专辑")); return }
            let items = services.library.loadPlaylistItems(id: id)
            guard let first = items.first else { notify(FL("专辑为空")); return }
            playlist.load(sources: items)
            launch { c in try await c.open(.init(source: .url(first.url))) }
        case "albumFolder":
            let folder = services.library.databaseURL.deletingLastPathComponent()
            revealFiles([playlist.storageURL.standardizedFileURL.path.hasPrefix(folder.path) ? playlist.storageURL : folder])
        case "autosave":
            playlist.autosaveEnabled.toggle()
        case "enqueue":
            let items = selectedSources().filter { $0.id != playlist.currentItem?.id }
            system.enqueue(items.map(\.id))
            notify(FL("已加入播放队列（\(system.queue.count) 项）"))
        case "clearQueue":
            system.clearQueue(); notify(FL("播放队列已清空"))
        case "reveal":
            revealFiles(selectedSources().map(\.url).filter(\.isFileURL))
        case "rename":
            guard let item = selectedSources().first, item.url.isFileURL, let inputHandler else { notify(FL("请先选择一个本地文件")); return }
            launch { [weak self] _ in
                guard let value = try await inputHandler(.init(.renameFile, currentText: item.url.lastPathComponent)), case .text(let name) = value else { return }
                let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty, !clean.contains("/"), clean != item.url.lastPathComponent else { return }
                let target = item.url.deletingLastPathComponent().appendingPathComponent(clean)
                guard !FileManager.default.fileExists(atPath: target.path) else { throw FlayerError(category: .unsupportedFormat, message: FL("已存在同名文件")) }
                try FileManager.default.moveItem(at: item.url, to: target)
                if let index = playlist.items.firstIndex(where: { $0.id == item.id }) {
                    _ = playlist.remove(at: index)
                    playlist.add(contentsOf: [MediaSource(url: target)], at: index)
                }
                self?.notify(FL("已重命名为 \(clean)"))
            }
        case "copy":
            let urls = selectedSources().map(\.url)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects(urls as [NSURL])
            NSPasteboard.general.setString(urls.map { $0.isFileURL ? $0.path : $0.absoluteString }.joined(separator: "\n"), forType: .string)
            notify(FL("已复制 \(urls.count) 项"))
        case "paste":
            let objectURLs = (NSPasteboard.general.readObjects(forClasses: [NSURL.self]) as? [URL]) ?? []
            let pasted = NSPasteboard.general.string(forType: .string) ?? ""
            let sources = Self.pasteSources(objectURLs: objectURLs, text: pasted, cloudAvailable: handoffCloudAvailable?(pasted) ?? false)
            if !sources.handoffItems.isEmpty { handoffHandler?(sources.handoffItems) }
            else if sources.invalidMagnets > 0, sources.urls.isEmpty { notify(FL("这不是有效的磁力链接")) }
            guard !sources.urls.isEmpty else {
                if !sources.tookSomething { notify(FL("剪贴板中没有可添加的媒体")) }
                return
            }
            playlist.add(contentsOf: sources.urls.map { MediaSource(url: $0, kind: $0.isFileURL ? .file : .url) })
            notify(FL("已粘贴 \(sources.urls.count) 项"))
        case "delete", "deleteWithSubtitles":
            let items = selectedSources().filter(\.url.isFileURL)
            guard !items.isEmpty, let inputHandler else { notify(FL("请先选择本地文件")); return }
            let withSubtitles = p == "deleteWithSubtitles"
            launch { [weak self] c in
                let message = withSubtitles ? FL("将 \(items.count) 个文件及其同名字幕移到废纸篓？") : FL("将 \(items.count) 个文件移到废纸篓？")
                guard let value = try await inputHandler(.init(.confirmAction, currentText: message)), case .confirmation(true) = value else { return }
                if items.contains(where: { $0.url == c.model.media?.sourceURL }) { c.close() }
                var moved = 0
                for item in items {
                    let media = item.url
                    let related = withSubtitles ? await Task.detached(priority: .userInitiated) { FlayerSystemCommandService.relatedSubtitles(of: media) }.value : []
                    let urls = [media] + related
                    for url in urls where (try? FileManager.default.trashItem(at: url, resultingItemURL: nil)) != nil { moved += 1 }
                }
                playlist.remove(ids: Set(items.map(\.id)))
                self?.notify(FL("已移到废纸篓：\(moved) 个文件"))
            }
        case "durations":
            let targets = playlist.items.filter { playlist.duration(for: $0) == nil }
            launch { [weak self] _ in
                var found = 0, failed = 0
                for item in targets {
                    try Task.checkCancellation()
                    do {
                        let duration = try await services.measureDuration(for: item)
                        playlist.setKnownDuration(duration, for: item); found += 1
                    } catch is CancellationError { throw CancellationError() }
                    catch { failed += 1 }
                }
                guard failed == 0 || found > 0 else { throw FlayerError(category: .unsupportedFormat, message: FL("未能读取所选文件的有效时长")) }
                self?.notify(FL("已检测 \(found) 个文件的时长") + (failed > 0 ? FL("，\(failed) 个文件无法读取") : ""))
            }
        case "thumbnails":
            let items = selectedSources().filter(\.url.isFileURL)
            guard !items.isEmpty else { notify(FL("请先选择本地文件")); return }
            launch { [weak self] _ in
                guard let ffmpeg = BackendToolLocator.executable("ffmpeg") else { throw FlayerError(category: .engineUnavailable, message: FL("生成缩略图需要 FFmpeg")) }
                var outputs: [URL] = []
                for item in items {
                    let duration = try await services.measureDuration(for: item)
                    let folder = FileManager.default.isWritableFile(atPath: item.url.deletingLastPathComponent().path)
                        ? item.url.deletingLastPathComponent() : FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0]
                    let stem = item.url.deletingPathExtension().lastPathComponent + FL(" 缩略图")
                    var output = folder.appendingPathComponent(stem + ".jpg"), suffix = 2
                    while FileManager.default.fileExists(atPath: output.path) {
                        output = folder.appendingPathComponent("\(stem) (\(suffix)).jpg"); suffix += 1
                    }
                    let temporary = folder.appendingPathComponent(".Flayer-thumbnails-" + UUID().uuidString)
                    try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                    defer { try? FileManager.default.removeItem(at: temporary) }
                    let staging = temporary.appendingPathComponent("contact-sheet.jpg")
                    let fps = String(format: "%.6f", 16 / duration)
                    let result = try await BackendProcess.run(executable: ffmpeg, arguments: [
                        "-hide_banner", "-loglevel", "error", "-i", item.url.path, "-vf", "fps=\(fps),scale=320:-2,tile=4x4:padding=4:margin=4",
                        "-frames:v", "1", "-q:v", "3", staging.path], timeout: 300)
                    if result.status == 0 {
                        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staging.path)
                        try BackendFilePublication.moveExclusively(staging, to: output)
                        outputs.append(output)
                    }
                }
                guard !outputs.isEmpty else { throw FlayerError(category: .decoderFailure, message: FL("缩略图生成失败")) }
                self?.revealFiles(outputs)
                self?.notify(FL("已生成 \(outputs.count) 张缩略图拼图"))
            }
        default:
            throw FlayerError(category: .unsupportedFormat, message: FL("未知的播放列表操作"))
        }
    }

    private func playlistSystemState(_ p: String, system: FlayerSystemCommandService, controller c: any FlayerPlayerControlling) -> FlayerCommandState {
        guard let services = playlistServices else { return .init(isEnabled: false, disabledReason: FL("播放列表服务尚未连接")) }
        let playlist = services.playlist
        let selection = selectedSources()
        switch p {
        case "playAlbum": return .init(isEnabled: selectedAlbumProvider?() != nil, disabledReason: FL("请先在简索中选择专辑"))
        case "albumFolder", "paste": return .init(isEnabled: true)
        case "autosave": return .init(isEnabled: true, isChecked: playlist.autosaveEnabled)
        case "enqueue": return .init(isEnabled: !selection.isEmpty, disabledReason: FL("请先选择列表项目"))
        case "clearQueue": return .init(isEnabled: !system.queue.isEmpty, disabledReason: FL("播放队列为空"))
        case "reveal", "copy": return .init(isEnabled: !selection.isEmpty, disabledReason: FL("请先选择列表项目"))
        case "rename", "delete", "deleteWithSubtitles", "thumbnails":
            guard inputHandler != nil || p == "thumbnails" else { return .init(isEnabled: false, disabledReason: FL("等待前端参数界面")) }
            return .init(isEnabled: selection.contains { $0.url.isFileURL }, disabledReason: FL("请先选择本地文件"))
        case "durations": return .init(isEnabled: !playlist.items.isEmpty, disabledReason: FL("播放列表为空"))
        default: return .init(isEnabled: false, disabledReason: FL("未知的播放列表操作"))
        }
    }

    // MARK: Devices

    static func cameraNames() -> [String] {
        let session = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera, .deskViewCamera],
                                                       mediaType: .video, position: .unspecified)
        return session.devices.map(\.localizedName)
    }

    static func screenCaptureNames() -> [String] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        return (0..<Int(count)).map { "Capture screen \($0)" }
    }

    private func systemInputMissing() -> FlayerError { .init(category: .internalError, message: FL("参数输入界面尚未连接")) }
}

extension CommandCatalogRuntime {
    /// What the playlist's paste command takes from the pasteboard: the items to hand off, and the addresses and files to queue.
    /// Magnet links, share links (cloud mode) and `.torrent` files go to another application, as everywhere else
    /// (`HandoffRecogniser.split`); they are not queued, nor is the extraction code line that follows a share link. The same link
    /// often sits on the pasteboard as text and as a URL object: it is handed off once.
    static func pasteSources(objectURLs: [URL], text: String, cloudAvailable: Bool)
        -> (handoffItems: [HandoffItem], urls: [URL], invalidMagnets: Int, tookSomething: Bool) {
        let textSplit = HandoffRecogniser.split(text: text, cloudAvailable: cloudAvailable)
        let objectSplit = HandoffRecogniser.split(files: objectURLs, cloudAvailable: cloudAvailable)
        let textURLs = textSplit.rest.split(whereSeparator: \.isNewline).compactMap { line -> URL? in
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("/") { return URL(fileURLWithPath: text) }
            // A pasted sentence gives the web address it carries.
            if let address = LinkExtractor.target(of: text).addressURL { return address }
            return URL(string: text).flatMap { $0.scheme == nil ? nil : $0 }
        }
        let urls = (objectSplit.rest.isEmpty ? textURLs : objectSplit.rest).filter { !$0.isFileURL || PlaylistStore.isMediaFile($0) }
        return (HandoffRecogniser.uniqued(textSplit.items + objectSplit.items), urls,
                textSplit.invalidMagnetLines + objectSplit.invalidMagnets, textSplit.tookSomething || objectSplit.tookSomething)
    }
}
