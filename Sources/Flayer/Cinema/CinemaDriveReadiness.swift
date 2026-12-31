import Foundation

/// A local observation, never a promise that a later network request will succeed.
enum CinemaUseState: Sendable, Equatable {
    case usable, startable, unavailable

    // Presentation policy for a closed helper; the explicit open path may still start it.
    var shownOnline: Bool { self != .unavailable }
    var allowsOpening: Bool { self != .unavailable }
}

struct CinemaReadinessStamp: Equatable, Sendable {
    let registration: UUID?
    let revision: UInt64
    let generation: String?
}

struct CinemaSourceReading: Equatable, Sendable {
    var state: CinemaUseState
    let stamp: CinemaReadinessStamp
}

struct CinemaDriveReadings: Sendable {
    var sources: [String: CinemaSourceReading] = [:]
    /// Share the per-provider observation with the add-source menu.
    var addable: [String: Bool] = [:]

    func applying(_ refusals: [String: CinemaReadinessStamp]) -> [String: CinemaSourceReading] {
        var result = sources
        for (id, refusal) in refusals where result[id]?.state == .usable && result[id]?.stamp == refusal {
            result[id]?.state = .unavailable
        }
        return result
    }
}

extension CinemaLiveRemoteListing {
    func readings(for sources: [CinemaSource], mounts: [URL]) -> CinemaDriveReadings {
        let revision = registry.resolutionCacheRevision
        var result = CinemaDriveReadings()
        var byDrive: [String: (state: CinemaUseState, generation: String?)] = [:]
        for source in sources where source.kind.isRemote || source.kind == .mountedShare {
            var state: CinemaUseState = .unavailable
            var generation: String?
            if source.kind == .mountedShare, let root = try? CinemaPath.localRoot(source.path) {
                state = CinemaVolumeResolver.isMountedShare(root, among: mounts) ? .usable : .unavailable
            } else if let owner = try? registeredProvider(source) {
                var fact = byDrive[owner.id]
                if fact == nil {
                    if let dav = owner as? WebDAVDriveProvider, let status = dav.passiveQuarkSnapshot {
                        let observed = status()
                        generation = observed.generation
                        switch observed.status {
                        case .available, .availableLegacy: state = .usable
                        case .notRunning, .webDAVStopped: state = .startable
                        default: state = .unavailable
                        }
                        result.addable[owner.id] = observed.status != .notInstalled
                    } else {
                        let addable = owner.availability == .ready
                        result.addable[owner.id] = addable
                        state = addable && (owner as? WebDAVDriveProvider)?.passiveScanNotReadyReason == nil
                            ? .usable : .unavailable
                        generation = (owner as? WebDAVDriveProvider)?.quarkFSGeneration?()
                    }
                    fact = (state, generation)
                    byDrive[owner.id] = fact
                }
                if let fact {
                    generation = fact.generation
                    state = .unavailable
                    if fact.state != .unavailable, Self.cinemaKind(for: owner) == source.kind,
                       let root = try? resolvedFolder(for: source, owner: owner, requireOwnership: true),
                       owner.owns(root.url), registry.driveID(of: root.url) == owner.id {
                        state = fact.state
                    }
                }
            }
            result.sources[source.id] = CinemaSourceReading(state: state,
                stamp: .init(registration: source.registrationID, revision: revision, generation: generation))
        }
        return result
    }

    static func cinemaKind(for provider: any RemoteDriveProvider) -> CinemaSourceKind? {
        if provider.id == "quarkfs" { return .quarkFS }
        let scheme = provider.rootFolder.url.scheme?.lowercased()
        if scheme == CloudService.oneDrive.urlScheme { return .oneDrive }
        if scheme == CloudService.googleDrive.urlScheme { return .googleDrive }
        if scheme == "http" || scheme == "https" { return .webDAV }
        return nil
    }
}
