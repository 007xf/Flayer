import Foundation
import Darwin

/// Atomic publication on the staging file's volume, including a kernel-enforced
/// no-replace guarantee if another process creates the destination concurrently.
public enum BackendFilePublication {
    public static func moveExclusively(_ staging: URL, to destination: URL) throws {
        guard staging.isFileURL, destination.isFileURL, !staging.path.contains("\0"), !destination.path.contains("\0") else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let result = staging.withUnsafeFileSystemRepresentation { source in
            destination.withUnsafeFileSystemRepresentation { target in
                renamex_np(source!, target!, UInt32(RENAME_EXCL))
            }
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}
