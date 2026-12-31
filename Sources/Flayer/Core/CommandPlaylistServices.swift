import Foundation

public enum CommandInputPurpose: String, Sendable {
    case openFiles, openFolder, openURL, openPlaylist, savePlaylist
    case appendFiles, appendFolder, appendURL
    case loadSubtitle, loadSecondarySubtitle, loadAudio
    case aspectRatio, subtitleDelay, audioDelay, seekTime, shaderStack
    case skipSettings, introSeconds, outroSeconds, editABPresets, saveABPreset, applyABPreset
    case recordVideo, recordAudio, recordPackets, saveSnapshot, saveDisplaySnapshot, exportFrames
    case createAlbum, renameAlbum, deleteAlbum, renamePlaylistItems, appendText
    case mergeTimeline
    case subtitleTiming
    case framePresets
    case saveSubtitle
    case equalizerPresetName
    case chooseFolder
    case captureDevice
    case shutdownTask
    case renameFile
    case confirmAction

    /// The chooser may stay open across an automatic advance. Queue and application
    /// edits survive it; a reply for the old film must never reach the new one.
    var requiresSameMediaAfterInput: Bool {
        switch self {
        case .openFiles, .openFolder, .openURL, .openPlaylist, .savePlaylist,
             .appendFiles, .appendFolder, .appendURL, .appendText, .createAlbum,
             .renameAlbum, .deleteAlbum, .renamePlaylistItems, .mergeTimeline, .shaderStack:
            false
        case .aspectRatio, .subtitleDelay, .audioDelay, .seekTime, .skipSettings,
             .introSeconds, .outroSeconds, .editABPresets, .saveABPreset, .applyABPreset,
             .loadSubtitle, .loadSecondarySubtitle, .loadAudio, .recordVideo, .recordAudio,
             .recordPackets, .saveSnapshot, .saveDisplaySnapshot, .exportFrames, .subtitleTiming:
            true
        // Area actions implement their own prompts. A misrouted reply never follows a film change.
        case .framePresets, .saveSubtitle, .equalizerPresetName, .chooseFolder,
             .captureDevice, .shutdownTask, .renameFile, .confirmAction:
            true
        }
    }
}

/// 关机设置: run an action at a time of day or after a period without input.
public struct FlayerShutdownTask: Sendable, Equatable {
    public enum Mode: String, Sendable { case at, idle, off }
    public var mode: Mode
    public var date: Date
    public var minutes: Int
    public var action: FlayerSystemCommandService.TimedAction
    public init(mode: Mode, date: Date, minutes: Int, action: FlayerSystemCommandService.TimedAction) {
        self.mode = mode; self.date = date; self.minutes = minutes; self.action = action
    }
}

/// The frontend supplies values only. It never receives a raw native command or
/// private CDN URL from this request, and cancelling a chooser returns nil.
public struct CommandInputRequest: Sendable {
    public let purpose: CommandInputPurpose
    public let currentNumber: Double?
    public let allowedExtensions: [String]
    public let shaderPresets: [FlayerShaderPreset]
    public let rangeSettings: PlaybackRangeSettings?
    public let abPresets: [PlaybackABPreset]
    public let currentText: String?
    /// Existing preset names (frame-position presets and similar named lists).
    public let presetNames: [String]
    /// The list being edited (the shader identifiers of a shader stack).
    public let currentList: [String]
    /// The sharpening level of each shader of the edited stack that has levels.
    public let currentLevels: [String: ShaderSharpenLevel]
    public init(_ purpose: CommandInputPurpose, currentNumber: Double? = nil,
                allowedExtensions: [String] = [], shaderPresets: [FlayerShaderPreset] = [], currentText: String? = nil, rangeSettings: PlaybackRangeSettings? = nil, abPresets: [PlaybackABPreset] = [],
                presetNames: [String] = [], currentList: [String] = [], currentLevels: [String: ShaderSharpenLevel] = [:]) {
        self.purpose = purpose; self.currentNumber = currentNumber
        self.allowedExtensions = allowedExtensions; self.shaderPresets = shaderPresets
        self.currentText = currentText; self.rangeSettings = rangeSettings; self.abPresets = abPresets
        self.presetNames = presetNames; self.currentList = currentList; self.currentLevels = currentLevels
    }
}

public enum CommandInputValue: Sendable {
    case urls([URL])
    case text(String)
    case number(Double)
    case destination(URL, allowOverwrite: Bool)
    case shaderPreset(FlayerShaderPreset?)
    /// A shader stack with the sharpening level chosen for its shaders.
    case shaderChain(FlayerShaderPreset?, levels: [String: ShaderSharpenLevel])
    case confirmation(Bool)
    case ranges(PlaybackRangeSettings)
    case abPresets([PlaybackABPreset])
    case abPresetID(UUID)
    case recording(PlaybackRecordingRequest)
    case snapshot(PlaybackSnapshotRequest)
    case frames(PlaybackFrameExportRequest)
    case timeline([PlaybackTimelineSegment], title: String)
    case subtitleTiming(SubtitleTimingAdjustment, destination: URL, loadResult: Bool)
    case shutdownTask(FlayerShutdownTask)
}

/// Explicit implementation dependency outside the frozen frontend contract.
/// The runtime does not downcast its player protocol to PlaybackCoordinator.
@MainActor
public final class CommandPlaylistServices {
    public let playlist: PlaylistStore
    public let library: MediaLibrary
    public let currentSource: () -> MediaSource?
    public private(set) var sortOrder: PlaylistSortOrder = .name
    public private(set) var ascending = true
    public init(playlist: PlaylistStore, library: MediaLibrary, currentSource: @escaping () -> MediaSource?) {
        self.playlist = playlist; self.library = library; self.currentSource = currentSource
    }
    public func sort(by order: PlaylistSortOrder? = nil, ascending: Bool? = nil) {
        if let order { sortOrder = order }; if let ascending { self.ascending = ascending }
        playlist.sort(by: sortOrder, ascending: self.ascending)
    }
    public var canGoNext: Bool { playlist.canGoNext }
    public var canGoPrevious: Bool { playlist.canGoPrevious }
    public func removeMissingLocalItems() {
        let invalid = Set(playlist.items.filter { $0.url.isFileURL && !FileManager.default.fileExists(atPath: $0.url.path) }.map(\.id))
        playlist.remove(ids: invalid)
    }
    /// Local formats supported by mpv (including Matroska/WebM) need a probe
    /// independent of AVFoundation. Remote identities and credentials never go
    /// to a child process; their metadata stays on the in-process AV path.
    public func measureDuration(for source: MediaSource) async throws -> Double {
        try Task.checkCancellation()
        if source.isLocalFile, let probe = BackendToolLocator.executable("ffprobe") {
            guard (try? source.url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                throw FlayerError(category: .unsupportedFormat, message: FL("时长探测需要可读取的普通媒体文件"))
            }
            let result = try await BackendProcess.run(executable: probe, arguments: ["-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", source.url.path], timeout: 30, outputLimit: 64 * 1024)
            guard result.status == 0, let duration = Double(String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)), duration.isFinite, duration > 0 else {
                throw FlayerError(category: .unsupportedFormat, message: FL("无法读取该媒体的有效时长"))
            }
            return duration
        }
        let duration = try await MediaProbe.metadata(for: source, network: NetworkSettings()).duration
        guard duration.isFinite, duration > 0 else { throw FlayerError(category: .unsupportedFormat, message: FL("无法读取该媒体的有效时长")) }
        return duration
    }
    public func createAlbum(name: String) throws {
        let name = try validName(name)
        guard !library.playlists.contains(where: { $0.name == name }) else {
            throw FlayerError(category: .permissionDenied, message: FL("该专辑名已存在，请选择新名称"))
        }
        let sources = playlist.items.compactMap(MediaPersistence.source)
        guard !sources.isEmpty else { throw FlayerError(category: .permissionDenied, message: FL("当前没有可持久保存的媒体项目")) }
        _ = try library.savePlaylist(name: name, sources: sources)
    }
    public func renameAlbum(id: Int64, name: String) throws {
        let name = try validName(name)
        guard library.playlists.contains(where: { $0.id == id }),
              !library.playlists.contains(where: { $0.id != id && $0.name == name }) else {
            throw FlayerError(category: .permissionDenied, message: FL("专辑已不存在或新名称与其它专辑重复"))
        }
        library.renamePlaylist(id:id,to:name)
        guard library.playlists.contains(where: { $0.id == id && $0.name == name }) else {
            throw FlayerError(category: .internalError, message: FL("未能保存专辑名称"))
        }
    }
    private func validName(_ name: String) throws -> String {
        let text = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 200,
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw FlayerError(category: .unsupportedFormat, message: FL("名称不能为空且须少于200个字符"))
        }
        return text
    }
    public func export(to destination: URL, allowOverwrite: Bool) throws {
        guard destination.isFileURL,
              PlaylistFormat(fileExtension: destination.pathExtension) != nil,
              destination.standardizedFileURL != playlist.storageURL.standardizedFileURL else {
            throw FlayerError(category: .permissionDenied, message: FL("请选择独立的播放列表文件，不能覆盖媒体或应用的列表存储"))
        }
        guard allowOverwrite || !FileManager.default.fileExists(atPath: destination.path) else {
            throw FlayerError(category: .permissionDenied, message: FL("目标播放列表已存在，请明确确认替换或选择新文件"))
        }
        let sources = playlist.items.compactMap(MediaPersistence.source)
        guard !sources.isEmpty else { throw FlayerError(category: .unsupportedFormat, message: FL("当前队列没有可安全保存的本地媒体或公开网页身份")) }
        let data = Data(PlaylistCodec.export(items: sources, format: PlaylistFormat(fileExtension: destination.pathExtension)!).utf8)
        if allowOverwrite { try data.write(to: destination, options: .atomic) }
        else { try data.write(to: destination, options: .withoutOverwriting) }
    }
}
