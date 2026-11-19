import Foundation

/// "audio." catalog actions. Mapping data: the catalog action maps (development files, not part of the public source).
extension CommandCatalogRuntime {
    func performAudioAction(_ action: CommandCatalog.Action, controller c: any FlayerPlayerControlling) throws -> Bool {
        guard let media = mediaService else { report(.init(category: .engineUnavailable, message: FL("声音命令服务尚未连接"))); return true }
        let p = action.parameter ?? ""
        switch action.name {
        case "audio.channels":
            let channels: AdvancedAudioChannels = p == "left" ? .leftToBoth : (p == "right" ? .rightToBoth : .stereo)
            launch { _ in try await media.setChannels(channels) }
        case "audio.settings":
            _ = interactionHandler?(.settings(.audio))
        case "audio.volumeMode":
            media.update { $0.controlsSystemVolume = p == "master" }
            notify(p == "master" ? FL("音量键现在调节系统主音量") : FL("音量键调节 Flayer 播放音量"))
        case "audio.systemVolume":
            switch p {
            case "mute":
                guard let muted = FlayerSystemVolume.isMuted, FlayerSystemVolume.setMuted(!muted) else { throw systemVolumeError() }
                notify(muted ? FL("系统已取消静音") : FL("系统已静音"))
            default:
                guard let volume = FlayerSystemVolume.volume else { throw systemVolumeError() }
                let next = min(max(volume + (p == "up" ? 0.05 : -0.05), 0), 1)
                guard FlayerSystemVolume.setVolume(next) else { throw systemVolumeError() }
                notify(FL("系统音量 \(Int((next * 100).rounded()))%"))
            }
        case "audio.appVolume":
            switch p {
            case "mute": c.setMuted(!c.model.isMuted)
            default:
                c.setVolume(min(max(c.model.volume + (p == "up" ? 0.05 : -0.05), 0), 2))
                if c.model.isMuted { c.setMuted(false) }
            }
        case "audio.downmixNormalize":
            media.update { $0.downmixNormalize.toggle() }
            let on = media.preferences.downmixNormalize
            launch { [weak self] _ in try await self?.mpvServices?.set("audio-normalize-downmix", flag: on) }
        case "audio.preamp":
            launch { [weak self] _ in
                guard let services = self?.mpvServices else { return }
                let current = await services.double("volume-gain") ?? 0
                let next = min(max(current + (p == "up" ? 1 : -1), -20), 20)
                try await services.set("volume-gain", number: next)
                self?.notify(FlayerL10n.decimal(FL("前级增益 %+.0f dB"), next))
            }
        case "audio.equalizerPreset":
            guard let name = media.cycleEqualizer() else { return true }
            notify(FL("均衡器预置：") + FlayerMediaCommandService.equalizerTitle(name))
        case "audio.equalizerEdit":
            switch p {
            case "add":
                guard let inputHandler else { throw invalidAudioInput() }
                launch { _ in
                    guard let value = try await inputHandler(.init(.equalizerPresetName, presetNames: media.equalizerPresetNames)),
                          case .text(let name) = value else { return }
                    media.saveEqualizer(named: name)
                }
            case "save":
                let name = media.equalizerSaveTarget
                media.saveEqualizer(named: name)
                notify(FL("已保存均衡器预置“\(FlayerMediaCommandService.equalizerTitle(name))”"))
            case "delete":
                if !media.deleteActiveEqualizer() { notify(FL("内置预置不能删除")) }
            default:
                media.resetEqualizer()
            }
        case "audio.syncPolicy":
            media.update { prefs in
                prefs.audioSyncPolicy = FlayerMediaCommandService.AudioSyncPolicy(rawValue: p) ?? .perFile
                prefs.savedAudioDelay = prefs.audioSyncPolicy == .perFile ? 0 : c.model.audioDelay
            }
        case "audio.fx":
            switch p {
            case "voiceRemoval": launch { _ in try await media.toggleVoiceRemoval() }
            case "swap": launch { _ in try await media.setChannels(.swapStereo) }
            default:
                guard FlayerMediaCommandService.audioFXOrder.contains(p) else { return false }
                media.update { prefs in
                    if let index = prefs.audioFX.firstIndex(of: p) { prefs.audioFX.remove(at: index) } else { prefs.audioFX.append(p) }
                }
                launch { _ in try await media.applyAudioFX() }
            }
        case "audio.fxEnabled":
            media.update { $0.audioFXEnabled.toggle() }
            launch { _ in try await media.applyAudioFX() }
        default:
            return false
        }
        return true
    }

    func audioActionState(_ action: CommandCatalog.Action, controller c: any FlayerPlayerControlling) -> FlayerCommandState? {
        guard let media = mediaService else { return .init(isEnabled: false, disabledReason: FL("声音命令服务尚未连接")) }
        let p = action.parameter ?? ""
        let advanced = advancedMediaServices?.audio
        let passthrough = readAudioSettings?().passthrough == true
        func dsp(_ checked: Bool) -> FlayerCommandState {
            if let blocked = mpvState(c) { return blocked }
            if passthrough { return .init(isEnabled: false, disabledReason: FL("压缩音频直通时不能处理声音")) }
            return .init(isEnabled: true, isChecked: checked)
        }
        switch action.name {
        case "audio.channels":
            let target: AdvancedAudioChannels = p == "left" ? .leftToBoth : (p == "right" ? .rightToBoth : .stereo)
            return dsp(advanced?.channels == target || (p == "stereo" && advanced?.channels == .automatic))
        case "audio.settings": return .init(isEnabled: interactionHandler != nil)
        case "audio.volumeMode": return .init(isEnabled: true, isChecked: (p == "master") == media.preferences.controlsSystemVolume)
        case "audio.systemVolume":
            let available = FlayerSystemVolume.volume != nil || FlayerSystemVolume.isMuted != nil
            return .init(isEnabled: available, isChecked: p == "mute" && FlayerSystemVolume.isMuted == true,
                         disabledReason: available ? nil : FL("当前输出设备不支持软件音量控制"))
        case "audio.appVolume": return .init(isEnabled: c.model.media != nil, isChecked: p == "mute" && c.model.isMuted, disabledReason: FL("请先打开媒体"))
        case "audio.downmixNormalize": return dsp(media.preferences.downmixNormalize)
        case "audio.preamp": return dsp(false)
        case "audio.equalizerPreset": return dsp(false)
        case "audio.equalizerEdit":
            if p == "add", inputHandler == nil { return .init(isEnabled: false, disabledReason: FL("等待前端参数界面")) }
            if p == "delete" {
                let custom = media.preferences.activeEqualizer.map { media.preferences.customEqualizers[$0] != nil } ?? false
                return .init(isEnabled: custom, disabledReason: custom ? nil : FL("当前预置是内置预置"))
            }
            return dsp(false)
        case "audio.syncPolicy": return .init(isEnabled: true, isChecked: media.preferences.audioSyncPolicy.rawValue == p)
        case "audio.fx":
            switch p {
            case "voiceRemoval": return dsp(advanced?.cancelCenter == true)
            case "swap": return dsp(advanced?.channels == .swapStereo)
            default: return dsp(media.preferences.audioFX.contains(p) && media.preferences.audioFXEnabled)
            }
        case "audio.fxEnabled": return dsp(media.preferences.audioFXEnabled)
        default: return nil
        }
    }

    private func systemVolumeError() -> FlayerError { .init(category: .unsupportedFormat, message: FL("当前输出设备不支持软件调节系统音量")) }
    private func invalidAudioInput() -> FlayerError { .init(category: .internalError, message: FL("参数输入界面尚未连接")) }
}
