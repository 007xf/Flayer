import Foundation

public enum FlayerURLRouter {
    public static func request(for url: URL) throws -> FlayerOpenRequest {
        guard url.scheme?.lowercased() == "flayer", url.host?.lowercased() == "open",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let values = components.queryItems?.filter({ $0.name == "url" }), values.count == 1,
              let value = values.first?.value, value.utf8.count <= 16384,
              !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let target = Self.target(of: value), let scheme = target.scheme?.lowercased(),
              ["file","https","http","rtsp","rtmp","rtmps","srt","udp","rtp"].contains(scheme),
              target.user == nil, target.password == nil else {
            throw FlayerError(category: .unsupportedFormat, message: FL("Flayer 打开链接格式无效"))
        }
        return .init(source: .url(target))
    }

    /// The address a flayer://open link carries. A web address may come with the text around it (a link built from a
    /// shared sentence) and is cleaned like any pasted address; other schemes are taken as written.
    static func target(of value: String) -> URL? {
        switch LinkExtractor.target(of: value) {
        case .address(let url): return url
        case .refused: return nil
        case .other: return URL(string: value)
        }
    }
}
