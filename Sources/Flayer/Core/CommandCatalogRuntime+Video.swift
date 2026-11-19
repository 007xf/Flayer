import AppKit
import Foundation

/// "video." catalog actions. Mapping data: the catalog action maps (development files, not part of the public source).
/// State and native application live in `FlayerVideoCommandService`.
extension CommandCatalogRuntime {
    func performVideoAction(_ action: CommandCatalog.Action, controller c: any FlayerPlayerControlling) throws -> Bool {
        guard let service = videoService else { report(.init(category: .engineUnavailable, message: FL("画面命令服务尚未连接"))); return true }
        let p = action.parameter ?? ""
        switch action.name {
        case "video.visualization":
            service.update { $0.visualization.toggle() }
            launch { _ in try await service.applyVisualization() }
        case "video.albumArt":
            service.update { $0.albumArt.toggle() }
            launch { _ in try await service.applyVisualization() }
        case "video.renderer":
            launch { _ in try await service.setNullRenderer(p == "null") }
        case "video.shaders":
            switch p {
            // Any edit of the user's stacks puts picture effects in custom mode, so the stacks apply.
            case "preToggle": service.pictureEffects.userEditedShaderChain(); service.update { $0.preShadersEnabled.toggle() }
            case "preOff": service.pictureEffects.userEditedShaderChain(); service.update { $0.preShadersEnabled = false }
            case "preOn": service.pictureEffects.userEditedShaderChain(); service.update { $0.preShadersEnabled = true }
            case "postToggle": service.pictureEffects.userEditedShaderChain(); service.update { $0.postShadersEnabled.toggle() }
            case "postOff": service.pictureEffects.userEditedShaderChain(); service.update { $0.postShadersEnabled = false }
            case "postOn": service.pictureEffects.userEditedShaderChain(); service.update { $0.postShadersEnabled = true }
            case "preEdit", "postEdit":
                guard let inputHandler else { throw invalidVideoInput() }
                let pre = p == "preEdit"
                launch { _ in
                    let stack = pre ? service.preferences.preShaders : service.preferences.postShaders
                    let levels = Dictionary(stack.compactMap { id in service.sharpenLevel(of: id).map { (id, $0) } }, uniquingKeysWith: { first, _ in first })
                    guard let value = try await inputHandler(.init(.shaderStack, shaderPresets: MPVShaderLibrary.presets,
                                                                   currentText: pre ? FL("缩放前着色器") : FL("缩放后着色器"), currentList: stack,
                                                                   currentLevels: levels)) else { return }
                    let preset: FlayerShaderPreset?
                    switch value {
                    case .shaderPreset(let chosen): preset = chosen
                    case .shaderChain(let chosen, let chosenLevels):
                        preset = chosen
                        for (id, level) in chosenLevels { service.setSharpenLevel(level, for: id) }
                    default: return
                    }
                    service.pictureEffects.userEditedShaderChain()
                    service.update {
                        if pre { $0.preShaders = preset?.shaderIDs ?? []; $0.preShadersEnabled = true }
                        else { $0.postShaders = preset?.shaderIDs ?? []; $0.postShadersEnabled = true }
                    }
                    try await service.applyShaders()
                }
                return true
            case "reload":
                launch { _ in try await service.applyShaders(reload: true) }
                notify(FL("已重新载入着色器文件"))
                return true
            case "folder":
                let folder = shaderFolderOverride ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
                    .appendingPathComponent("Flayer/Shaders", isDirectory: true)
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                NSWorkspace.shared.open(folder)
                return true
            default: return false
            }
            launch { _ in try await service.applyShaders() }
        case "video.icc":
            let on = mpvServices?.cached("icc-profile-auto") != "yes"
            launch { [weak self] _ in try await self?.mpvServices?.set("icc-profile-auto", flag: on) }
        case "video.hdrPQ":
            let on = !service.preferences.hdrPQCorrection
            launch { _ in try await service.setHDRPQCorrection(on) }
        case "video.stereoMode":
            service.update { $0.stereoMode = FlayerVideoCommandService.StereoMode(rawValue: p) ?? .off }
            launch { _ in try await service.applyStereo() }
        case "video.stereoInput":
            service.update { $0.stereoInput = FlayerVideoCommandService.StereoInput(rawValue: p) ?? .sbs; $0.stereoFromFileName = false }
            launch { _ in try await service.applyStereo() }
        case "video.stereoOption":
            service.update {
                switch p {
                case "full": $0.stereoFullResolution.toggle()
                case "swap": $0.stereoSwap.toggle()
                default: $0.stereoFromFileName.toggle()
                }
            }
            launch { _ in try await service.applyStereo() }
        case "video.stereoOutput":
            guard let index = action.number.map(Int.init), FlayerVideoCommandService.stereoOutputs.indices.contains(index) else { return false }
            service.update { $0.stereoOutput = index }
            launch { _ in try await service.applyStereo() }
        case "video.stereoRight":
            service.update { prefs in
                let step = 2
                switch p {
                case "up": prefs.rightImageOffset[1] -= step
                case "down": prefs.rightImageOffset[1] += step
                case "left": prefs.rightImageOffset[0] -= step
                case "right": prefs.rightImageOffset[0] += step
                default: prefs.rightImageOffset = [0, 0]
                }
                prefs.rightImageOffset = prefs.rightImageOffset.map { min(max($0, -200), 200) }
            }
            launch { _ in try await service.applyStereo() }
        case "video.stereoSubtitle":
            service.update { prefs in
                switch p {
                case "off": prefs.subtitleStereo = .off; prefs.subtitleStereoFromFileName = false
                case "sbs": prefs.subtitleStereo = .sbs; prefs.subtitleStereoFromFileName = false
                case "tab": prefs.subtitleStereo = .tab; prefs.subtitleStereoFromFileName = false
                case "scaleAfter": prefs.subtitleScaleAfter = true
                case "scaleBefore": prefs.subtitleScaleAfter = false
                case "up": prefs.subtitleLift += 4
                case "down": prefs.subtitleLift -= 4
                case "left": prefs.subtitleDepth -= 2
                case "right": prefs.subtitleDepth += 2
                case "reset": prefs.subtitleLift = 0; prefs.subtitleDepth = 0
                default: prefs.subtitleStereoFromFileName.toggle()
                }
            }
            launch { _ in try await service.applyStereo() }
        case "video.imageGate":
            service.update { prefs in
                if p == "cycle" {
                    let order: [FlayerVideoCommandService.ImageGate] = [.always, .conditional, .never]
                    prefs.imageGate = order[((order.firstIndex(of: prefs.imageGate) ?? 0) + 1) % order.count]
                } else {
                    prefs.imageGate = FlayerVideoCommandService.ImageGate(rawValue: p) ?? .always
                }
            }
            launch { _ in try await service.applyImageFilters() }
            if p == "cycle" { notify(FL("图像处理滤镜：") + gateTitle(service.preferences.imageGate)) }
        case "video.resize":
            service.update { $0.resize = FlayerVideoCommandService.Resize(rawValue: p) ?? .none }
            launch { _ in try await service.applyResize() }
        case "video.cropStretch":
            launch { _ in try await service.applyCropStretch(p) }
        case "video.pixelUnits":
            service.update { $0.pixelUnits.toggle() }
        case "video.pan":
            launch { _ in
                try await service.adjustGeometry { g, sx, sy in
                    switch p {
                    case "left": g.panX -= sx
                    case "right": g.panX += sx
                    case "up": g.panY -= sy
                    case "down": g.panY += sy
                    case "center": g.panX = 0; g.panY = 0; g.scaleX = 1; g.scaleY = 1
                    default: g.panX = 0; g.panY = 0
                    }
                }
            }
        case "video.frameScale":
            launch { _ in
                try await service.adjustGeometry { g, sx, sy in
                    switch p {
                    case "wPlus": g.scaleX += sx
                    case "wMinus": g.scaleX -= sx
                    case "hPlus": g.scaleY += sy
                    default: g.scaleY -= sy
                    }
                }
            }
        case "video.framePreset":
            guard let inputHandler else { throw invalidVideoInput() }
            launch { _ in
                let names = service.preferences.framePresets.keys.sorted()
                guard let value = try await inputHandler(.init(.framePresets, presetNames: names)), case .text(let name) = value else { return }
                if service.preferences.framePresets[name] != nil { try await service.applyFramePreset(name) } else { service.saveFramePreset(name) }
            }
        case "video.bottomMargin":
            service.update { prefs in
                if p == "cycle" {
                    let next = (prefs.bottomMarginPercent / 5 + 1) * 5
                    prefs.bottomMarginPercent = next > 30 ? 0 : next
                } else if let value = Int(p) {
                    prefs.bottomMarginPercent = min(max(value, 0), 30)
                }
            }
            launch { _ in try await service.applyMargins() }
            if p == "cycle" { notify(FL("下边距 \(service.preferences.bottomMarginPercent)%")) }
        case "video.marginWithSubtitles":
            service.update { $0.bottomMarginOnlyWithSubtitles.toggle() }
            launch { _ in try await service.applyMargins() }
        case "video.screenMargin":
            let index = ["top": 0, "left": 1, "bottom": 2, "right": 3][String(p.dropLast())] ?? -1
            guard index >= 0 else { return false }
            service.update { $0.screenMargins[index] = min(max($0.screenMargins[index] + (p.hasSuffix("+") ? 0.01 : -0.01), 0), 0.4) }
            launch { _ in try await service.applyMargins() }
        case "video.marginFullscreenOnly":
            service.update { $0.screenMarginsFullscreenOnly.toggle() }
            launch { _ in try await service.applyMargins() }
        case "video.imageFilter":
            if p == "rotate" { service.toggleRotation(); return true }
            guard FlayerVideoCommandService.imageFilterOrder.contains(p) else { return false }
            service.update { prefs in
                if let index = prefs.imageFilters.firstIndex(of: p) { prefs.imageFilters.remove(at: index) } else { prefs.imageFilters.append(p) }
            }
            launch { _ in try await service.applyImageFilters() }
        case "video.autoRotate":
            let mode: FlayerVideoCommandService.AutoRotate = p == "270" ? .threeQuarter : .quarter
            service.update { $0.autoRotate = $0.autoRotate == mode ? .none : mode }
            try service.applyAutoRotate()
        case "video.keepAspect":
            service.update { $0.keepAspect = p != "stretch" }
            launch { _ in try await service.applyAspect() }
        case "video.keepAspectWindow":
            service.update { $0.keepAspectWindow.toggle() }
            launch { _ in try await service.applyAspect() }
        case "video.outputDevice":
            service.update { $0.outputDevice = FlayerVideoCommandService.OutputDevice(rawValue: p) ?? .auto }
            launch { _ in try await service.applyAspect() }
        case "video.forceSubtitleMargin":
            service.update { $0.forceSubtitleMargins.toggle() }
            launch { _ in try await service.applyMargins() }
        case "video.reserveSubtitle":
            service.update { prefs in
                if p == "always" { prefs.reserveWithoutSubtitles.toggle(); if prefs.reserveSubtitleLines == 0 { prefs.reserveSubtitleLines = 4 } }
                else {
                    let lines = p == "available" ? 4 : (Int(p) ?? 0)
                    prefs.reserveSubtitleLines = prefs.reserveSubtitleLines == lines ? 0 : lines
                }
            }
            launch { _ in try await service.applyMargins() }
        default:
            return false
        }
        return true
    }

    func videoActionState(_ action: CommandCatalog.Action, controller c: any FlayerPlayerControlling) -> FlayerCommandState? {
        guard let service = videoService else { return .init(isEnabled: false, disabledReason: FL("画面命令服务尚未连接")) }
        let p = action.parameter ?? ""
        let prefs = service.preferences
        let audioOnly = c.model.media?.isAudioOnly == true
        func state(_ checked: Bool, video: Bool = true, gpu: Bool = false) -> FlayerCommandState {
            if let blocked = mpvState(c, needsVideo: video, gpu: gpu) { return blocked }
            return .init(isEnabled: true, isChecked: checked)
        }
        switch action.name {
        case "video.visualization":
            if let blocked = mpvState(c) { return blocked }
            return .init(isEnabled: audioOnly, isChecked: prefs.visualization, disabledReason: audioOnly ? nil : FL("可视化用于纯音频文件"))
        case "video.albumArt": return state(prefs.albumArt, video: false)
        case "video.renderer": return state(p == "null" ? service.nullRenderer : !service.nullRenderer, video: false)
        case "video.shaders":
            // Outside custom mode the controller's list is what runs; the stored stacks are not, so none counts as on.
            let custom = !service.pictureEffects.isControlling
            switch p {
            case "preToggle", "preOn": return state(custom && prefs.preShadersEnabled && !prefs.preShaders.isEmpty, gpu: true)
            case "preOff": return state(!custom || !prefs.preShadersEnabled || prefs.preShaders.isEmpty, gpu: true)
            case "postToggle", "postOn": return state(custom && prefs.postShadersEnabled && !prefs.postShaders.isEmpty, gpu: true)
            case "postOff": return state(!custom || !prefs.postShadersEnabled || prefs.postShaders.isEmpty, gpu: true)
            case "folder": return .init(isEnabled: true)
            case "preEdit", "postEdit":
                if inputHandler == nil { return .init(isEnabled: false, disabledReason: FL("等待前端参数界面")) }
                return state(false, gpu: true)
            default: return state(false, gpu: true)
            }
        case "video.icc": return state(mpvServices?.cached("icc-profile-auto") == "yes", gpu: true)
        case "video.hdrPQ": return state(prefs.hdrPQCorrection, gpu: true)
        case "video.stereoMode": return state(prefs.stereoMode.rawValue == p)
        case "video.stereoInput": return state(!prefs.stereoFromFileName && prefs.stereoInput.rawValue == p)
        case "video.stereoOption":
            switch p {
            case "full": return state(prefs.stereoFullResolution)
            case "swap": return state(prefs.stereoSwap)
            default: return state(prefs.stereoFromFileName)
            }
        case "video.stereoOutput": return state(prefs.stereoOutput == action.number.map(Int.init))
        case "video.stereoRight": return state(p == "reset" && prefs.rightImageOffset == [0, 0])
        case "video.stereoSubtitle":
            switch p {
            case "off": return state(prefs.subtitleStereo == .off)
            case "sbs": return state(prefs.subtitleStereo == .sbs)
            case "tab": return state(prefs.subtitleStereo == .tab)
            case "scaleAfter": return state(prefs.subtitleScaleAfter)
            case "scaleBefore": return state(!prefs.subtitleScaleAfter)
            case "fromName": return state(prefs.subtitleStereoFromFileName)
            default: return state(false)
            }
        case "video.imageGate": return state(p != "cycle" && prefs.imageGate.rawValue == p)
        case "video.resize": return state(prefs.resize.rawValue == p)
        case "video.cropStretch": return state(prefs.cropStretch == p, gpu: true)
        case "video.pixelUnits": return state(prefs.pixelUnits)
        case "video.pan", "video.frameScale": return state(false, gpu: true)
        case "video.framePreset":
            if inputHandler == nil { return .init(isEnabled: false, disabledReason: FL("等待前端参数界面")) }
            return state(false, gpu: true)
        case "video.bottomMargin": return state(p != "cycle" && Int(p) == prefs.bottomMarginPercent)
        case "video.marginWithSubtitles": return state(prefs.bottomMarginOnlyWithSubtitles)
        case "video.screenMargin": return state(false)
        case "video.marginFullscreenOnly": return state(prefs.screenMarginsFullscreenOnly)
        case "video.imageFilter":
            if p == "rotate" { return state((readVideoAdjustments?().rotationDegrees ?? 0) == 90) }
            if p == "frameDouble", (c.model.media?.framesPerSecond ?? 0) > 60 {
                return .init(isEnabled: false, disabledReason: FL("源帧率已高于 60fps，无需倍帧"))
            }
            return state(prefs.imageFilters.contains(p))
        case "video.autoRotate": return state(prefs.autoRotate == (p == "270" ? .threeQuarter : .quarter))
        case "video.keepAspect": return state(p == "stretch" ? !prefs.keepAspect : prefs.keepAspect)
        case "video.keepAspectWindow": return state(prefs.keepAspectWindow)
        case "video.outputDevice": return state(prefs.outputDevice.rawValue == p)
        case "video.forceSubtitleMargin": return state(prefs.forceSubtitleMargins)
        case "video.reserveSubtitle":
            if p == "always" { return state(prefs.reserveWithoutSubtitles) }
            return state(prefs.reserveSubtitleLines == (p == "available" ? 4 : (Int(p) ?? -1)))
        default:
            return nil
        }
    }

    private func gateTitle(_ gate: FlayerVideoCommandService.ImageGate) -> String {
        switch gate {
        case .always: return FL("总是使用")
        case .conditional: return FL("根据条件使用（1080p 以下的 SDR 视频）")
        case .never: return FL("不使用")
        }
    }

    private func invalidVideoInput() -> FlayerError { .init(category: .internalError, message: FL("参数输入界面尚未连接")) }
}
