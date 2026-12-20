import Foundation

public extension RemoteDriveGroup {
    /// Registered group for the VOD section (`VodDriveProvider`).
    static let vod = RemoteDriveGroup("vod")
}

/// Decoded components of a stable `flayer-vod://` playback identity URL.
public struct VodStableIdentity: Equatable, Hashable, Sendable {
    /// Short deterministic hex hash of normalized title (+ season) + year.
    public var titleKey: String
    /// 0 for a film, 1-based positive integer for a series episode.
    public var episodeNumber: Int
    /// Leaf display name parsed by `MediaTitleParser` and `HomeModelBuilder`.
    public var displayName: String

    public init(titleKey: String, episodeNumber: Int, displayName: String) {
        self.titleKey = titleKey
        self.episodeNumber = episodeNumber
        self.displayName = displayName
    }
}

/// Stable URL codec and identity builder for VOD items.
///
/// Canonical URL shape:
///   `flayer-vod://title/<titleKey>/<episodeNumber>/media/<displayName>`
///
/// The `/media/` segment is a `SeriesFilmRules` stop container so `MediaTitleParser` never walks past it
/// into `<episodeNumber>` or `<titleKey>` (protecting numeric titles such as "86" or "300" and episode
/// numbers >= 100), while `url.lastPathComponent` stays `<displayName>` and `MediaPersistence.source`
/// persists the URL verbatim with `driveID = "vod"`.
public enum VodURLCodec {
    public static let scheme = "flayer-vod"
    public static let host = "title"
    public static let stopContainer = "media"
    public static let maxEpisodeNumber = 999_999_999

    /// Encodes `identity` into a canonical stable `flayer-vod://` URL, or nil if any component is invalid.
    public static func encode(_ identity: VodStableIdentity) -> URL? {
        guard isValidTitleKey(identity.titleKey),
              (0...maxEpisodeNumber).contains(identity.episodeNumber),
              isValidDisplayName(identity.displayName) else {
            return nil
        }
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.path = "/\(identity.titleKey)/\(identity.episodeNumber)/\(stopContainer)/\(identity.displayName)"
        return components.url
    }

    /// Decodes a stable `flayer-vod://` URL back into its identity components, or nil if invalid.
    public static func decode(_ url: URL) -> VodStableIdentity? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == scheme,
              components.host?.lowercased() == host,
              components.port == nil,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil else {
            return nil
        }

        let encodedPath = components.percentEncodedPath
        guard encodedPath.hasPrefix("/"), !encodedPath.hasSuffix("/") else { return nil }
        let segments = encodedPath.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard segments.count == 4, segments[2] == stopContainer else { return nil }

        let rawKey = segments[0]
        guard let decodedKey = rawKey.removingPercentEncoding,
              decodedKey == rawKey,
              isValidTitleKey(decodedKey) else {
            return nil
        }

        let rawEpisode = segments[1]
        guard isCanonicalNonNegativeInteger(rawEpisode),
              let episodeNumber = Int(rawEpisode),
              episodeNumber >= 0 else {
            return nil
        }

        guard let displayName = segments[3].removingPercentEncoding,
              isValidDisplayName(displayName) else {
            return nil
        }

        return VodStableIdentity(titleKey: decodedKey, episodeNumber: episodeNumber, displayName: displayName)
    }

    public static func isVodURL(_ url: URL) -> Bool {
        decode(url) != nil
    }

    private static func isValidTitleKey(_ key: String) -> Bool {
        guard !key.isEmpty, key.count <= 64 else { return false }
        return key.unicodeScalars.allSatisfy {
            ($0.value >= 0x30 && $0.value <= 0x39)
                || ($0.value >= 0x41 && $0.value <= 0x5A)
                || ($0.value >= 0x61 && $0.value <= 0x7A)
                || $0 == "-" || $0 == "_"
        }
    }

    private static func isCanonicalNonNegativeInteger(_ text: String) -> Bool {
        guard !text.isEmpty, text.count <= 9, text.allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
        return text == "0" || !text.hasPrefix("0")
    }

    private static func isValidDisplayName(_ name: String) -> Bool {
        guard !name.isEmpty,
              name != ".", name != "..",
              !name.contains("/"),
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            return false
        }
        return true
    }
}

/// High-level helpers for VOD title keys, display names, and stable `MediaSource` construction.
public enum VodIdentity {
    public static let driveID = "vod"

    /// Short deterministic hex hash of normalized title (+ season) + year.
    public static func titleKey(title: String, year: Int?) -> String {
        VodNormalizedTitle.titleKey(title: title, year: year)
    }

    /// Returns `url` only when it is a well-formed http(s) URL carrying no userinfo or credential/signature evidence.
    public static func sanitizedPosterURL(_ url: URL?) -> URL? {
        guard let url else { return nil }
        let raw = url.absoluteString
        guard !raw.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true,
              !MediaPersistence.hasCredentialEvidence(url) else {
            return nil
        }
        return url
    }

    /// Formats the display name stored in the leaf segment so `MediaTitleParser` and `HomeModelBuilder`
    /// recover the title, year, season, episode number, and film/series kind cleanly.
    public static func displayName(title: String, year: Int?, episodeNumber: Int?, isFilm: Bool) -> String {
        let cleanTitle = sanitizeTitleComponent(title)
        let baseTitle = cleanTitle.isEmpty ? "VOD" : cleanTitle
        let withYear: String = {
            guard let year else { return baseTitle }
            let suffix = "(\(year))"
            if baseTitle.contains(suffix) || baseTitle.contains("（\(year)）") {  // l10n-ignore: year delimiter check
                return baseTitle
            }
            return "\(baseTitle) (\(year))"
        }()

        if isFilm || episodeNumber == nil || episodeNumber == 0 {
            return withYear
        }
        let ep = max(1, episodeNumber ?? 1)
        let padded = ep < 100 ? String(format: "%02d", ep) : String(ep)
        return "\(withYear) 第\(padded)集"  // l10n-ignore: filename vocabulary parsed by MediaTitleParser
    }

    /// Builds the stable, secret-free `MediaSource` for a VOD title and optional 1-based episode number.
    /// Carries no stream URL, no source id, and no headers so switching source keeps one history row and resume position.
    public static func stableSource(title: String, titleKey: String? = nil, year: Int? = nil,
                                    episodeNumber: Int? = nil, isFilm: Bool) -> MediaSource? {
        let resolvedKey = titleKey ?? Self.titleKey(title: title, year: year)
        let ep = (isFilm || episodeNumber == nil || episodeNumber == 0) ? 0 : max(1, episodeNumber ?? 1)
        let name = displayName(title: title, year: year, episodeNumber: ep == 0 ? nil : ep, isFilm: isFilm)
        guard let url = VodURLCodec.encode(VodStableIdentity(titleKey: resolvedKey, episodeNumber: ep, displayName: name)) else {
            return nil
        }
        var source = MediaSource(url: url, kind: .url, title: name)
        source.driveID = driveID
        return source
    }

    public static func stableSource(for title: VodTitle, episodeNumber: Int? = nil) -> MediaSource? {
        let effectiveFilm = title.isFilm
        return stableSource(
            title: title.title,
            titleKey: title.titleKey,
            year: title.year,
            episodeNumber: effectiveFilm ? nil : max(1, episodeNumber ?? 1),
            isFilm: effectiveFilm
        )
    }

    private static func sanitizeTitleComponent(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        for scalar in raw.unicodeScalars {
            if CharacterSet.controlCharacters.contains(scalar) {
                continue
            }
            if scalar == "/" || scalar == "\\" {
                out.append(" ")
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        let collapsed = out.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if collapsed == "." || collapsed == ".." { return "VOD" }
        return collapsed
    }
}
