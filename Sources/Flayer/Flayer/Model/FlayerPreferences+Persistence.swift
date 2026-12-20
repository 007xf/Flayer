import Foundation
import Darwin

/// The on-disk representation is shared by the store and portable snapshots.
enum FlayerPreferencesPersistence {
    static func load(at fileURL: URL) -> FlayerPreferences {
        // Tighten a legacy owner's existing regular file without following a link or replacing data.
        let priorFD = open(fileURL.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if priorFD >= 0 {
            var entry = stat()
            if fstat(priorFD, &entry) == 0, entry.st_mode & S_IFMT == S_IFREG, entry.st_uid == geteuid(), entry.st_nlink == 1,
               entry.st_mode & 0o077 != 0 { _ = fchmod(priorFD, 0o600) }
            close(priorFD)
        }
        if let data = try? Data(contentsOf: fileURL), let decoded = try? JSONDecoder().decode(FlayerPreferences.self, from: data) {
            return decoded
        } else {
            return FlayerPreferences()
        }
    }

    /// Atomic same-directory replacement; data is never present in a world-readable staging file.
    static func writePrivate(_ data: Data, to destination: URL) throws {
        let staging = destination.deletingLastPathComponent().appendingPathComponent(".flayer-prefs-" + UUID().uuidString)
        let fd = open(staging.path, O_WRONLY | O_EXCL | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { unlink(staging.path) }
        let out = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try out.write(contentsOf: data)
        try out.close()
        guard rename(staging.path, destination.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    static func write(_ preferences: FlayerPreferences, to storageURL: URL) throws {
        try FileManager.default.createDirectory(at: storageURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.writePrivate(try encoded(preferences), to: storageURL)
    }

    static func encoded(_ preferences: FlayerPreferences) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(preferences)
    }
}
