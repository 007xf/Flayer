import Foundation
import CryptoKit

/// The public web request signature. Keys are obtained from Bilibili's nav API;
/// no account, paid entitlement, captcha or DRM is bypassed.
public enum BilibiliWbiSigner {
    private static let table = [46,47,18,2,53,8,23,32,15,50,10,31,58,3,45,35,27,43,5,49,33,9,42,19,29,28,14,39,12,38,41,13]
    public static func parameters(_ values: [String: String], imageKey: String, subKey: String,
                                  timestamp: Int = Int(Date().timeIntervalSince1970)) throws -> [String: String] {
        let source = Array((imageKey + subKey).utf8)
        guard source.count >= 64, source.count <= 256 else { throw NativeLiveError(.livePlatformChanged, FL("哔哩哔哩网页签名参数发生变化")) }
        let key = String(decoding: table.map { source[$0] }, as: UTF8.self)
        var params = values; params["wts"] = String(timestamp)
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        func encode(_ value: String) -> String {
            let cleaned = value.filter { !"!'()*".contains($0) }
            return (cleaned.addingPercentEncoding(withAllowedCharacters: allowed) ?? "").replacingOccurrences(of: "%20", with: "+")
        }
        let canonical = params.keys.sorted().map { encode($0) + "=" + encode(params[$0]!) }.joined(separator: "&")
        params["w_rid"] = Insecure.MD5.hash(data: Data((canonical + key).utf8)).map { String(format: "%02x", $0) }.joined()
        return params
    }
    public static func prepareAnonymousCookie(session: LiveHTTPSession) async throws -> String {
        let url = URL(string: "https://api.live.bilibili.com/")!
        if let cookie = await session.store.header(for: url, platformID: "bilibili"),
           let buvid = cookie.split(separator: ";").map({ $0.trimmingCharacters(in: .whitespaces) }).first(where: { $0.hasPrefix("buvid3=") }) {
            return String(buvid.dropFirst(7))
        }
        let root = try await session.json(URL(string: "https://api.bilibili.com/x/frontend/finger/spi")!, platformID: "bilibili",
            headers: ["Referer": "https://live.bilibili.com/", "User-Agent": LiveNativeUtilities.browserUserAgent])
        guard let data = root["data"] as? [String: Any], let b3 = data["b_3"] as? String, !b3.isEmpty else {
            throw NativeLiveError(.liveLoginRequired, FL("无法建立匿名弹幕会话，请在 Flayer 直播浏览器中打开直播间"))
        }
        var cookies: [HTTPCookie] = []
        for (name, value) in [("buvid3", b3), ("buvid4", data["b_4"] as? String ?? "")] where !value.isEmpty {
            if let cookie = HTTPCookie(properties: [.domain: ".bilibili.com", .path: "/", .name: name, .value: value, .secure: "TRUE"]) { cookies.append(cookie) }
        }
        await session.store.absorb(cookies, platformID: "bilibili")
        return b3
    }
    public static func signedDanmakuURL(roomID: String, session: LiveHTTPSession) async throws -> URL {
        let root = try await session.json(URL(string: "https://api.bilibili.com/x/web-interface/nav")!, platformID: "bilibili",
            headers: ["Referer": "https://live.bilibili.com/", "User-Agent": LiveNativeUtilities.browserUserAgent])
        guard let data = root["data"] as? [String: Any], let keys = data["wbi_img"] as? [String: String],
              let imageURL = keys["img_url"].flatMap(URL.init(string:)), let subURL = keys["sub_url"].flatMap(URL.init(string:)) else {
            throw NativeLiveError(.livePlatformChanged, FL("无法取得哔哩哔哩弹幕请求参数"))
        }
        let params = try parameters(["id": roomID, "type": "0"], imageKey: imageURL.deletingPathExtension().lastPathComponent,
                                     subKey: subURL.deletingPathExtension().lastPathComponent)
        return try LiveNativeUtilities.url("https://api.live.bilibili.com/xlive/web-room/v1/index/getDanmuInfo", params)
    }
}
