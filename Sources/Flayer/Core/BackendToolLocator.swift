import Foundation

public struct BackendDependencyStatus: Sendable {
    public let name: String
    public let executable: URL?
    public let installationHint: String
    public var available: Bool { executable != nil }
}

/// Bundle helpers take precedence (whisper-cli ships inside the application: a missing one is a damaged installation, so its hint
/// speaks of the model only). PATH never includes relative/current-directory
/// entries. Homebrew paths are optional development fallbacks, not distribution requirements.
/// A verified update of a parsing helper (HelperComponentStore) comes before the bundled copy,
/// except in bundle-only mode.
public enum BackendToolLocator {
    public static func executable(_ name: String, configuredPath: String? = nil,
                                  environment: [String: String] = ProcessInfo.processInfo.environment,
                                  components: HelperComponentPaths = .standard) -> URL? {
        guard !name.isEmpty, !name.contains("/"), !name.contains("\\") else { return nil }
        var candidates = bundleCandidates(name)
        if environment["FLAYER_BUNDLED_DEPENDENCIES_ONLY"] == "1" {
            let bundleRoot = Bundle.main.bundleURL.resolvingSymlinksInPath().path + "/"
            return candidates.first {
                $0.resolvingSymlinksInPath().path.hasPrefix(bundleRoot)
                    && FileManager.default.isExecutableFile(atPath: $0.path)
            }
        }
        if let updated = HelperComponentStore.activeExecutable(for: name, paths: components, environment: environment) { candidates.insert(updated, at: 0) }
        if let configuredPath, configuredPath.hasPrefix("/") { candidates.insert(URL(fileURLWithPath: configuredPath), at: 0) }
        let directories = (environment["PATH"] ?? "").split(separator: ":").filter { $0.hasPrefix("/") }.map(String.init)
            + ["/usr/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        candidates += directories.map { URL(fileURLWithPath: $0).appendingPathComponent(name) }
        return candidates.first { url in
            var directory: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory)
                && !directory.boolValue && FileManager.default.isExecutableFile(atPath: url.path)
        }
    }
    /// The first bundled copy that exists, ignoring updates, configured paths and PATH.
    public static func bundledExecutable(_ name: String) -> URL? {
        guard !name.isEmpty, !name.contains("/"), !name.contains("\\") else { return nil }
        return bundleCandidates(name).first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }
    private static func bundleCandidates(_ name: String) -> [URL] {
        var candidates: [URL] = []
        let helperApps = ["streamlink": "FlayerStreamlink.app", "yt-dlp": "FlayerYTDLP.app", "flayer-streamget": "FlayerStreamGet.app"]
        if let app = helperApps[name] { candidates.append(Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/" + app + "/Contents/MacOS/" + name)) }
        candidates += [Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/" + name),
                       Bundle.main.resourceURL?.appendingPathComponent("Helpers/" + name)].compactMap { $0 }
        return candidates
    }
    public static func status() -> [BackendDependencyStatus] {
        ["ffmpeg", "ffprobe", "streamlink", "yt-dlp", "whisper-cli"].map {
            .init(name: $0, executable: executable($0), installationHint: $0 == "whisper-cli" ? FL("选择或下载一个 Whisper 模型") : FL("可在设置中选择已安装的 \($0) 可执行文件"))
        }
    }
}
