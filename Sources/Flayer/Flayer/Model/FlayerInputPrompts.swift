import AppKit
import UniformTypeIdentifiers

/// Typed parameter prompts for CommandCatalogRuntime. Cancelling returns nil;
/// purposes without a finished editor throw an explicit error instead of guessing.
@MainActor
enum FlayerInputPrompts {
    /// A typed or pasted address is acceptable when it carries a web address (a shared sentence included) or has a scheme.
    static func hasAddress(_ text: String) -> Bool {
        // A magnet link is not an address to play (its tracker addresses must not pass for one).
        guard !HandoffRecogniser.mentionsMagnet(in: text) else { return false }
        switch LinkExtractor.target(of: text) {
        case .address: return true
        case .refused: return false
        case .other: return URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines))?.scheme != nil
        }
    }

    /// What the open-address field says about `text`, nil when it can be submitted. A valid magnet link can: it is handed off.
    static func addressProblem(_ text: String, remote: Bool) -> String? {
        if hasAddress(text) { return nil }
        if !remote, !HandoffRecogniser.recognise(in: text, cloudAvailable: false).isEmpty { return nil }
        // The remote-connection field takes addresses only; a magnet link (valid or not) there is not one, and is not called invalid.
        if HandoffRecogniser.mentionsMagnet(in: text) { return remote ? FL("请输入完整的网址（包含 https://）") : FL("这不是有效的磁力链接") }
        return FL("请输入完整的网址（包含 https://）")
    }

    static func value(for request: CommandInputRequest, window: NSWindow?, session: FlayerSession? = nil) async throws -> CommandInputValue? {
        FlayerUITestSupport.recordInput(request.purpose)
        defer { FlayerUITestSupport.recordInput(nil) }
        let model = session?.model
        let mediaName = model?.media?.sourceURL.map { $0.deletingPathExtension().lastPathComponent } ?? model?.media?.title ?? "Flayer"
        switch request.purpose {
        case .openFiles, .appendFiles, .loadSubtitle, .loadSecondarySubtitle, .loadAudio, .openPlaylist:
            return chooseFiles(multiple: [.openFiles, .appendFiles].contains(request.purpose),
                               extensions: request.allowedExtensions, message: message(request.purpose))
        case .openFolder, .appendFolder:
            return chooseFolder()
        case .openURL, .appendURL:
            let remote = request.currentText == "ftp://"
            return await text(window, title: remote ? FL("打开远程连接") : (request.purpose == .openURL ? FL("打开网址") : FL("添加网址到播放列表")),
                              message: remote ? FL("FTP、SFTP、WebDAV（dav:// / davs://）或 HTTP 地址，可包含用户名，例如 ftp://user@nas.local/影片/a.mkv") : FL("媒体地址、播放列表或视频 / 直播网页"),
                              symbol: remote ? "server.rack" : "link", placeholder: remote ? "ftp://" : "https://…", initial: "", validate: { Self.addressProblem($0, remote: remote) })
                .map { .text($0) }
        case .appendText:
            return await text(window, title: FL("添加到播放列表"), message: FL("每行一个路径或网址"), symbol: "text.badge.plus", initial: "").map { .text($0) }
        case .createAlbum:
            return await text(window, title: FL("新建专辑"), message: FL("专辑会保存当前播放列表"), symbol: "square.stack", placeholder: FL("专辑名称"), initial: "").map { .text($0) }
        case .renameAlbum:
            return await text(window, title: FL("重命名专辑"), message: FL("输入新的名称"), symbol: "square.stack", initial: request.currentText ?? "").map { .text($0) }
        case .renamePlaylistItems:
            return await text(window, title: FL("重命名"), message: FL("播放列表中显示的标题（不改动磁盘文件）"), symbol: "pencil", initial: request.currentText ?? "").map { .text($0) }
        case .saveABPreset:
            return await text(window, title: FL("保存 A-B 区间"), message: FL("为当前 A-B 循环区间命名"), symbol: "repeat", placeholder: FL("区间名称"), initial: "").map { .text($0) }
        case .deleteAlbum:
            return .confirmation(confirm(title: FL("删除专辑“\(request.currentText ?? "")”？"), info: FL("专辑中的文件不会被删除。")))
        case .aspectRatio:
            return await number(window, title: FL("自定义画面比例"), message: FL("宽高比，例如 2.35 或 16:9"), symbol: "aspectratio", current: request.currentNumber, ratio: true)
        case .subtitleDelay:
            return await number(window, title: FL("字幕延迟"), message: FL("单位：秒，可为负数（负数提前）"), symbol: "captions.bubble", current: request.currentNumber)
        case .audioDelay:
            return await number(window, title: FL("音频延迟"), message: FL("单位：秒，可为负数（负数提前）"), symbol: "waveform", current: request.currentNumber)
        case .seekTime:
            return await text(window, title: FL("跳转到时间"), message: FL("格式：时:分:秒，或直接输入秒数"), symbol: "clock",
                              initial: request.currentNumber.map(FlayerTimeField.format) ?? "",
                              validate: { FlayerTimeField.parse($0) == nil ? FL("时间格式不正确") : nil })
                .flatMap(FlayerTimeField.parse).map { .number($0) }
        case .introSeconds:
            return await number(window, title: FL("跳过片头"), message: FL("片头长度（秒）"), symbol: "forward.end.alt", current: request.currentNumber, nonNegative: true)
        case .outroSeconds:
            return await number(window, title: FL("跳过片尾"), message: FL("片尾长度（秒）"), symbol: "forward.end.alt", current: request.currentNumber, nonNegative: true)
        case .savePlaylist:
            return saveDestination(name: FL("播放列表"), extensions: request.allowedExtensions)
        case .shaderStack:
            let edit = await FlayerDialog.run(window: window, width: FlayerMetrics.dialogWideWidth) { finish in
                FlayerShaderChainDialog(title: request.currentText ?? FL("着色器链"), initial: request.currentList, levels: request.currentLevels,
                                        presets: request.shaderPresets, choices: MPVShaderLibrary.choices(), finish: finish)
            }
            guard let edit else { return nil }
            let ids = edit.ids
            let preset = request.shaderPresets.first { $0.shaderIDs == ids && !ids.isEmpty }
            if request.currentText != FL("缩放后着色器") {
                // Settings remember the pre-resize preset (exported with the settings file); a custom chain has none.
                FlayerPreferencesStore.shared.value.shaderPresetID = preset?.id
            }
            return .shaderChain(ids.isEmpty ? nil : preset ?? FlayerShaderPreset(id: "flayer.shaders.custom", name: FL("自定义着色器链"), shaderIDs: ids),
                                levels: edit.levels)
        case .applyABPreset:
            let presets = request.abPresets
            guard !presets.isEmpty else {
                _ = confirm(title: FL("还没有保存的 A-B 区间"), info: FL("先设置 A、B 点并保存区间。"))
                return nil
            }
            let index = await FlayerDialog.run(window: window) { finish in
                FlayerChoiceDialog(title: FL("应用 A-B 区间"), message: nil, symbol: "repeat",
                                   options: presets.map { "\($0.title)  \(FlayerFormat.time($0.start))–\(FlayerFormat.time($0.end))" }, finish: finish)
            }
            return index.map { .abPresetID(presets[$0].id) }
        case .editABPresets:
            let result = await FlayerDialog.run(window: window, width: FlayerMetrics.dialogWideWidth) { finish in
                FlayerABPresetsDialog(initial: request.abPresets, finish: finish)
            }
            return result.map { .abPresets($0) }
        case .skipSettings:
            let result = await FlayerDialog.run(window: window, width: FlayerMetrics.dialogWidth) { finish in
                FlayerSkipRangesDialog(initial: request.rangeSettings ?? PlaybackRangeSettings(), position: model?.position ?? 0, finish: finish)
            }
            return result.map { .ranges($0) }
        case .recordVideo, .recordAudio, .recordPackets:
            let system = session?.controller.commandRuntime?.systemService
            let folder = system?.captureFolder(request.purpose == .recordAudio ? .audio : .video) ?? captureFolder(kind: .moviesDirectory)
            let result = await FlayerDialog.run(window: window, width: FlayerMetrics.dialogWidth) { finish in
                FlayerRecordingDialog(purpose: request.purpose, baseName: mediaName, folder: folder, finish: finish)
            }
            return result.map { .recording($0) }
        case .saveSnapshot, .saveDisplaySnapshot:
            let system = session?.controller.commandRuntime?.systemService
            let folder = system?.captureFolder(.image) ?? captureFolder(kind: .picturesDirectory)
            let name = system?.captureFileName(extension: "png") ?? "\(mediaName) \(FlayerFormat.time(model?.position ?? 0).replacingOccurrences(of: ":", with: "-")).png"
            let result = await FlayerDialog.run(window: window, width: FlayerMetrics.dialogWidth) { finish in
                var dialog = FlayerSnapshotDialog(renderedDisplay: request.purpose == .saveDisplaySnapshot, fileName: name, folder: folder,
                                                  includeSubtitles: system?.preferences.imageIncludeSubtitles ?? true, finish: finish)
                dialog.correctAspect = system?.preferences.imageCorrectAspect ?? true
                return dialog
            }
            return result.map { .snapshot($0) }
        case .exportFrames:
            let folder = (session?.controller.commandRuntime?.systemService?.captureFolder(.image) ?? captureFolder(kind: .picturesDirectory))
                .appendingPathComponent(mediaName, isDirectory: true)
            let result = await FlayerDialog.run(window: window, width: FlayerMetrics.dialogWideWidth) { finish in
                FlayerFrameExportDialog(duration: model?.duration ?? 0, position: model?.position ?? 0, folder: folder, finish: finish)
            }
            return result.map { .frames($0) }
        case .mergeTimeline:
            let initial = session.map { s in s.controller.playlist.items.filter { s.ui.playlistSelection.contains($0.id) }.map(\.url).filter(\.isFileURL) } ?? []
            let result = await FlayerDialog.run(window: window, width: FlayerMetrics.dialogWideWidth) { finish in
                FlayerTimelineDialog(initial: initial, finish: finish)
            }
            return result.map { .timeline($0.0, title: $0.1) }
        case .chooseFolder:
            let panel = NSOpenPanel()
            panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
            panel.message = request.currentText ?? FL("选择文件夹")
            guard panel.runModal() == .OK, let url = panel.url else { return nil }
            return .urls([url])
        case .captureDevice:
            let names = request.presetNames
            let index = await FlayerDialog.run(window: window) { finish in
                FlayerChoiceDialog(title: request.currentText ?? FL("选择设备"), message: FL("首次使用时系统会询问摄像头或屏幕录制权限。"), symbol: "video",
                                   options: names, confirmTitle: FL("打开"), finish: finish)
            }
            return index.map { .text(names[$0]) }
        case .shutdownTask:
            let result = await FlayerDialog.run(window: window, width: FlayerMetrics.dialogWidth) { finish in
                FlayerShutdownTaskDialog(minutes: Int(request.currentNumber ?? 60), finish: finish)
            }
            return result.map { .shutdownTask($0) }
        case .renameFile:
            return await text(window, title: FL("重命名文件"), message: FL("修改磁盘上的文件名（扩展名请保留）"), symbol: "pencil", initial: request.currentText ?? "",
                              validate: { $0.contains("/") || $0.contains(":") ? FL("文件名不能包含 / 或 :") : nil }).map { .text($0) }
        case .confirmAction:
            return .confirmation(confirm(title: request.currentText ?? FL("确定执行这个操作？"), info: FL("此操作会影响磁盘上的文件。")))
        case .saveSubtitle:
            let panel = NSSavePanel()
            if let suggestion = request.currentText.map({ URL(fileURLWithPath: $0) }) {
                panel.directoryURL = suggestion.deletingLastPathComponent()
                panel.nameFieldStringValue = suggestion.lastPathComponent
            }
            panel.allowedContentTypes = request.allowedExtensions.compactMap { UTType(filenameExtension: $0) }
            panel.canCreateDirectories = true
            panel.message = FL("保存当前字幕（包含当前的字幕延迟与帧率调整）")
            guard panel.runModal() == .OK, let url = panel.url else { return nil }
            return .destination(url, allowOverwrite: true)
        case .equalizerPresetName:
            let existing = request.presetNames
            return await text(window, title: FL("保存均衡器预置"), message: FL("把当前均衡器设置保存为新的预置"), symbol: "slider.vertical.3",
                              placeholder: FL("预置名称"), initial: "",
                              validate: { FlayerMediaCommandService.equalizerNameConflict($0, existing: existing) }).map { .text($0) }
        case .framePresets:
            let names = request.presetNames
            return await FlayerDialog.run(window: window, width: FlayerMetrics.dialogWidth) { finish in
                FlayerNamedPresetDialog(title: FL("帧位预置"), message: FL("点按已保存的预置立即应用，或输入新名称保存当前帧位（缩放与偏移）。"),
                                        names: names, finish: finish)
            }.map { .text($0) }
        case .subtitleTiming:
            let ext = (try? await session?.controller.subtitleEditing.suggestedFileExtension()) ?? "srt"
            let folder = model?.media?.sourceURL.flatMap { $0.isFileURL ? $0.deletingLastPathComponent() : nil } ?? captureFolder(kind: .documentDirectory)
            let destination = folder.appendingPathComponent("\(mediaName).retimed.\(ext)")
            let result = await FlayerDialog.run(window: window, width: FlayerMetrics.dialogWideWidth) { finish in
                FlayerSubtitleTimingDialog(destination: destination, finish: finish)
            }
            return result.map { .subtitleTiming($0.0, destination: $0.1, loadResult: $0.2) }
        }
    }

    private static func captureFolder(kind: FileManager.SearchPathDirectory) -> URL {
        let folder = FileManager.default.urls(for: kind, in: .userDomainMask).first!.appendingPathComponent("Flayer", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private static func text(_ window: NSWindow?, title: String, message: String, symbol: String, placeholder: String = "", initial: String,
                             validate: @escaping (String) -> String? = { _ in nil }) async -> String? {
        await FlayerDialog.run(window: window) { finish in
            FlayerTextDialog(title: title, message: message, symbol: symbol, placeholder: placeholder, initial: initial, validate: validate, finish: finish)
        }
    }

    private static func number(_ window: NSWindow?, title: String, message: String, symbol: String, current: Double?,
                               ratio: Bool = false, nonNegative: Bool = false) async -> CommandInputValue? {
        let parse: (String) -> Double? = { raw in
            let text = raw.replacingOccurrences(of: "：", with: ":")  // l10n-ignore
            if ratio, text.contains(":") {
                let parts = text.split(separator: ":").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                return parts.count == 2 && parts[1] > 0 ? parts[0] / parts[1] : nil
            }
            guard let value = Double(text.trimmingCharacters(in: .whitespaces)), value.isFinite else { return nil }
            return value
        }
        let initial = current.map { String(format: "%g", $0) } ?? ""
        let result = await text(window, title: title, message: message, symbol: symbol, initial: initial, validate: { raw in
            guard let value = parse(raw) else { return FL("请输入数字") }
            if nonNegative && value < 0 { return FL("不能为负数") }
            if ratio && value <= 0 { return FL("比例必须大于 0") }
            return nil
        })
        return result.flatMap(parse).map { .number($0) }
    }

    private static func message(_ purpose: CommandInputPurpose) -> String {
        switch purpose {
        case .loadSubtitle: return FL("选择字幕文件")
        case .loadSecondarySubtitle: return FL("选择次字幕文件")
        case .loadAudio: return FL("选择外部音轨")
        case .openPlaylist: return FL("选择播放列表")
        default: return FL("选择媒体文件")
        }
    }

    private static func chooseFiles(multiple: Bool, extensions: [String], message: String) -> CommandInputValue? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = multiple
        panel.message = message
        let types = extensions.compactMap { UTType(filenameExtension: $0) }
        if !types.isEmpty { panel.allowedContentTypes = types }
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return nil }
        return .urls(panel.urls)
    }

    private static func chooseFolder() -> CommandInputValue? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return .urls([url])
    }

    private static func saveDestination(name: String, extensions: [String]) -> CommandInputValue? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name + (extensions.first.map { ".\($0)" } ?? "")
        let types = extensions.compactMap { UTType(filenameExtension: $0) }
        if !types.isEmpty { panel.allowedContentTypes = types }
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        // NSSavePanel already asked the user to confirm replacing an existing file.
        return .destination(url, allowOverwrite: true)
    }




    private static func confirm(title: String, info: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = info
        alert.addButton(withTitle: FL("确定"))
        alert.addButton(withTitle: FL("取消"))
        return alert.runModal() == .alertFirstButtonReturn
    }


}
