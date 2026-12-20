import Foundation
import AVFoundation

/// Probes media with AVFoundation without starting playback.
public enum MediaProbe {
    public static func metadata(for source: MediaSource, network: NetworkSettings) async throws -> MediaMetadata {
        try await libraryMetadata(for: source, network: network).metadata
    }

    static func metadata(for source: MediaSource, asset: AVURLAsset) async throws -> MediaMetadata {
        try await libraryMetadata(for: source, asset: asset).metadata
    }

    static func libraryMetadata(for source: MediaSource, network: NetworkSettings) async throws
        -> (metadata: MediaMetadata, audioTrackCount: Int?, subtitleTrackCount: Int?) {
        try await libraryMetadata(for: source, asset: makeAsset(source: source, network: network))
    }

    /// The library records counts only when AVFoundation could read the track type. A failed query and a
    /// successful query that found zero tracks both leave the ordinary metadata array empty.
    static func libraryMetadata(for source: MediaSource, asset: AVURLAsset) async throws
        -> (metadata: MediaMetadata, audioTrackCount: Int?, subtitleTrackCount: Int?) {
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            let result = await readMetadata(asset: asset, source: source)
            try Task.checkCancellation()
            return result
        }, onCancel: { asset.cancelLoading() })
    }

    static func localFileSize(for url: URL) -> Int64? {
        guard url.isFileURL, let number = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber else { return nil }
        return number.int64Value
    }

    private static func readMetadata(asset: AVURLAsset, source: MediaSource) async
        -> (metadata: MediaMetadata, audioTrackCount: Int?, subtitleTrackCount: Int?) {
        var meta = MediaMetadata()

        let duration = (try? await asset.load(.duration)).map(CMTimeGetSeconds) ?? 0
        meta.duration = duration.isFinite ? duration : 0
        if meta.duration <= 0, source.url.isFileURL, let fallback = await FFprobeTool.duration(of: source.url) {
            // AVFoundation cannot open Matroska and similar containers; the header still has a duration.
            meta.duration = fallback
        }

        if let size = localFileSize(for: source.url) { meta.fileSize = size }
        meta.container = source.url.pathExtension.lowercased()
        meta.isPlayable = try? await asset.load(.isPlayable)

        let (titleItems, artistItems, albumItems) = await metadataItems(asset: asset)
        meta.artwork = await artworkData(asset: asset)
        meta.title = titleItems.first ?? source.displayTitle
        filenameHints(for: source.url, into: &meta)
        meta.artist = artistItems.first ?? ""
        meta.album = albumItems.first ?? ""

        let tracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        var videoIndex = 0
        for track in tracks {
            var info = MediaTrack(id: videoIndex, kind: .video)
            if let size = try? await track.load(.naturalSize),
               let transform = try? await track.load(.preferredTransform) {
                let transformed = size.applying(transform)
                info.width = Int(abs(transformed.width))
                info.height = Int(abs(transformed.height))
            }
            if let rate = try? await track.load(.estimatedDataRate) { info.bitRate = Double(rate) }
            if let fps = try? await track.load(.nominalFrameRate) { info.frameRate = Double(fps) }
            if let formats = try? await track.load(.formatDescriptions), let format = formats.first {
                info.codec = fourCC(CMFormatDescriptionGetMediaSubType(format))
                let hdr = hdrMetadata(from: format, codec: info.codec)
                if hdr.isHDR && !meta.hdr.isHDR { meta.hdr = hdr }
                if hdr.isDolbyVision { meta.codecIsDolbyVision = true }
            }
            info.language = await languageCode(from: track)
            meta.videoTracks.append(info)
            videoIndex += 1
        }

        let audioTracks = try? await asset.loadTracks(withMediaType: .audio)
        for (index, track) in (audioTracks ?? []).enumerated() {
            var info = MediaTrack(id: index, kind: .audio)
            if let formats = try? await track.load(.formatDescriptions), let format = formats.first {
                let desc = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee
                info.channels = Int(desc?.mChannelsPerFrame ?? 0)
                info.sampleRate = desc?.mSampleRate ?? 0
                info.codec = fourCC(CMFormatDescriptionGetMediaSubType(format))
            }
            if let rate = try? await track.load(.estimatedDataRate) { info.bitRate = Double(rate) }
            info.language = await languageCode(from: track)
            meta.audioTracks.append(info)
        }

        let subtitleTracks = try? await asset.loadTracks(withMediaType: .subtitle)
        for (index, track) in (subtitleTracks ?? []).enumerated() {
            var info = MediaTrack(id: index, kind: .subtitle)
            info.language = await languageCode(from: track)
            meta.subtitleTracks.append(info)
        }

        if let chapters = try? await asset.loadChapterMetadataGroups(withTitleLocale: Locale(identifier: "en_US")) {
            meta.didReadChapters = true
            for (index, group) in chapters.enumerated() {
                let start = CMTimeGetSeconds(group.timeRange.start)
                let duration = CMTimeGetSeconds(group.timeRange.duration)
                var chapter = MediaChapter(id: index, title: "Chapter \(index + 1)", start: start, duration: duration)
                if let item = group.items.first(where: { $0.commonKey?.rawValue == "title" }),
                   let value = try? await item.load(.stringValue) {
                    chapter.title = value
                }
                meta.chapters.append(chapter)
            }
        }
        return (meta, audioTracks?.count, subtitleTracks?.count)
    }

    static func makeAsset(source: MediaSource, network: NetworkSettings) -> AVURLAsset {
        var headers: [String: String] = source.headers
        if let ua = source.userAgent { headers["User-Agent"] = ua }
        if let referer = source.referer { headers["Referer"] = referer }
        if headers.isEmpty && !source.url.isFileURL {
            if !network.userAgent.isEmpty { headers["User-Agent"] = network.userAgent }
            if !network.referer.isEmpty { headers["Referer"] = network.referer }
            for line in network.extraHeaders.components(separatedBy: "\n") {
                let parts = line.split(separator: ":", maxSplits: 1).map(String.init)
                if parts.count == 2 { headers[parts[0].trimmingCharacters(in: .whitespaces)] = parts[1].trimmingCharacters(in: .whitespaces) }
            }
        }
        let options: [String: Any] = headers.isEmpty ? [:] : ["AVURLAssetHTTPHeaderFieldsKey": headers]
        return AVURLAsset(url: source.url, options: options)
    }

    private static func artworkData(asset: AVAsset) async -> Data? {
        let items = (try? await asset.load(.metadata)) ?? []
        for item in items {
            if let key = item.commonKey?.rawValue.lowercased(), key.contains("artwork") || key.contains("cover") {
                if let data = try? await item.load(.dataValue) { return data }
            }
        }
        return nil
    }

    private static func metadataItems(asset: AVAsset) async -> ([String], [String], [String]) {
        var titles: [String] = []
        var artists: [String] = []
        var albums: [String] = []
        let groups = (try? await asset.load(.metadata)) ?? []
        for item in groups {
            let key = item.commonKey?.rawValue ?? item.key as? String ?? ""
            let value = (try? await item.load(.stringValue)) ?? nil
            guard let value, !value.isEmpty else { continue }
            switch key {
            case "title": titles.append(value)
            case "artist": artists.append(value)
            case "albumName": albums.append(value)
            default: break
            }
        }
        return (titles, artists, albums)
    }

    private static func filenameHints(for url: URL, into meta: inout MediaMetadata) {
        let name = url.deletingPathExtension().lastPathComponent.lowercased()
        let stereoMarkers = ["hsbs", "fsbs", "half-sbs", "half-ou", "half-tab", "sbs", "tab", "3d", "stereoscopic"]
        for marker in stereoMarkers where name.contains(marker) {
            if marker.contains("tab") { meta.stereoHint = "tab" }
            else if marker.contains("sbs") || marker == "sbs" || marker == "hsbs" || marker == "fsbs" { meta.stereoHint = "sbs" }
            else { meta.stereoHint = "3d" }
            break
        }
        if name.contains("360") || name.contains("equirect") { meta.sphericalHint = "360" }
        else if name.contains("180") || name.contains("fisheye") { meta.sphericalHint = "180" }
    }

    /// Extracts HDR signalling from the format description extensions recovered from
    /// Classic renderer/HDR handling (ST2084, HLG, mastering metadata, CLL).
    private static func hdrMetadata(from format: CMFormatDescription, codec: String) -> HDRMetadata {
        var hdr = HDRMetadata()
        let lowerCodec = codec.lowercased()
        if lowerCodec == "dvh1" || lowerCodec == "dvhe" || lowerCodec == "dav1" {
            hdr.isDolbyVision = true
            hdr.transferFunction = "SMPTE_ST_2084_PQ"
        }
        if let value = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) {
            hdr.transferFunction = String(describing: value)
        }
        if let value = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_ColorPrimaries) {
            hdr.colorPrimaries = String(describing: value)
        }
        if let raw = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_MasteringDisplayColorVolume),
           let data = raw as? Data, data.count >= 24 {
            let bytes = [UInt8](data)
            let maxLum = (UInt32(bytes[16]) << 24) | (UInt32(bytes[17]) << 16) | (UInt32(bytes[18]) << 8) | UInt32(bytes[19])
            let minLum = (UInt32(bytes[20]) << 24) | (UInt32(bytes[21]) << 16) | (UInt32(bytes[22]) << 8) | UInt32(bytes[23])
            hdr.masteringMaxLuminance = Double(maxLum) / 10_000.0
            hdr.masteringMinLuminance = Double(minLum) / 10_000.0
        }
        if let raw = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_ContentLightLevelInfo),
           let data = raw as? Data, data.count >= 4 {
            let bytes = [UInt8](data)
            hdr.maxContentLightLevel = Double((UInt16(bytes[0]) << 8) | UInt16(bytes[1]))
            hdr.maxFrameAverageLightLevel = Double((UInt16(bytes[2]) << 8) | UInt16(bytes[3]))
        }
        return hdr
    }

    private static func languageCode(from track: AVAssetTrack) async -> String {
        if let tag = try? await track.load(.extendedLanguageTag), !tag.isEmpty { return tag }
        if let code = try? await track.load(.languageCode), !code.isEmpty { return code }
        return ""
    }

    private static func fourCC(_ code: FourCharCode) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xFF), UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF), UInt8(code & 0xFF)
        ]
        return String(bytes: bytes, encoding: .ascii) ?? String(code)
    }
}
