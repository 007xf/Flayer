import Foundation

enum ResolutionLease {
    /// The earliest lease exposed by the stream address. Reuse the live adapters' epoch/path
    /// rules and also handle relative UTC leases in AWS/Google signed object URLs and Azure SAS.
    static func expiry(_ url: URL) -> Date? {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        var expiries = [LiveNativeUtilities.expiry(url)].compactMap { $0 }
        func values(_ name: String) -> [String] {
            items.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }.compactMap(\.value)
        }
        expiries += (values("exp") + values("expiry") + values("expiresat")).compactMap { LiveNativeUtilities.lease(Double($0)) }
        // Akamai embeds the epoch alongside the access policy and signature in one query value.
        let embedded = values("hdnts") + values("hdnea") + url.pathComponents
        for token in embedded {
            for field in token.split(separator: "~") {
                let parts = field.split(separator: "=", maxSplits: 1)
                if parts.count == 2, ["exp", "expires"].contains(parts[0].lowercased()),
                   let expiry = LiveNativeUtilities.lease(Double(parts[1])) { expiries.append(expiry) }
            }
        }
        for prefix in ["x-amz-", "x-goog-"] {
            guard let stamp = values(prefix + "date").only, let seconds = values(prefix + "expires").only.flatMap(Double.init),
                  seconds.isFinite, (0...604_800).contains(seconds) else { continue }
            let format = DateFormatter()
            format.locale = Locale(identifier: "en_US_POSIX")
            format.calendar = Calendar(identifier: .gregorian)
            format.timeZone = TimeZone(secondsFromGMT: 0)
            format.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
            if let issued = format.date(from: stamp) { expiries.append(issued.addingTimeInterval(seconds)) }
        }
        if !values("sig").isEmpty {
            let format = ISO8601DateFormatter()
            for stamp in values("se") {
                if let date = format.date(from: stamp) { expiries.append(date) }
            }
        }
        return expiries.min()
    }

    /// Common ways a bearer value is embedded in a path instead of a query argument.
    static func hasCredentialPath(_ url: URL) -> Bool {
        let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.path ?? url.path
        let privateNames = Set(["auth", "authorization", "cookie", "token", "access_token", "password", "session", "sessionid",
                                "policy", "key", "sig", "sign", "signature", "hdnts", "hdnea"])
        return path.split(separator: "/").contains { part in
            privateNames.contains(part.lowercased()) || part.contains("=") || part.contains(";")
                || part.contains("?") || part.contains("&") || part.contains("#")
                || part.split(separator: ".").contains { piece in
                    piece.count >= 32 && piece.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
                        && piece.contains(where: \.isNumber)
                }
        }
    }
}

private extension Array {
    var only: Element? { count == 1 ? first : nil }
}
