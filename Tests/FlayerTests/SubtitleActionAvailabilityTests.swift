import Testing
@testable import Flayer

@Suite("Subtitle action availability")
struct SubtitleActionAvailabilityTests {
    private static let embedded = FlayerTrack(id: .init(kind: .subtitle, raw: "1"), title: "Text", codec: "ass")
    private static let external = FlayerTrack(id: .init(kind: .subtitle, raw: "2"), title: "Sidecar", codec: "subrip", isExternal: true)
    private static let bitmap = FlayerTrack(id: .init(kind: .subtitle, raw: "3"), title: "Bitmap", codec: "PGS")
    private static let audio = FlayerTrack(id: .init(kind: .audio, raw: "1"), title: "Audio", codec: "aac")

    private static let loading = "正在载入，载入后可用"
    private static let failed = "媒体未能载入，无法使用"
    private static let noMedia = "请先播放一个媒体文件或视频。"
    private static let live = "直播不支持语音转写。"
    private static let unsupported = "此媒体来源不支持语音转写。"
    private static let localOnly = "请先播放一个本地视频文件"
    private static let remoteEmbedded = "网络视频的内嵌字幕暂时不能导出，请先用 AI 识别或加载外挂字幕"
    private static let noTranslationTrack = "当前字幕轨不能导出；请选择文本字幕轨或本地字幕文件。"
    private static let noBrowseTrack = "请先选择一条文本字幕轨"
    private static let noExportTrack = "请先选择可导出的文本字幕轨"

    @Test func gateReasonsFollowTheItemStageEvenWithTracksPresent() {
        struct Row {
            let stage: PlaybackItemState.Stage
            let kind: PlaybackItemState.Kind?
            let isStillImage: Bool
            let reasons: [String?]
        }
        let loading = Self.loading, failed = Self.failed, noMedia = Self.noMedia
        let rows: [Row] = [
            .init(stage: .none, kind: nil, isStillImage: false,
                  reasons: [noMedia, noMedia, noMedia, Self.localOnly, noMedia]),
            .init(stage: .resolving, kind: nil, isStillImage: false,
                  reasons: [loading, loading, loading, loading, loading]),
            .init(stage: .loading, kind: .localFile, isStillImage: false,
                  reasons: [loading, loading, nil, loading, loading]),
            .init(stage: .loading, kind: .driveFile, isStillImage: false,
                  reasons: [loading, loading, nil, loading, loading]),
            .init(stage: .loading, kind: .directURL, isStillImage: false,
                  reasons: [loading, loading, nil, loading, loading]),
            .init(stage: .loading, kind: .webPage, isStillImage: false,
                  reasons: [loading, loading, nil, loading, loading]),
            .init(stage: .loading, kind: .mediaServer, isStillImage: false,
                  reasons: [loading, loading, nil, loading, loading]),
            .init(stage: .loading, kind: .live, isStillImage: false,
                  reasons: [loading, loading, Self.live, loading, loading]),
            .init(stage: .loading, kind: nil, isStillImage: false,
                  reasons: [loading, loading, Self.unsupported, loading, loading]),
            .init(stage: .loading, kind: .localFile, isStillImage: true,
                  reasons: [loading, loading, Self.unsupported, loading, loading]),
            .init(stage: .failed, kind: .driveFile, isStillImage: false,
                  reasons: [failed, failed, failed, failed, failed]),
        ]

        FlayerL10n.$override.withValue(.zhHans) {
            for row in rows {
                let availability = SubtitleActionAvailability(stage: row.stage, tracks: [Self.external],
                                                             selectedTrack: Self.external.id, sourceKind: row.kind,
                                                             isStillImage: row.isStillImage)
                check(availability, reasons: row.reasons, eligible: [], context: "\(row.stage), \(String(describing: row.kind)), isStillImage=\(row.isStillImage)")
            }
        }
    }

    @Test func readyActionsFollowTheSourceAndEligibleTrackSelection() {
        struct Row {
            let name: String
            let kind: PlaybackItemState.Kind?
            let tracks: [FlayerTrack]
            let selected: FlayerTrackID?
            let reasons: [String?]
            let eligible: [FlayerTrack]
        }
        let embedded = Self.embedded, external = Self.external, bitmap = Self.bitmap, audio = Self.audio
        let localOnly = Self.localOnly, remoteEmbedded = Self.remoteEmbedded
        let rows: [Row] = [
            .init(name: "no subtitles", kind: .localFile, tracks: [audio], selected: audio.id,
                  reasons: [Self.noTranslationTrack, Self.noBrowseTrack, nil, nil, Self.noExportTrack], eligible: []),
            .init(name: "stale selection", kind: .localFile, tracks: [external], selected: embedded.id,
                  reasons: [nil, Self.noBrowseTrack, nil, nil, Self.noExportTrack], eligible: [external]),
            .init(name: "local embedded text", kind: .localFile, tracks: [embedded, bitmap, audio], selected: embedded.id,
                  reasons: [nil, nil, nil, nil, nil], eligible: [embedded]),
            .init(name: "local bitmap", kind: .localFile, tracks: [bitmap], selected: bitmap.id,
                  reasons: [Self.noTranslationTrack, "这条字幕没有可读取的文本（图形字幕无法浏览）", nil, nil,
                            "该字幕轨是图像或不支持的格式，需要先转换为文本字幕"], eligible: []),
            .init(name: "drive embedded only", kind: .driveFile, tracks: [embedded], selected: embedded.id,
                  reasons: [remoteEmbedded, remoteEmbedded, nil, localOnly, remoteEmbedded], eligible: []),
            .init(name: "drive embedded selected", kind: .driveFile, tracks: [embedded, external], selected: embedded.id,
                  reasons: [nil, remoteEmbedded, nil, localOnly, remoteEmbedded], eligible: [external]),
            .init(name: "drive external selected", kind: .driveFile, tracks: [embedded, external], selected: external.id,
                  reasons: [nil, nil, nil, localOnly, nil], eligible: [external]),
            .init(name: "direct URL external", kind: .directURL, tracks: [external], selected: external.id,
                  reasons: [nil, nil, nil, localOnly, nil], eligible: [external]),
            .init(name: "web page embedded", kind: .webPage, tracks: [embedded], selected: embedded.id,
                  reasons: [remoteEmbedded, remoteEmbedded, nil, localOnly, remoteEmbedded], eligible: []),
            .init(name: "media server external", kind: .mediaServer, tracks: [external], selected: external.id,
                  reasons: [nil, nil, nil, localOnly, nil], eligible: [external]),
            .init(name: "live external", kind: .live, tracks: [external], selected: external.id,
                  reasons: [nil, nil, Self.live, localOnly, nil], eligible: [external]),
            .init(name: "unsupported source", kind: nil, tracks: [], selected: nil,
                  reasons: [Self.noTranslationTrack, Self.noBrowseTrack, Self.unsupported, localOnly, Self.noExportTrack], eligible: []),
        ]

        FlayerL10n.$override.withValue(.zhHans) {
            for row in rows {
                let availability = SubtitleActionAvailability(stage: .ready, tracks: row.tracks,
                                                             selectedTrack: row.selected, sourceKind: row.kind)
                check(availability, reasons: row.reasons, eligible: row.eligible, context: row.name)
            }
        }
    }

    private func check(_ availability: SubtitleActionAvailability, reasons: [String?], eligible: [FlayerTrack], context: String) {
        let actions = [availability.translate, availability.browse, availability.recognize,
                       availability.onlineSubtitles, availability.export]
        let enabled = reasons.map { $0 == nil }
        #expect(actions.map(\.reason) == reasons, "\(context)")
        #expect(actions.map(\.isEnabled) == enabled, "\(context)")
        #expect(availability.translationTracks == eligible, "\(context)")
    }
}
