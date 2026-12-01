/// Availability of subtitle actions on the current playback item. Translating a
/// separately chosen subtitle file does not depend on these track actions.
public struct SubtitleActionAvailability: Equatable, Sendable {
    public struct Action: Equatable, Sendable {
        public let reason: String?
        public var isEnabled: Bool { reason == nil }
    }

    public let translate: Action
    public let browse: Action
    public let recognize: Action
    public let onlineSubtitles: Action
    public let export: Action
    public let translationTracks: [FlayerTrack]

    static var remoteEmbeddedTrackReason: String {
        FL("网络视频的内嵌字幕暂时不能导出，请先用 AI 识别或加载外挂字幕")
    }

    public init(stage: PlaybackItemState.Stage, tracks: [FlayerTrack], selectedTrack: FlayerTrackID?,
                sourceKind: PlaybackItemState.Kind?, isStillImage: Bool = false) {
        let stageReason: String?
        switch stage {
        case .none: stageReason = FL("请先播放一个媒体文件或视频。")
        case .resolving, .loading: stageReason = FL("正在载入，载入后可用")
        case .failed: stageReason = FL("媒体未能载入，无法使用")
        case .ready: stageReason = nil
        }

        let recognition: Action
        switch sourceKind {
        case .live: recognition = Action(reason: FL("直播不支持语音转写。"))
        case nil: recognition = Action(reason: FL("此媒体来源不支持语音转写。"))
        default: recognition = Action(reason: isStillImage ? FL("此媒体来源不支持语音转写。") : nil)
        }

        let localMediaReason = FL("请先播放一个本地视频文件")
        if let stageReason {
            let unavailable = Action(reason: stageReason)
            translate = unavailable
            browse = unavailable
            recognize = stage == .loading ? recognition : unavailable
            onlineSubtitles = stage == .none ? Action(reason: localMediaReason) : unavailable
            export = unavailable
            translationTracks = []
            return
        }

        recognize = recognition
        onlineSubtitles = Action(reason: sourceKind == .localFile ? nil : localMediaReason)
        let subtitles = tracks.filter { $0.id.kind == .subtitle }
        let embeddedReason: String?
        switch sourceKind {
        case .localFile: embeddedReason = nil
        case nil: embeddedReason = FL("请先打开包含文本字幕的本地媒体")
        default: embeddedReason = Self.remoteEmbeddedTrackReason
        }
        let eligible = subtitles.filter { (embeddedReason == nil || $0.isExternal) && Self.isTextCandidate($0) }
        translationTracks = eligible
        if !eligible.isEmpty {
            translate = Action(reason: nil)
        } else if let embeddedReason, subtitles.contains(where: { !$0.isExternal }) {
            translate = Action(reason: embeddedReason)
        } else {
            translate = Action(reason: FL("当前字幕轨不能导出；请选择文本字幕轨或本地字幕文件。"))
        }

        if let selected = subtitles.first(where: { $0.id == selectedTrack }) {
            if let embeddedReason, !selected.isExternal {
                browse = Action(reason: embeddedReason)
                export = Action(reason: embeddedReason)
            } else if !Self.isTextCandidate(selected) {
                browse = Action(reason: FL("这条字幕没有可读取的文本（图形字幕无法浏览）"))
                export = Action(reason: FL("该字幕轨是图像或不支持的格式，需要先转换为文本字幕"))
            } else {
                browse = Action(reason: nil)
                export = Action(reason: nil)
            }
        } else {
            browse = Action(reason: FL("请先选择一条文本字幕轨"))
            export = Action(reason: FL("请先选择可导出的文本字幕轨"))
        }
    }

    private static func isTextCandidate(_ track: FlayerTrack) -> Bool {
        guard let codec = track.codec?.lowercased() else { return true }
        return !["hdmv_pgs_subtitle", "dvd_subtitle", "dvb_subtitle", "xsub", "pgs", "vobsub"].contains(codec)
    }
}

extension PlaybackCoordinator {
    public var subtitleActionAvailability: SubtitleActionAvailability {
        SubtitleActionAvailability(stage: item.stage, tracks: model.tracks, selectedTrack: model.selectedTracks[.subtitle],
                                   sourceKind: item.kind, isStillImage: originalSource?.isImage == true)
    }
}
