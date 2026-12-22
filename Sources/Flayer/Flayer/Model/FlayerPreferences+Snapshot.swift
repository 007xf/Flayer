import Foundation

extension FlayerPreferencesStore {
    /// Captures values the player changed outside the settings window (volume, inspector audio/subtitle edits).
    func captureRuntimeState() {
        guard let session else { return }
        var p = value
        if p.rememberVolume { p.lastVolume = session.model.volume }
        p.audio = session.controller.currentAudioSettings
        p.subtitleStyle = session.model.subtitleStyle
        value = p
    }

    // MARK: Import / export / reset

    func export(to url: URL) throws {
        // The stack can change from the inspector, menus or the chain editor; export what is in use
        // (a custom chain has no preset id and exports as none).
        var exported = value
        exported.audio.outputDeviceUID = nil
        if let video = session?.controller.commandRuntime?.videoService?.preferences {
            let stack = video.preShadersEnabled ? video.preShaders : []
            exported.shaderPresetID = stack.isEmpty ? nil : MPVShaderLibrary.presets.first { $0.shaderIDs == stack }?.id
        }
        let data = try FlayerPreferencesPersistence.encoded(exported)
        guard var portable = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CocoaError(.coderInvalidValue)
        }
        for key in FlayerPreferences.nonportableKeys { portable.removeValue(forKey: key) }
        try FlayerPreferencesPersistence.writePrivate(try JSONSerialization.data(withJSONObject: portable, options: [.prettyPrinted, .sortedKeys]), to: url)
    }

    func importFile(_ url: URL) throws {
        let data = try Data(contentsOf: url)
        guard var incoming = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let local = try JSONSerialization.jsonObject(with: FlayerPreferencesPersistence.encoded(value)) as? [String: Any] else {
            throw CocoaError(.coderInvalidValue)
        }
        // Never let data-only preferences replace a binding, a local path or a grant.
        // A missing field also retains current state instead of resetting accounts.
        for key in FlayerPreferences.nonportableKeys { incoming[key] = local[key] }
        let merged = try JSONSerialization.data(withJSONObject: incoming)
        var imported = try JSONDecoder().decode(FlayerPreferences.self, from: merged)
        // A file can switch VOD off, but cannot stand in for local opt-in.
        if !value.vodEnabled { imported.vodEnabled = false }
        imported.cinema.autoRefreshOnOpen = value.cinema.autoRefreshOnOpen
        imported.onlinePosterMatching = value.onlinePosterMatching && imported.onlinePosterMatching
        imported.appUpdateWeeklyCheck = value.appUpdateWeeklyCheck && imported.appUpdateWeeklyCheck
        imported.cinema.onlineEnrichment = value.cinema.onlineEnrichment && imported.cinema.onlineEnrichment
        imported.audio.outputDeviceUID = value.audio.outputDeviceUID
        replace(with: imported)
    }

    func reset() {
        var fresh = FlayerPreferences()
        fresh.appUpdateLastCheck = value.appUpdateLastCheck
        fresh.appUpdateLastAnnouncedVersion = value.appUpdateLastAnnouncedVersion
        fresh.pictureEffects.migrated = true        // defaults are authoritative: smart selection
        replace(with: fresh)
    }
}
