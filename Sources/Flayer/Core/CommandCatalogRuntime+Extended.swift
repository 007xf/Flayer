import Foundation

/// Area dispatch for catalog actions added after the core runtime. Each area owns
/// action names with its own prefix ("video.", "audio.", "subtitle.", "system.",
/// "frontend.") and lives in its own file, so areas can evolve independently.
extension CommandCatalogRuntime {
    /// Returns false when no area recognises the action name.
    func performExtended(_ action: CommandCatalog.Action, command: FlayerCommandID,
                         controller c: any FlayerPlayerControlling) throws -> Bool {
        let name = action.name
        if name.hasPrefix("video.") { return try performVideoAction(action, controller: c) }
        if name.hasPrefix("audio.") { return try performAudioAction(action, controller: c) }
        if name.hasPrefix("subtitle.") { return try performSubtitleAction(action, controller: c) }
        if name.hasPrefix("system.") { return try performSystemAction(action, controller: c) }
        if name.hasPrefix("frontend.") {
            if interactionHandler?(.command(command)) != true {
                report(.init(category: .unsupportedFormat, message: FL("前端尚未接入此界面操作。")))
            }
            return true
        }
        return false
    }

    /// nil means "not an extended action"; the generic state rules then apply.
    func extendedState(_ action: CommandCatalog.Action, controller c: any FlayerPlayerControlling) -> FlayerCommandState? {
        let name = action.name
        if name.hasPrefix("video.") { return videoActionState(action, controller: c) }
        if name.hasPrefix("audio.") { return audioActionState(action, controller: c) }
        if name.hasPrefix("subtitle.") { return subtitleActionState(action, controller: c) }
        if name.hasPrefix("system.") { return systemActionState(action, controller: c) }
        if name.hasPrefix("frontend.") {
            let available = interactionHandler != nil
            return .init(isEnabled: available, disabledReason: available ? nil : FL("等待前端交互入口"))
        }
        return nil
    }

    /// Shared guard for actions that need a loaded mpv core.
    func mpvState(_ c: any FlayerPlayerControlling, needsVideo: Bool = false, gpu: Bool = false) -> FlayerCommandState? {
        guard let services = mpvServices, services.isAvailable else {
            return .init(isEnabled: false, disabledReason: mpvServices?.unavailableReason ?? FL("mpv 服务尚未连接"))
        }
        if gpu, !services.supportsGPU { return .init(isEnabled: false, disabledReason: FL("需要 mpv OpenGL 显示面")) }
        if needsVideo, c.model.media?.isAudioOnly == true { return .init(isEnabled: false, disabledReason: FL("纯音频媒体没有画面")) }
        return nil
    }
}
