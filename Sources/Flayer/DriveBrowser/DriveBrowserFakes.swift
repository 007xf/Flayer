import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// In-memory implementations of the drive-browser seam for tests and render fixtures. Deterministic: no timers, no
// network, no disk, no real home folder. Pictures are generated coloured blocks (`DriveFakePictures`).

// MARK: - Generated pictures

enum DriveFakePictures {
    /// A PNG of two coloured blocks whose colours follow from `seed` (FNV-1a). Same seed, same bytes.
    static func block(seed: String, width: Int = 160, height: Int = 90) -> Data {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in seed.utf8 { hash = (hash ^ UInt64(byte)) &* 0x0100_0000_01b3 }
        func channel(_ shift: UInt64) -> CGFloat { CGFloat((hash >> shift) & 0xff) / 255 * 0.6 + 0.2 }
        let base = (channel(0), channel(8), channel(16))
        let band = (min(1, base.0 + 0.25), min(1, base.1 + 0.25), min(1, base.2 + 0.25))
        let width = max(1, width), height = max(1, height)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return Data() }
        context.setFillColor(red: base.0, green: base.1, blue: base.2, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(red: band.0, green: band.1, blue: band.2, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height / 3))
        guard let image = context.makeImage() else { return Data() }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return Data() }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return Data() }
        return data as Data
    }

    static func picture(_ kind: DrivePictureKind, seed: String, width: Int = 160, height: Int = 90) -> DrivePicture {
        DrivePicture(kind: kind, imageData: block(seed: seed, width: width, height: height), pixelWidth: width, pixelHeight: height,
                     cacheKey: "fake:" + kind.rawValue + ":" + DriveBrowserHash.sha256Hex(seed))
    }
}

/// A small lock helper for the fakes (they are `Sendable` classes so that render fixtures can seed them synchronously).
final class DriveFakeLock<State>: @unchecked Sendable {
    private let lock = NSLock()
    private var state: State
    init(_ state: State) { self.state = state }
    func withLock<T>(_ body: (inout State) throws -> T) rethrows -> T { lock.lock(); defer { lock.unlock() }; return try body(&state) }
}

// MARK: - Listing

/// Folders by URL; a folder without an entry lists as empty. `failures` make a folder throw.
final class FakeDriveListing: DriveBrowserListing, @unchecked Sendable {
    private struct State {
        var folders: [URL: [NetworkShareEntry]] = [:]
        var failures: [URL: FlayerError] = [:]
        var listed: [DriveFolderRef] = []
    }
    private let state = DriveFakeLock(State())

    init(folders: [URL: [NetworkShareEntry]] = [:]) { state.withLock { $0.folders = folders } }

    func setEntries(_ entries: [NetworkShareEntry], for folder: URL) { state.withLock { $0.folders[folder] = entries } }
    func setFailure(_ error: FlayerError?, for folder: URL) { state.withLock { $0.failures[folder] = error } }
    /// Every folder listed, in call order.
    var listed: [DriveFolderRef] { state.withLock { $0.listed } }

    func list(_ folder: DriveFolderRef) async throws -> [NetworkShareEntry] {
        try state.withLock { state -> [NetworkShareEntry] in
            state.listed.append(folder)
            if let failure = state.failures[folder.url] { throw failure }
            return state.folders[folder.url] ?? []
        }
    }

    func stableSource(for entry: NetworkShareEntry, in folder: DriveFolderRef) -> MediaSource? {
        DriveStableSources.fromListing(entry, in: folder)
    }
}

/// The stable source a listed entry stands for, built from the entry alone (no network). Remote entries mirror
/// `WebDAVDriveProvider.playbackSource(for:)`, the only provider implementation today.
enum DriveStableSources {
    static func fromListing(_ entry: NetworkShareEntry, in folder: DriveFolderRef) -> MediaSource? {
        guard entry.kind == .media else { return nil }
        let title = entry.url.deletingPathExtension().lastPathComponent
        switch folder.source {
        case .remote(let driveID):
            guard !entry.url.isFileURL else { return nil }
            var source = MediaSource(url: entry.url, kind: .url, title: title)
            source.driveID = driveID
            return source
        case .share, .volume:
            guard entry.url.isFileURL else { return nil }
            return MediaSource(url: entry.url, kind: .file, title: title)
        }
    }
}

// MARK: - Watch state

/// Rows by library path. Implements B4 fully: marking inserts rows for never-played files; history off writes nothing.
final class FakeDriveWatchStore: DriveWatchStateStore, @unchecked Sendable {
    struct MarkCall: Equatable, Sendable { var paths: [String]; var watched: Bool }
    private struct State {
        var rows: [String: DriveWatchState] = [:]
        var historyOn = true
        var queries: [[String]] = []
        var marks: [MarkCall] = []
        var listeners: [UUID: AsyncStream<Void>.Continuation] = [:]
    }
    private let state = DriveFakeLock(State())

    init(rows: [String: DriveWatchState] = [:], historyOn: Bool = true) {
        state.withLock { $0.rows = rows; $0.historyOn = historyOn }
    }

    func setRow(_ row: DriveWatchState?, for path: String) { state.withLock { $0.rows[path] = row } }
    func setHistoryOn(_ on: Bool) { state.withLock { $0.historyOn = on } }
    var rows: [String: DriveWatchState] { state.withLock { $0.rows } }
    var queries: [[String]] { state.withLock { $0.queries } }
    var marks: [MarkCall] { state.withLock { $0.marks } }
    /// Simulates playback or another window changing the library.
    func signalChange() { for listener in state.withLock({ Array($0.listeners.values) }) { listener.yield() } }

    func watchStates(for paths: [String]) async -> [String: DriveWatchState] {
        state.withLock { state in
            state.queries.append(paths)
            return state.rows.filter { paths.contains($0.key) }
        }
    }

    func setWatched(_ sources: [MediaSource], watched: Bool) async -> DriveMarkResult {
        let paths = sources.map(DriveFileIdentity.libraryPath(for:))
        let result: DriveMarkResult = state.withLock { state in
            state.marks.append(MarkCall(paths: paths, watched: watched))
            guard state.historyOn else { return .refusedHistoryOff }
            for path in paths {
                var row = state.rows[path] ?? .unplayed
                row.watched = watched
                row.position = nil
                state.rows[path] = row
            }
            return DriveMarkResult(marked: paths)
        }
        if !result.historyOff { signalChange() }
        return result
    }

    func changes() async -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self)
        let id = UUID()
        continuation.onTermination = { [weak self] _ in self?.state.withLock { $0.listeners[id] = nil } }
        state.withLock { $0.listeners[id] = continuation }
        return stream
    }
}

// MARK: - Pictures

/// Answers from a script; anything not scripted follows the policy: audio -> generated (not video), frame switch off ->
/// generated (frame reading off), otherwise a generated-block drive frame (share frame for shares and volumes).
/// A request scripted as `.loading` stays loading until `resolve(_:with:)`.
final class FakeDrivePictureService: DrivePictureService, @unchecked Sendable {
    private struct Waiting { var id: UUID; var continuation: AsyncStream<DrivePictureState>.Continuation }
    private struct State {
        var script: [DriveFileIdentity: DrivePictureState] = [:]
        var delivered: [DriveFileIdentity: DrivePictureState] = [:]
        var waiting: [DriveFileIdentity: [Waiting]] = [:]
        var requests: [DrivePictureRequest] = []
        var dropped: [DriveFileIdentity] = []
        var policies: [DrivePicturePolicy] = []
        var policy = DrivePicturePolicy()
        var readAgain: [[DriveFileIdentity]] = []
        var status = DrivePictureSessionStatus()
        var countedFailureKeys: [String: DrivePictureFailure] = [:]
        var countedFinishedKeys: Set<String> = []
        var statusListeners: [UUID: AsyncStream<DrivePictureSessionStatus>.Continuation] = [:]
        var folderBatchResets = 0
        var sessionsEnded = 0
    }
    private let state = DriveFakeLock(State())

    init(script: [DriveFileIdentity: DrivePictureState] = [:], status: DrivePictureSessionStatus = .init()) {
        state.withLock { $0.script = script; $0.status = status }
    }

    // Script and inspection.
    func script(_ picture: DrivePictureState?, for identity: DriveFileIdentity) { state.withLock { $0.script[identity] = picture } }
    var requests: [DrivePictureRequest] { state.withLock { $0.requests } }
    /// Identities whose stream was terminated before a final state (the tile left the screen).
    var dropped: [DriveFileIdentity] { state.withLock { $0.dropped } }
    var appliedPolicies: [DrivePicturePolicy] { state.withLock { $0.policies } }
    var readAgainCalls: [[DriveFileIdentity]] { state.withLock { $0.readAgain } }
    var folderBatchResets: Int { state.withLock { $0.folderBatchResets } }
    var sessionsEnded: Int { state.withLock { $0.sessionsEnded } }

    /// Delivers a provisional state (such as `.generated(.waitedTooLong)`) to every stream waiting for `identity`
    /// without finishing the stream or marking the identity as delivered.
    func yieldProvisional(_ provisional: DrivePictureState, for identity: DriveFileIdentity) {
        let waiting: [Waiting] = state.withLock { $0.waiting[identity] ?? [] }
        for entry in waiting { entry.continuation.yield(provisional) }
    }

    /// Delivers a final state to every stream waiting for `identity`.
    func resolve(_ identity: DriveFileIdentity, with final: DrivePictureState) {
        let waiting: [Waiting] = state.withLock { state in
            state.script[identity] = nil
            state.delivered[identity] = final
            return state.waiting.removeValue(forKey: identity) ?? []
        }
        for entry in waiting { entry.continuation.yield(final); entry.continuation.finish() }
    }

    func setStatus(_ status: DrivePictureSessionStatus) {
        let listeners = state.withLock { state in state.status = status; return Array(state.statusListeners.values) }
        for listener in listeners { listener.yield(status) }
    }

    // DrivePictureService

    func pictureStates(for request: DrivePictureRequest) -> AsyncStream<DrivePictureState> {
        let (stream, continuation) = AsyncStream.makeStream(of: DrivePictureState.self)
        let identity = request.identity, token = UUID()
        let final: DrivePictureState = state.withLock { state in
            state.requests.append(request)
            let answer = state.script[identity] ?? Self.unscripted(request, policy: state.policy)
            if answer.isFinal { state.delivered[identity] = answer } else {
                state.waiting[identity, default: []].append(Waiting(id: token, continuation: continuation))
            }
            return answer
        }
        if final.isFinal {
            continuation.yield(final)
            continuation.finish()
        } else {
            continuation.onTermination = { [weak self] termination in
                guard case .cancelled = termination else { return }
                self?.state.withLock { state in
                    guard let index = state.waiting[identity]?.firstIndex(where: { $0.id == token }) else { return }
                    state.waiting[identity]?.remove(at: index)
                    if state.waiting[identity]?.isEmpty == true { state.waiting[identity] = nil }
                    state.dropped.append(identity)
                }
            }
            continuation.yield(.loading)
            if final != .loading { continuation.yield(final) }
        }
        return stream
    }

    func cachedState(for identity: DriveFileIdentity) -> DrivePictureState? {
        state.withLock { $0.script[identity] ?? $0.delivered[identity] }
    }

    var status: DrivePictureSessionStatus { state.withLock { $0.status } }

    func statusUpdates() -> AsyncStream<DrivePictureSessionStatus> {
        let (stream, continuation) = AsyncStream.makeStream(of: DrivePictureSessionStatus.self)
        let id = UUID()
        continuation.onTermination = { [weak self] _ in self?.state.withLock { $0.statusListeners[id] = nil } }
        let current = state.withLock { state in state.statusListeners[id] = continuation; return state.status }
        continuation.yield(current)
        return stream
    }

    func apply(_ policy: DrivePicturePolicy) {
        state.withLock { state in
            state.policy = policy; state.policies.append(policy)
            state.status.pausedForNetworkPlayback = policy.networkMediaOpen
        }
    }

    func allowMeteredReadsForSession() {
        let status = state.withLock { state in state.status.meteredReadsAllowed = true; return state.status }
        setStatus(status)
    }

    func readAgain(_ identities: [DriveFileIdentity]) {
        let updated: DrivePictureSessionStatus? = state.withLock { state in
            state.readAgain.append(identities)
            for identity in identities { state.delivered[identity] = nil }
            guard !identities.isEmpty else { return nil }
            let keySet = Set(identities.map(\.cacheKey))
            let oldStatus = state.status
            let coveredAllCountedFailures = !state.countedFailureKeys.isEmpty
                && state.countedFailureKeys.keys.allSatisfy { keySet.contains($0) }
            for key in keySet {
                state.countedFailureKeys.removeValue(forKey: key)
                if state.countedFinishedKeys.remove(key) != nil {
                    state.status.driveReadsFinished = max(0, state.status.driveReadsFinished - 1)
                    state.status.driveReadsTotal = max(state.status.driveReadsFinished, state.status.driveReadsTotal - 1)
                }
            }
            var counts = DrivePictureFailureCounts()
            for failure in state.countedFailureKeys.values { counts.record(failure) }
            state.status.readFailures = counts
            if !state.status.isReading && coveredAllCountedFailures {
                state.status.driveReadsFinished = 0
                state.status.driveReadsTotal = 0
                state.countedFinishedKeys.removeAll()
            }
            return state.status != oldStatus ? state.status : nil
        }
        if let updated { setStatus(updated) }
    }

    var countedFailureCacheKeys: Set<String> {
        state.withLock { Set($0.countedFailureKeys.keys) }
    }

    func resetFolderBatch() {
        let updated: DrivePictureSessionStatus = state.withLock { state in
            state.folderBatchResets += 1
            state.status.driveReadsFinished = 0
            state.status.driveReadsTotal = 0
            state.status.readFailures = DrivePictureFailureCounts()
            state.countedFailureKeys.removeAll()
            state.countedFinishedKeys.removeAll()
            return state.status
        }
        setStatus(updated)
    }

    func recordRememberedFailures(_ identities: [DriveFileIdentity], known: [DriveFileIdentity: DrivePictureFailure]) {
        guard !identities.isEmpty else { return }
        let updated: DrivePictureSessionStatus? = state.withLock { state in
            let oldStatus = state.status
            for identity in identities where identity.source.isRemote {
                let key = identity.cacheKey
                guard state.countedFailureKeys[key] == nil else { continue }
                let failure: DrivePictureFailure?
                if let knownFailure = known[identity], knownFailure != .notVideo, knownFailure != .metered {
                    failure = knownFailure
                } else if let cached = state.script[identity] ?? state.delivered[identity] {
                    failure = DriveTilePicture.countableFailure(in: cached)
                } else {
                    failure = nil
                }
                if let failure {
                    state.countedFailureKeys[key] = failure
                    state.status.readFailures.record(failure)
                    if state.countedFinishedKeys.insert(key).inserted {
                        state.status.driveReadsFinished += 1
                        state.status.driveReadsTotal += 1
                    }
                }
            }
            return state.status != oldStatus ? state.status : nil
        }
        if let updated { setStatus(updated) }
    }

    func endSession() {
        let waiting: [Waiting] = state.withLock { state in
            state.sessionsEnded += 1
            state.status = DrivePictureSessionStatus()
            state.countedFailureKeys.removeAll()
            state.countedFinishedKeys.removeAll()
            let all = state.waiting.values.flatMap { $0 }
            state.waiting = [:]
            return all
        }
        for entry in waiting { entry.continuation.finish() }
    }

    private static func unscripted(_ request: DrivePictureRequest, policy: DrivePicturePolicy) -> DrivePictureState {
        if request.isAudio { return .generated(.failed(.notVideo)) }
        let source = request.identity.source
        guard policy.readsFrames(from: source) else { return .generated(.frameReadingOff) }
        return .picture(DriveFakePictures.picture(source.isRemote ? .driveFrame : .shareFrame, seed: request.identity.libraryPath))
    }
}

// MARK: - Online lookup

/// Scripted outcomes by query; unscripted queries have no match. Records only the queries that would have been sent.
final class FakeDriveOnlineLookup: DriveOnlineLookup, @unchecked Sendable {
    private struct State {
        var outcomes: [DriveLookupQuery: DriveLookupOutcome] = [:]
        var seasons: [String: [Int: [DriveEpisodeStill]]] = [:]
        var sentQueries: [DriveLookupQuery] = []
        var sentSeasons: [(providerID: String, season: Int)] = []
        var fetchedImages: [DriveArtworkRef] = []
        var storedImages: [DriveArtworkRef: Data] = [:]
    }
    private let state = DriveFakeLock(State())

    init(outcomes: [DriveLookupQuery: DriveLookupOutcome] = [:]) { state.withLock { $0.outcomes = outcomes } }

    func setOutcome(_ outcome: DriveLookupOutcome?, for query: DriveLookupQuery) { state.withLock { $0.outcomes[query] = outcome } }
    /// On the disk already; `imageData` answers without it.
    func setStoredImage(_ data: Data?, for ref: DriveArtworkRef) { state.withLock { $0.storedImages[ref] = data } }
    func setEpisodes(_ episodes: [DriveEpisodeStill], providerID: String, season: Int) {
        state.withLock { $0.seasons[providerID, default: [:]][season] = episodes }
    }
    var sentQueries: [DriveLookupQuery] { state.withLock { $0.sentQueries } }
    var sentSeasons: [(providerID: String, season: Int)] { state.withLock { $0.sentSeasons } }
    var fetchedImages: [DriveArtworkRef] { state.withLock { $0.fetchedImages } }

    func lookup(_ query: DriveLookupQuery, policy: DrivePicturePolicy) async -> DriveLookupOutcome {
        guard policy.allowsOnlineLookup else { return .notAllowed }
        return state.withLock { state in
            state.sentQueries.append(query)
            return state.outcomes[query] ?? .noMatch
        }
    }

    func seasonEpisodes(of match: DriveLookupMatch, season: Int, policy: DrivePicturePolicy) async -> [DriveEpisodeStill] {
        guard policy.allowsOnlineLookup, match.hasEpisodeStills else { return [] }
        return state.withLock { state in
            state.sentSeasons.append((match.providerID, season))
            return state.seasons[match.providerID]?[season] ?? []
        }
    }

    func imageData(_ ref: DriveArtworkRef, policy: DrivePicturePolicy) async -> Data? {
        guard policy.allowsOnlineLookup else { return nil }
        state.withLock { $0.fetchedImages.append(ref) }
        return DriveFakePictures.block(seed: ref.provider + ":" + ref.id)
    }

    func storedImageData(_ ref: DriveArtworkRef, policy: DrivePicturePolicy) async -> Data? {
        policy.allowsOnlineLookup ? state.withLock { $0.storedImages[ref] } : nil
    }
}

extension DriveBrowserServices {
    /// Fakes with empty scripts; tests and fixtures reach each fake through the returned tuple.
    static func fakes(listing: FakeDriveListing = FakeDriveListing(), watch: FakeDriveWatchStore = FakeDriveWatchStore(),
                      pictures: FakeDrivePictureService = FakeDrivePictureService(),
                      lookup: FakeDriveOnlineLookup = FakeDriveOnlineLookup()) -> DriveBrowserServices {
        DriveBrowserServices(listing: listing, watch: watch, pictures: pictures, lookup: lookup)
    }
}
