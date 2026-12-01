import CoreFoundation
import Foundation

/// Reads and sanitizes the bounded error body returned by an OpenAI-compatible service.
enum OpenAICompatibleServerReason {
    static func fields(in body: Data) -> (code: String?, type: String?, message: String?) {
        guard let root = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            return (nil, nil, nil)
        }
        let error = root["error"] as? [String: Any]
        let code = error?["code"] ?? root["code"]
        let type = (error?["type"] as? String) ?? (root["type"] as? String)
        let message = [error?["message"], root["message"], root["error"]].lazy.compactMap { $0 as? String }
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return (codeText(code), type, message)
    }

    private static func codeText(_ value: Any?) -> String? {
        if let text = value as? String { return text }
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return Int(number.stringValue).map { String($0) }
    }

    static func sanitize(_ message: String, key: String?) -> String? {
        let echoesKey = keyEchoDetector(for: key)
        guard !echoesKey(message) else { return nil }

        let scalars = message.unicodeScalars.compactMap { scalar -> Unicode.Scalar? in
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { return " " }
            return isFormattingControl(scalar) ? nil : scalar
        }
        var reason = String(String.UnicodeScalarView(scalars)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        for pattern in redactions {
            reason = pattern.stringByReplacingMatches(in: reason, range: NSRange(reason.startIndex..., in: reason), withTemplate: "…")
        }

        // Limit scalars as well as visible characters: combining marks can make a single character very large.
        let limit = 160
        if reason.unicodeScalars.count > limit { reason = String(reason.unicodeScalars.prefix(limit - 1)) + "…" }
        guard reason.unicodeScalars.contains(where: CharacterSet.alphanumerics.contains), !echoesKey(reason) else { return nil }
        return reason
    }

    /// Public, non-secret prefixes shared by every key of a provider. Their characters say nothing about the secret part,
    /// and ordinary words ("project", "-pro") overlap them, so fragments are never taken from inside them.
    private static let publicKeyPrefixes = ["sk-proj-", "sk-or-v1-", "sk-ant-", "sk-"]

    /// Suppress free text that echoes the credential, including distinguishable fragments. For a key shorter than four
    /// characters, match the entire key. Fragments inside a well-known public prefix are ignored.
    static func keyEchoDetector(for key: String?) -> (String) -> Bool {
        guard let key else { return { _ in false } }
        let compactKey = comparable(key)
        let secret = publicKeyPrefixes.lazy.filter { compactKey.hasPrefix($0) }.map { String(compactKey.dropFirst($0.count)) }
            .first ?? compactKey
        let length = min(4, secret.count)
        guard length > 0 else { return { _ in false } }
        return echoDetector(compactKey: compactKey, fragments: Set(windows(in: secret, length: length)), length: length)
    }

    /// Stricter rule for model identifiers, which are ordinary public names: drop one only if it contains the whole key or a
    /// key fragment of at least `max(8, key.count / 2)` characters. Short shared runs ("-pro", "2024") are not an echo.
    static func modelIDEchoDetector(for key: String?) -> (String) -> Bool {
        guard let key else { return { _ in false } }
        let compactKey = comparable(key)
        let length = min(max(8, compactKey.count / 2), compactKey.count)
        guard length > 0 else { return { _ in false } }
        return echoDetector(compactKey: compactKey, fragments: Set(windows(in: compactKey, length: length)), length: length)
    }

    private static func echoDetector(compactKey: String, fragments: Set<Substring>, length: Int) -> (String) -> Bool {
        return { message in
            let compactMessage = comparable(message)
            if compactMessage.contains(compactKey) { return true }
            if windows(in: compactMessage, length: length).contains(where: fragments.contains) { return true }

            // A provider can echo a component of its own request URL in percent-encoded form.
            let escapedRange = NSRange(compactMessage.startIndex..., in: compactMessage)
            guard percentEscape.firstMatch(in: compactMessage, range: escapedRange) != nil else { return false }
            guard let decoded = compactMessage.removingPercentEncoding else { return true }
            let comparableDecoded = comparable(decoded)
            return comparableDecoded.contains(compactKey)
                || windows(in: comparableDecoded, length: length).contains(where: fragments.contains)
        }
    }

    private static func windows(in text: String, length: Int) -> some Sequence<Substring> {
        zip(text.indices, text.indices.dropFirst(length - 1)).lazy.map { text[$0.0...$0.1] }
    }

    private static func comparable(_ text: String) -> String {
        let scalars = text.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) && !isFormattingControl($0) }
        return String(String.UnicodeScalarView(scalars))
            .folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .precomposedStringWithCanonicalMapping
    }

    private static func isFormattingControl(_ scalar: Unicode.Scalar) -> Bool {
        CharacterSet.controlCharacters.contains(scalar) || scalar.properties.isDefaultIgnorableCodePoint
    }

    private static let percentEscape = try! NSRegularExpression(pattern: #"%[0-9a-fA-F]{2}"#)

    // Remove header values, named secrets, Bearer credentials, URLs, and long opaque runs. URL paths and fragments
    // can also carry credentials, so the redaction covers the whole URL. These expressions inspect only plain text.
    private static let redactions = [
        #"(?i)\b(?:(?:proxy-)?authorization|(?:set-)?cookie)["']?\s*[:=].*"#,
        #"(?i)\b(?:api[-_ ]?key|(?:access[-_ ]?|refresh[-_ ]?)?token|password|passwd|(?:client[-_ ]?)?secret)["']?\s*[:=]\s*(?:"(?:\\.|[^"\\])*"?|'(?:\\.|[^'\\])*'?|\S+)"#,
        #"(?i)\bbearer(?:\s*[:=]\s*|\s+)(?:"(?:\\.|[^"\\])*"?|'(?:\\.|[^'\\])*'?|\S+)"#,
        #"(?:(?<![a-zA-Z0-9+.-])[a-zA-Z][a-zA-Z0-9+.-]*:)?//[^\s<>"'`]+"#,
        #"(?<![^\s<>"'`])[^\s<>"'`]*(?:[?@#][^\s<>"'`]+|%[0-9a-fA-F]{2}[^\s<>"'`]*)"#,
        #"(?i)\b(?:sk[-_]|gh[pousr]_|xox[baprs]-)[a-z0-9_+./=-]{4,}"#,
        #"(?<![a-zA-Z0-9_-])[a-zA-Z0-9_-]{6,}\.[a-zA-Z0-9_-]{6,}\.[a-zA-Z0-9_-]{6,}"#,
        #"(?:0[xX])?[0-9a-fA-F]{16,}"#,
        #"[a-zA-Z0-9+/_-]{24,}={0,2}"#,
    ].map { try! NSRegularExpression(pattern: $0) }
}
