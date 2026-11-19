import Foundation

/// Local-only helpers around the bundled ffprobe. A missing tool is never an error: callers get `nil`.
enum FFprobeTool {
    /// Duration in seconds from the container header, or nil when ffprobe is absent, the file is not a
    /// regular local file, or the container has no usable duration. Runs off the caller's actor.
    static func duration(of url: URL, timeout: TimeInterval = 20) async -> Double? {
        guard url.isFileURL,
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let ffprobe = BackendToolLocator.executable("ffprobe") else { return nil }
        let arguments = ["-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", "-i", url.path]
        guard let result = try? await BackendProcess.run(executable: ffprobe, arguments: arguments, timeout: timeout, outputLimit: 64 * 1024),
              result.status == 0,
              let value = Double(String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)),
              value.isFinite, value > 0 else { return nil }
        return value
    }
}
