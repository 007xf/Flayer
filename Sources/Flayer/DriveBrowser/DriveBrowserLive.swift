import Combine
import Foundation
import os

// The minimal live implementation of the drive-browser seam, so that the browser works before the back end (B2-B10)
// lands. It adds no network call and does not touch playback. Every place where it falls short of the spec is marked
// with a comment starting "T21-BE:"; the hand-off file lists them (trial3/accept/t21/handoff-backend.md).

/// Lock-protected live policy holder shared between `LiveDrivePictureService` and `LiveDriveOnlineLookup`,
/// so mid-flight online lookups and disk writes always observe the latest `DrivePicturePolicy` applied via
/// `LiveDrivePictureService.apply(_:)` without altering the `DriveOnlineLookup` seam signature (pct:S9).
final class DriveLivePolicyBox: @unchecked Sendable {
    private let lock: OSAllocatedUnfairLock<DrivePicturePolicy>

    init(_ initial: DrivePicturePolicy = DrivePicturePolicy()) {
        self.lock = OSAllocatedUnfairLock(initialState: initial)
    }

    var current: DrivePicturePolicy {
        get { lock.withLock { $0 } }
        set { lock.withLock { $0 = newValue } }
    }
}

extension DriveBrowserServices {
    /// The app's live drive-browser services: listing through the registered providers and `NetworkShareBrowser`,
    /// watch state from the library, live picture pipeline (online stills/backdrops -> `drive-frames` cache ->
    /// `RemoteMediaCache` cached bytes -> drive/share frames -> generated) and live folder-level online lookup.
    @MainActor
    static func live(library: MediaLibrary,
                     recordsHistory: @escaping @MainActor () -> Bool = { FlayerPreferencesStore.shared.value.persistHistory },
                     drives: @escaping @Sendable () -> [any RemoteDriveProvider] = { RemoteDriveRegistry.live.providers },
                     online: OnlineArtworkService? = nil,
                     remoteCache: RemoteMediaCache? = ArtworkOnlineEnvironment.isIsolated ? nil : .shared) -> DriveBrowserServices {
        let prefs = FlayerPreferencesStore.shared.value
        let policyBox = DriveLivePolicyBox(DrivePicturePolicy(
            persistHistory: recordsHistory(),
            onlineMatching: OnlineArtworkSwitch.shared.isOn,
            onlineNoticeAcknowledged: prefs.onlinePosterNoticeAcknowledged,
            frameReading: prefs.driveFrameReading
        ))
        let lookup = LiveDriveOnlineLookup(online: online ?? FlayerHomeService.defaultOnlineService(),
                                           artworkStore: library.artworkStore,
                                           policyProvider: { policyBox.current })
        let frameCache = DriveFrameCache(directories: library.artworkDirectories)
        let pictures = LiveDrivePictureService(lookup: lookup, frameCache: frameCache, remoteCache: remoteCache,
                                               drives: RemoteDriveRegistry.live, policyBox: policyBox,
                                               driveCoordinator: .shared)
        return DriveBrowserServices(listing: LiveDriveListing(drives: drives),
                                    watch: LiveDriveWatchStore(library: library, recordsHistory: recordsHistory),
                                    pictures: pictures,
                                    lookup: lookup)
    }
}

// MARK: - B1, B2

struct LiveDriveListing: DriveBrowserListing {
    var drives: @Sendable () -> [any RemoteDriveProvider]

    /// Remote folders through their provider (which keeps its own threading); share and volume folders through
    /// `NetworkShareBrowser.list`, which runs off the main actor.
    func list(_ folder: DriveFolderRef) async throws -> [NetworkShareEntry] {
        switch folder.source {
        case .remote(let id):
            guard let provider = drives().first(where: { $0.id == id }) else {
                throw FlayerError(category: .fileNotFound, message: FL("无法读取此文件夹"), recoveries: [.retry])
            }
            return try await provider.list(folder.remoteFolder)
        case .share, .volume:
            return try await NetworkShareBrowser.list(folder.url)
        }
    }

    /// Lists `folder` only when the remote drive or mounted share is already connected (never starts QuarkFS, S3).
    func listIfReady(_ folder: DriveFolderRef) async -> [NetworkShareEntry]? {
        guard !Task.isCancelled else { return nil }
        switch folder.source {
        case .remote(let id):
            guard let provider = drives().first(where: { $0.id == id }) else { return nil }
            return await provider.listIfReady(folder.remoteFolder)
        case .share, .volume:
            guard FileManager.default.fileExists(atPath: folder.url.path) else { return nil }
            return try? await NetworkShareBrowser.list(folder.url)
        }
    }

    func stableSource(for entry: NetworkShareEntry, in folder: DriveFolderRef) -> MediaSource? {
        guard entry.kind == .media else { return nil }
        switch folder.source {
        case .remote(let driveID):
            guard !entry.url.isFileURL, let provider = drives().first(where: { $0.id == driveID }) else { return nil }
            return provider.stableSource(for: entry)
        case .share, .volume:
            guard entry.url.isFileURL else { return nil }
            return MediaSource(url: entry.url, kind: .file, title: entry.url.deletingPathExtension().lastPathComponent)
        }
    }
}

// MARK: - B3, B4, B10

@MainActor
private final class MainActorBoolReader {
    let read: @MainActor () -> Bool
    init(_ read: @escaping @MainActor () -> Bool) { self.read = read }
}

final class LiveDriveWatchStore: DriveWatchStateStore {
    private let library: MediaLibrary
    private let recordsHistory: MainActorBoolReader

    @MainActor
    init(library: MediaLibrary,
         recordsHistory: @escaping @MainActor () -> Bool) {
        self.library = library
        self.recordsHistory = MainActorBoolReader(recordsHistory)
    }

    func watchStates(for paths: [String]) async -> [String: DriveWatchState] {
        await library.watchStates(for: paths)
    }

    func setWatched(_ sources: [MediaSource], watched: Bool) async -> DriveMarkResult {
        guard await MainActor.run(body: { recordsHistory.read() }) else { return .refusedHistoryOff }
        guard !sources.isEmpty else { return DriveMarkResult() }

        // Never stat files on disk when marking (size 0 and NULL date for new rows; a probe or scan fills them later).
        // This avoids serial, uncancellable stats on a dropped SMB/NFS share.
        return await MainActor.run {
            library.setWatched(sources, watched: watched, persistHistory: recordsHistory.read())
        }
    }

    func changes() async -> AsyncStream<Void> {
        await library.watchStateChanges()
    }
}

// MARK: - Passive / generated-only stand-ins (snapshots and tests)

/// Every request answers the generated picture at once; nothing is read, cached or counted.
/// Used by offscreen render fixtures (`NASBrowserState.pictureModel`) and seam tests.
final class GeneratedOnlyDrivePictureService: DrivePictureService {
    func pictureStates(for request: DrivePictureRequest) -> AsyncStream<DrivePictureState> {
        let (stream, continuation) = AsyncStream.makeStream(of: DrivePictureState.self)
        continuation.yield(.generated(.notRead))
        continuation.finish()
        return stream
    }

    func cachedState(for identity: DriveFileIdentity) -> DrivePictureState? { .generated(.notRead) }

    var status: DrivePictureSessionStatus { DrivePictureSessionStatus() }

    func statusUpdates() -> AsyncStream<DrivePictureSessionStatus> {
        let (stream, continuation) = AsyncStream.makeStream(of: DrivePictureSessionStatus.self)
        continuation.yield(DrivePictureSessionStatus())
        return stream
    }

    func apply(_ policy: DrivePicturePolicy) {}
    func allowMeteredReadsForSession() {}
    func readAgain(_ identities: [DriveFileIdentity]) {}
    func endSession() {}
}

/// Passive stand-in that sends no online lookup; used by seam tests.
struct NoDriveOnlineLookup: DriveOnlineLookup {
    func lookup(_ query: DriveLookupQuery, policy: DrivePicturePolicy) async -> DriveLookupOutcome {
        policy.allowsOnlineLookup ? .unavailable : .notAllowed
    }
    func seasonEpisodes(of match: DriveLookupMatch, season: Int, policy: DrivePicturePolicy) async -> [DriveEpisodeStill] { [] }
    func imageData(_ ref: DriveArtworkRef, policy: DrivePicturePolicy) async -> Data? { nil }
}
