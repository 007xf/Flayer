import Foundation

/// Owns one staging folder while mpv has its track or a stream switch is carrying it over.
final class StagedSubtitleFile: Sendable {
    let url: URL

    init(url: URL) { self.url = url }

    deinit { WebDAVClient.removeStagedSubtitle(at: url) }

    static func releaseMissing(from files: inout [String: StagedSubtitleFile], activePaths: Set<String>) {
        files = files.filter { activePaths.contains($0.key) }
    }
}
