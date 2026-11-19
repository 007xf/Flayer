import AppKit
import Foundation

/// "subtitle." catalog actions. Mapping data: the catalog action maps (development files, not part of the public source).
extension CommandCatalogRuntime {
    func performSubtitleAction(_ action: CommandCatalog.Action, controller c: any FlayerPlayerControlling) throws -> Bool {
        guard let media = mediaService, let video = videoService else { report(.init(category: .engineUnavailable, message: FL("字幕命令服务尚未连接"))); return true }
        let p = action.parameter ?? ""
        switch action.name {
        case "subtitle.fontRenderer":
            notify(FL("Flayer 使用 libass 渲染全部文本字幕（支持 ASS 特效与嵌入字体）"))
            _ = interactionHandler?(.settings(.subtitles))
        case "subtitle.bold":
            let on = mpvServices?.cached("sub-bold") != "yes"
            launch { [weak self] _ in try await self?.mpvServices?.set("sub-bold", flag: on) }
        case "subtitle.justify":
            launch { [weak self] _ in
                try await self?.mpvServices?.set("sub-justify", p)
                try await self?.mpvServices?.set("sub-ass-justify", flag: true)
            }
        case "subtitle.offset":
            media.update { $0.subtitleOffsetX = p == "reset" ? 0 : min(max($0.subtitleOffsetX + (p == "left" ? -10 : 10), -400), 400) }
            launch { _ in try await media.applySubtitleOffset() }
        case "subtitle.margin":
            let name = p.hasPrefix("h") ? "sub-margin-x" : "sub-margin-y"
            let delta = p.hasSuffix("+") ? 5.0 : -5.0
            launch { [weak self] _ in
                guard let services = self?.mpvServices else { return }
                let current = await services.double(name) ?? (name == "sub-margin-x" ? 25 : 22)
                // mpv's margin options are integers; the client DOUBLE setter
                // is rejected even for mathematically integral values.
                try await services.set(name, String(Int(min(max(current + delta, 0), 300))))
            }
        case "subtitle.keepSync":
            media.update { $0.keepSubtitleSync.toggle() }
            notify(media.preferences.keepSubtitleSync ? FL("下一个文件将保持当前字幕同步") : FL("打开新文件时重置字幕同步"))
        case "subtitle.fps":
            guard let target = action.number else { return false }
            let next: Double? = media.preferences.subtitleFPS == target ? nil : target
            launch { _ in try await media.applySubtitleFPS(next) }
        case "subtitle.save":
            launch { [weak self] _ in try await self?.saveSubtitle(mode: p, media: media) }
        case "subtitle.saveTranslation":
            media.update { $0.saveTranslation.toggle() }
        case "subtitle.copyCurrent":
            launch { [weak self] _ in
                guard let text = await media.currentSubtitleText() else { self?.notify(FL("当前没有显示中的字幕")); return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                self?.notify(FL("已复制当前字幕"))
            }
        case "subtitle.placement":
            video.update { prefs in
                switch p {
                case "bitmapOutside": prefs.bitmapSubtitlesOutside.toggle()
                case "textInside": prefs.textSubtitlesInside.toggle()
                default: prefs.subtitlesAtBottom.toggle()
                }
            }
            launch { _ in try await video.applyMargins() }
        case "subtitle.animations":
            // Composed with the subtitle style's override so turning animations back on restores "force".
            media.update { $0.assAnimations = !($0.assAnimations ?? true) }
            launch { _ in try await media.applyASSOverride() }
        case "subtitle.opaqueBox":
            let on = mpvServices?.cached("sub-border-style") != "opaque-box"
            launch { [weak self] _ in try await self?.mpvServices?.set("sub-border-style", on ? "opaque-box" : "outline-and-shadow") }
        default:
            return false
        }
        return true
    }

    func subtitleActionState(_ action: CommandCatalog.Action, controller c: any FlayerPlayerControlling) -> FlayerCommandState? {
        guard let media = mediaService, let video = videoService else { return .init(isEnabled: false, disabledReason: FL("字幕命令服务尚未连接")) }
        let p = action.parameter ?? ""
        let cached = mpvServices?.cached
        func state(_ checked: Bool = false, needsSubtitle: Bool = false) -> FlayerCommandState {
            if let blocked = mpvState(c) { return blocked }
            if needsSubtitle, c.model.selectedTracks[.subtitle] == nil { return .init(isEnabled: false, disabledReason: FL("请先选择一条字幕")) }
            return .init(isEnabled: true, isChecked: checked)
        }
        switch action.name {
        case "subtitle.fontRenderer": return .init(isEnabled: true)
        case "subtitle.bold": return state(cached?("sub-bold") == "yes")
        case "subtitle.justify": return state((cached?("sub-justify") ?? "auto") == p)
        case "subtitle.offset": return state(p == "reset" && media.preferences.subtitleOffsetX == 0)
        case "subtitle.margin": return state()
        case "subtitle.keepSync": return .init(isEnabled: true, isChecked: media.preferences.keepSubtitleSync)
        case "subtitle.fps":
            guard c.model.media?.framesPerSecond != nil else { return .init(isEnabled: false, disabledReason: FL("当前媒体没有帧率信息")) }
            return state(media.preferences.subtitleFPS == action.number, needsSubtitle: true)
        case "subtitle.save":
            if let blocked = mpvState(c) { return blocked }
            guard subtitleEditingServices?.canExportTiming == true else {
                return .init(isEnabled: false, disabledReason: subtitleEditingServices?.unavailableReason ?? FL("请先选择一条文本字幕"))
            }
            if p == "videoName", c.model.media?.sourceURL?.isFileURL != true { return .init(isEnabled: false, disabledReason: FL("仅本地视频可按影片名保存")) }
            if p == "as", inputHandler == nil { return .init(isEnabled: false, disabledReason: FL("等待前端参数界面")) }
            return .init(isEnabled: true)
        case "subtitle.saveTranslation": return .init(isEnabled: true, isChecked: media.preferences.saveTranslation)
        case "subtitle.copyCurrent": return state(needsSubtitle: true)
        case "subtitle.placement":
            switch p {
            case "bitmapOutside": return state(video.preferences.bitmapSubtitlesOutside)
            case "textInside": return state(video.preferences.textSubtitlesInside)
            default: return state(video.preferences.subtitlesAtBottom)
            }
        case "subtitle.animations": return state(media.preferences.assAnimations ?? true)
        case "subtitle.opaqueBox": return state(cached?("sub-border-style") == "opaque-box")
        default: return nil
        }
    }

    private func saveSubtitle(mode: String, media: FlayerMediaCommandService) async throws {
        let identity = mediaIdentity?() ?? controller?.model.media?.sourceURL?.absoluteString
        let track = controller?.model.selectedTracks[.subtitle]
        let selectionIdentity = subtitleSelectionIdentity?()
        func checkSelection() throws {
            try Task.checkCancellation()
            guard controller != nil,
                  identity == (mediaIdentity?() ?? controller?.model.media?.sourceURL?.absoluteString),
                  track == controller?.model.selectedTracks[.subtitle],
                  selectionIdentity == subtitleSelectionIdentity?() else { throw CancellationError() }
        }
        let destination: URL
        var replacement: FlayerMediaCommandService.SubtitleReplacement?
        switch mode {
        case "apply":
            guard let url = await media.suggestedSubtitleURL(nextToVideo: false) else { throw subtitleSaveError() }
            destination = url
        case "videoName":
            guard let url = await media.suggestedSubtitleURL(nextToVideo: true) else { throw subtitleSaveError() }
            destination = url
        default:
            guard let inputHandler, let suggestion = await media.suggestedSubtitleURL(nextToVideo: true) else { throw subtitleSaveError() }
            guard let value = try await inputHandler(.init(.saveSubtitle, allowedExtensions: [suggestion.pathExtension], currentText: suggestion.path)),
                  case .destination(let url, let confirmedOverwrite) = value else { return }
            try checkSelection()
            if confirmedOverwrite, FileManager.default.fileExists(atPath: url.path) { replacement = try media.confirmSubtitleReplacement(url) }
            destination = url
        }
        try checkSelection()
        let output = try await media.saveSubtitle(to: destination, bakeSync: mode == "apply", replacement: replacement, validateCommit: checkSelection)
        notify(mode == "apply" ? FL("已把同步写入 \(output.lastPathComponent) 并载入") : FL("字幕已保存：\(output.lastPathComponent)"))
    }

    private func subtitleSaveError() -> FlayerError { .init(category: .unsupportedFormat, message: FL("仅本地视频的文本字幕可以保存")) }
}
