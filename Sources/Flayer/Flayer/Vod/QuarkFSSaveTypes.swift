import Foundation

/// Why the save entry of QuarkFS cannot be used now. Nothing was sent. Stable values: the views find the words.
enum QuarkFSSaveObstacle: Sendable, Equatable {
    case notInstalled
    /// This QuarkFS was made before the save entry existed.
    case tooOld
    case versionNotSupported
    case notRunning
    /// QuarkFS was replaced by a newer copy while the old one kept running.
    case restartRequired
    /// The user has not turned the entry on.
    case disabled
    /// Turned on, but QuarkFS could not open it. Never tell the user to turn it on.
    case enabledUnavailable
}

/// QuarkFS answered and did nothing to the drive.
enum QuarkFSSaveRefusal: Sendable, Equatable {
    enum Destination: String, Sendable {
        case notFound = "not_found", idMismatch = "id_mismatch", ambiguousName = "ambiguous_name"
        case notResolvedWithinLimits = "not_resolved_within_limits"
    }
    enum Share: String, Sendable {
        case tooManyTopLevelItems = "too_many_top_level_items", empty = "empty_share", nameConflict = "name_conflict"
        case changedSinceInspection = "changed_since_inspection", collisionCheckIncomplete = "collision_check_incomplete"
        case own = "own_share"
    }
    enum Unknown: String, Sendable {
        case identityUnavailable = "identity_unavailable", credentialUnavailable = "credential_unavailable", timeout
        case journalCorrupt = "journal_corrupt", collisionCheckIncomplete = "collision_check_incomplete"
    }
    /// `field` is one of the fixed field names of the contract, for example `name` when a file already has the name of a new folder.
    case invalidRequest(field: String?)
    case notSignedIn
    /// QuarkFS is signed in with another account than the one of the chosen folder.
    case accountChanged
    case linkInvalid
    case passcodeRequired
    case passcodeWrong
    case noSpace(requiredBytes: Int64?, freeBytes: Int64?)
    case destinationMissing(Destination?)
    case shareNotSaveable(Share?)
    case rateLimited(retryAfterSeconds: Int?)
    case busy(retryAfterSeconds: Int?)
    /// The two numbers are what Quark answered, for a report; they have no known meaning.
    case unknownCause(Unknown?, httpStatus: Int?, providerCode: Int?)
}

/// Carries no link, passcode, token, folder or file name.
enum QuarkFSSaveError: Error, Sendable, Equatable {
    case unavailable(QuarkFSSaveObstacle)
    case refused(QuarkFSSaveRefusal)
    /// QuarkFS did not get the whole request, so nothing happened.
    case notSent
    /// A call that only reads got no answer that can be used.
    case noAnswer
    /// The drive may have changed. Never send the same write again by itself.
    case outcomeUnknown

    /// QuarkFS said so, or never got the request.
    var meansNothingWasSaved: Bool {
        switch self {
        case .unavailable, .refused, .notSent: true
        case .noAnswer, .outcomeUnknown: false
        }
    }
}
