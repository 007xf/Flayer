import AppKit
import Darwin
import Foundation
import ImageIO
import Observation

/// A decoded landscape image. The file is optional and its absence says nothing about image quality.
struct TitleStill {
    enum Source: Int, Sendable { case sidecar, mediaServer, tmdb, frame }
    let image: NSImage
    let file: URL?
    let pixelWidth: Int
    let pixelHeight: Int
    let source: Source

    fileprivate var pixels: Int { pixelWidth * pixelHeight }
    fileprivate func allowedFile(_ allowed: Bool) -> Self {
        allowed || file == nil ? self : .init(image: image, file: nil, pixelWidth: pixelWidth, pixelHeight: pixelHeight, source: source)
    }
    fileprivate func withFile(_ next: URL?) -> Self {
        file == next ? self : .init(image: image, file: next, pixelWidth: pixelWidth, pixelHeight: pixelHeight, source: source)
    }
}

enum TitleStillSubject: Hashable, Sendable {
    case home(HomeTitle), cinema(CinemaTitle), drive(DriveLookupQuery), chart(VodChartEntry), server(UUID, MediaServerItem)

    private enum ID: Hashable {
        case home(String, URL), cinema(String, String?), drive(DriveLookupQuery), chart(Int, String?), server(UUID, String, String?, String?)
    }
    private var identity: ID {
        switch self {
        case .home(let t): return .home(t.key, t.resumeItem.url)
        case .cinema(let t): return .cinema(t.id, t.primaryEntry?.id)
        case .drive(let q): return .drive(q)
        case .chart(let e): return .chart(e.id, e.backdropPath)
        case .server(let a, let i): return .server(a, i.id, i.backdropReference?.itemID, i.backdropReference?.tag)
        }
    }
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.identity == rhs.identity }
    func hash(into hasher: inout Hasher) { hasher.combine(identity) }
}

@MainActor @Observable
private final class TitleStillChartPermission {
    var allows: @MainActor () -> Bool = { false }
}

@MainActor
final class TitleStillService {
    typealias Match = (media: TMDBMediaType, id: String, backdrop: TMDBDetailImage?)
    enum SourceLocation<Value> {
        case known(Value)
        case absent
        case unknown

        var isAbsent: Bool {
            if case .absent = self { return true }
            return false
        }
    }
    struct Location {
        var sidecar: SourceLocation<URL> = .unknown
        var match: SourceLocation<Match> = .unknown
        var localFrame: SourceLocation<URL> = .unknown
        var driveFrame: SourceLocation<DriveFileIdentity> = .unknown
        var uncertain: Bool = false
    }
    struct Candidate {
        let subject: TitleStillSubject
        let url: URL
        let date: Date
        /// False: the file may be shown for its folder but is not remembered as the subject's picture.
        var mayStandForSubject = true
    }
    struct Inputs {
        let store: ArtworkStore?
        let client: @MainActor () -> TMDBClient?
        let history: @MainActor () -> Bool
        let allows: @MainActor (TitleStillSubject) -> Bool
        let server: @MainActor (UUID) -> MediaServerClient?
        let locate: @MainActor (TitleStillSubject, Bool) async -> Location
        let localFrame: @MainActor (URL) async -> FlayerThumbnailCache.StillFrameResult
        let driveFrame: @MainActor (DriveFileIdentity) async -> DriveFrameCache.StoredStillResult
        let candidates: @MainActor (DriveFolderRef) async -> [Candidate]
        /// Returns only an already loaded browser; registering a still cannot open its owner.
        var loadedBrowser: @MainActor () -> NASBrowserState? = { nil }
        var variant: @MainActor (TitleStillSubject) -> AnyHashable? = { _ in nil }
        /// The stored match alone, without locating the subject's files, for `newest(in:)`. nil takes the match of `locate`.
        var storedMatch: (@MainActor (TitleStillSubject) async -> SourceLocation<Match>)? = nil
        var sidecar: @MainActor (URL) async -> CatalogArtwork.BackdropResult = { url in
            await CatalogArtwork.backdropResult(for: url, parsed: MediaTitleParser.parse(url: url))
        }
        /// `newest(in:)` only. The flag says that the volume did not answer; a missing or unusable file does not set it.
        var sidecarProbe: @MainActor (URL) async -> (result: CatalogArtwork.BackdropResult, volumeUnresponsive: Bool) = { url in
            await CatalogArtwork.backdropProbe(for: url, parsed: MediaTitleParser.parse(url: url))
        }
        var sidecarVolume: @MainActor (URL) async -> String = { await StillLocalIOPool.shared.volumeKey(for: $0) }
        var details: (@MainActor (TMDBMediaType, String, String, Int, TMDBClient, @escaping @Sendable () async -> Bool, @escaping @Sendable () async -> Bool) async throws -> TMDBTitleDetails)? = nil
        var now: @MainActor () -> Date = { Date() }
        /// Whether what the online services gave for a title of the library may be shown now. Refused until wired.
        var allowsStored: @MainActor () -> Bool = { false }
        /// Where `storedStills` reads the matches; tests count and hold the reads.
        var matches: @Sendable (ArtworkStore) -> any StoredMatchReading = { $0 }
    }
    private let inputs: Inputs
    /// The chart owner supplies the same live predicate as its posters (including anime mode). Fail closed until wired.
    private let chartPermission = TitleStillChartPermission()
    var chartAllowsTMDBPicture: @MainActor () -> Bool {
        get { chartPermission.allows }
        set { chartPermission.allows = newValue }
    }
    private enum Identity: Equatable {
        case sidecar(URL, String), tmdb(TMDBMediaType, String, String)
        case server(UUID, ObjectIdentifier, String, String), frame(URL?)
    }
    @MainActor @Observable fileprivate final class Revision { var value = 0 }
    @MainActor private final class Interest {
        let revision = Revision()
        let driveKey: String?
        var age: UInt64 = 0
        var answer: (generation: Int, variant: AnyHashable?, picture: Identity?)?
        var lastGain: (generation: Int, fact: LiveDriveOnlineLookup.StillFact)?
        init(_ subject: TitleStillSubject) {
            if case .drive(let q) = subject, q.unitKey == nil { driveKey = q.titleKey } else { driveKey = nil }
        }
    }
    private var interests: [TitleStillSubject: Interest] = [:]
    private var interestClock: UInt64 = 0
    private static let listeners = NSHashTable<TitleStillService>.weakObjects()
    private static let interestLimit = 128

    /// Only this subject is observed; a revision read resolves no source.
    /// A new drive match wakes an absent/uncertain answer or a stand-in frame, but not a sidecar.
    /// The same match (including one whose picture failed) or loss of its direct path stays quiet.
    /// A different match wakes a prior TMDB answer; the same already-known TMDB picture does not.
    func revision(of subject: TitleStillSubject) -> Int { interest(for: subject)?.revision.value ?? 0 }

    private func interest(for subject: TitleStillSubject) -> Interest? {
        let entry: Interest
        if let known = interests[subject] {
            entry = known
        } else {
            switch subject {
            case .drive: break
            case .server(_, let item) where item.backdropReference != nil: break
            default: return nil
            }
            if interests.isEmpty { Self.listeners.add(self) }
            if interests.count >= Self.interestLimit, let oldest = interests.min(by: { $0.value.age < $1.value.age }) {
                interests.removeValue(forKey: oldest.key)
            }
            entry = Interest(subject)
            interests[subject] = entry
        }
        interestClock &+= 1
        entry.age = interestClock
        return entry
    }

    private func knownPicture(for subject: TitleStillSubject, interest: Interest) -> Identity? {
        if let answer = interest.answer, answer.generation == generation {
            // A finished negative/uncertain read counts, even if an older bitmap remains decoded.
            return answer.variant == inputs.variant(subject) ? answer.picture : nil
        }
        return remembered(subject)?.identity
    }

    /// The source collects receipts immediately before an automatic write. The actual readable
    /// match is compared off the main actor and the origin is rechecked at delivery.
    static func driveWatches(_ source: LiveDriveOnlineLookup, _ keys: Set<String>) -> [LiveDriveOnlineLookup.StillWatch] {
        var watches: [LiveDriveOnlineLookup.StillWatch] = []
        for service in listeners.allObjects
        where (service.inputs.loadedBrowser()?.services?.lookup as? LiveDriveOnlineLookup) === source {
            for (subject, interest) in service.interests {
                guard let key = interest.driveKey, keys.contains(key), case .drive(let q) = subject,
                      service.permitted(subject) else { continue }
                watches.append(.init(query: q) { [weak service, weak interest, weak source] fact, gen in
                    guard let service, let interest, let source, service.interests[subject] === interest,
                          (service.inputs.loadedBrowser()?.services?.lookup as? LiveDriveOnlineLookup) === source,
                          service.generation == gen, service.permitted(subject),
                          !(interest.lastGain?.generation == gen && interest.lastGain?.fact == fact) else { return }
                    interest.lastGain = (gen, fact)
                    switch service.knownPicture(for: subject, interest: interest) {
                    case .sidecar: return
                    case .tmdb(let media, let id, let path) where media == fact.media && id == fact.id
                        && (fact.path == nil || fact.path == path): return
                    default: interest.revision.value &+= 1
                    }
                })
            }
        }
        return watches
    }

    static func serverAvailable(_ client: MediaServerClient, in browser: NASBrowserState) {
        let id = client.account.id
        for service in listeners.allObjects where service.inputs.loadedBrowser() === browser && service.inputs.server(id) === client {
            for (subject, interest) in service.interests {
                guard case .server(let owner, let item) = subject, owner == id, let ref = item.backdropReference,
                      service.permitted(subject) else { continue }
                let current = Identity.server(id, ObjectIdentifier(client), ref.itemID, ref.tag)
                if service.knownPicture(for: subject, interest: interest) != current { interest.revision.value &+= 1 }
            }
        }
    }

    private struct Picture {
        let value: TitleStill
        let identity: Identity
    }
    @MainActor private final class Cycle {
        var superseded = false
        var sawDenied = false
    }
    private struct Entry { let picture: Picture; let gen: Int; let variant: AnyHashable?; let cost: Int; var age: UInt64 }
    @MainActor private final class Display {
        var best: Picture?
        var visible = false
        var observedDenial = false
        var pausedForRevocation = false
    }
    private var decoded: [TitleStillSubject: Entry] = [:], bytes = 0, tick: UInt64 = 0
    private static let memoryLimit = 64 * 1024 * 1024
    private typealias Sink = AsyncStream<TitleStill?>.Continuation
    private var generation: Int { inputs.store?.currentGeneration ?? 0 }
    private typealias Permit = @MainActor @Sendable () -> Bool
    private enum Key: Hashable {
        case image(Int, URL), server(Int, UUID, ObjectIdentifier, String, String), details(Int, TMDBMediaType, String, String)
    }
    private enum Payload { case image(NormalizedArtwork, URL?), details(TMDBTitleDetails) }
    private typealias Fetch = @MainActor (@escaping @Sendable () async -> Bool) async throws -> Payload
    @MainActor private final class Flight {
        var waiters: [UUID: (Permit, CheckedContinuation<Payload?, Never>)] = [:]
        let fetch: Fetch
        var running: Task<Void, Never>?
        init(_ fetch: @escaping Fetch) { self.fetch = fetch }
    }
    private var flights: [Key: Flight] = [:], waiting: [Key] = [], running = 0
    private var failures: [Key: Date] = [:]
    private var rewrittenMissingFiles: Set<String> = []
    init(_ inputs: Inputs) { self.inputs = inputs }

    private func permitted(_ s: TitleStillSubject) -> Bool {
        if case .chart = s, !chartAllowsTMDBPicture() { return false }
        return inputs.allows(s)
    }

    private static func hasNoOnlineSource(_ s: TitleStillSubject) -> Bool {
        switch s {
        case .chart(let e):
            return e.backdropPath.flatMap { TMDBDetailImage(kind: .backdrop, path: $0) } == nil
        case .cinema(let t):
            return t.asHomeTitle() == nil && t.memberFilms.isEmpty && !t.entries.isEmpty
                && t.entries.allSatisfy { $0.vod != nil || $0.creator != nil }
        default:
            return false
        }
    }

    /// No disk, listing, decoder or provider calls on the first-frame path.
    func cached(_ subject: TitleStillSubject) -> TitleStill? {
        guard let picture = remembered(subject) else { return nil }
        // The drive's shared-store writer can update a match without invalidating a
        // poster entry. A cold synchronous first frame cannot prove that identity;
        // updates resolves the existing match before emitting its memory bitmap.
        if case .drive = subject, picture.value.source == .tmdb { return nil }
        return picture.value.allowedFile(inputs.history())
    }

    private func remembered(_ subject: TitleStillSubject) -> Picture? {
        guard var entry = decoded[subject], entry.gen == generation, entry.variant == inputs.variant(subject) else { return nil }
        if entry.picture.value.source == .tmdb || entry.picture.value.source == .mediaServer {
            guard permitted(subject) else { return nil }
        }
        tick &+= 1; entry.age = tick; decoded[subject] = entry
        return entry.picture
    }

    private func remember(_ picture: Picture, for s: TitleStillSubject, gen: Int) {
        let value = picture.value
        let cg = value.image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        let cost = max(value.pixels * 4, cg.map { $0.bytesPerRow * $0.height } ?? 0)
        guard cost <= Self.memoryLimit else { return }
        // A slower reader must not put a weaker picture over a better one that another reader stored meanwhile.
        if let held = remembered(s), held.value.source.rawValue < value.source.rawValue { return }
        if let old = decoded.removeValue(forKey: s) { bytes -= old.cost }
        while bytes + cost > Self.memoryLimit, let oldest = decoded.min(by: { $0.value.age < $1.value.age }) {
            bytes -= oldest.value.cost; decoded[oldest.key] = nil
        }
        tick &+= 1; bytes += cost; decoded[s] = .init(picture: picture, gen: gen, variant: inputs.variant(s), cost: cost, age: tick)
    }

    private func forget(_ subject: TitleStillSubject, source: TitleStill.Source) {
        if let entry = decoded[subject], entry.picture.value.source == source {
            bytes -= entry.cost; decoded[subject] = nil
        }
    }

    func updates(for subject: TitleStillSubject) -> AsyncStream<TitleStill?> {
        let tracking = interest(for: subject)
        return AsyncStream { sink in
            let gen = generation
            let task = Task { @MainActor [weak self] in
                guard let self else { sink.finish(); return }
                let display = Display()
                defer { sink.finish() }
                while !Task.isCancelled, generation == gen {
                    let selected = inputs.variant(subject), allowed = permitted(subject)
                    if !allowed && !Self.hasNoOnlineSource(subject) { display.observedDenial = true }
                    // A parked picture remains on screen, not replaced by a refusal.
                    if display.pausedForRevocation && !allowed {
                        await FlayerObservation.nextChange { _ = self.permitted(subject); _ = self.inputs.variant(subject) }
                        continue
                    }
                    if allowed { display.pausedForRevocation = false }
                    let cycle = Cycle()
                    let reader = Task { @MainActor in
                        await self.produce(subject, gen: gen, selected: selected, allowed: allowed, display: display, sink: sink)
                    }
                    // Cancel a superseded reader as soon as an observed *relevant* decision or
                    // gate changes; a change elsewhere in the library does not end this stream.
                    let watcher = Task { @MainActor in
                        while !Task.isCancelled {
                            if self.inputs.variant(subject) != selected || self.permitted(subject) != allowed {
                                cycle.superseded = true
                                cycle.sawDenied = !self.permitted(subject)
                                reader.cancel(); return
                            }
                            await FlayerObservation.nextChange {
                                _ = self.inputs.variant(subject); _ = self.permitted(subject)
                            }
                        }
                    }
                    await withTaskCancellationHandler {
                        await reader.value
                    } onCancel: { reader.cancel(); watcher.cancel() }
                    watcher.cancel()
                    guard !Task.isCancelled, generation == gen else { return }
                    if permitted(subject) != allowed {
                        if allowed { display.observedDenial = true; display.pausedForRevocation = display.visible }
                        // Also with nothing shown yet: the next pass reads the sources that need no permission.
                        continue
                    }
                    if cycle.sawDenied { display.observedDenial = true }
                    if cycle.superseded || inputs.variant(subject) != selected {
                        if !permitted(subject) && display.visible { display.pausedForRevocation = true }
                        if permitted(subject) || display.visible || inputs.variant(subject) != selected { continue }
                    }
                    if let tracking, interests[subject] === tracking {
                        tracking.answer = (gen, selected, display.best?.identity)
                        if display.best == nil { tracking.lastGain = nil }
                    }
                    return
                }
            }
            sink.onTermination = { _ in task.cancel() }
        }
    }

    private func tmdbIdentity(_ match: Match, image: TMDBDetailImage) -> Identity {
        .tmdb(match.media, match.id, image.path)
    }

    private func matches(_ identity: Identity, _ match: Match?) -> Bool {
        guard let match, case .tmdb(let media, let id, let path) = identity, media == match.media, id == match.id else { return false }
        return match.backdrop?.path == path
    }

    private func produce(_ s: TitleStillSubject, gen: Int, selected: AnyHashable?, allowed: Bool,
                         display: Display, sink: Sink) async {
        var uncertain = display.observedDenial
        func active() -> Bool { !Task.isCancelled && generation == gen && inputs.variant(s) == selected && permitted(s) == allowed }
        func emit(_ candidate: Picture?) {
            guard active(), let candidate else { return }
            let v = candidate.value
            guard v.pixelHeight > 0, v.pixelWidth >= v.pixelHeight,
                  v.source != .tmdb && v.source != .mediaServer || permitted(s) else { return }
            if let best = display.best {
                // Same identity: no downgrade/double emission, except the backing-file permission
                // of a visible local picture may change without changing its pixels.
                if candidate.identity == best.identity && v.source == best.value.source && v.pixels <= best.value.pixels { return }
                if v.source.rawValue > best.value.source.rawValue { return }
            }
            guard case .terminated = sink.yield(v.allowedFile(inputs.history())) else {
                display.best = candidate; display.visible = true
                remember(candidate, for: s, gen: gen); return
            }
        }
        let prior = remembered(s)
        if prior?.value.source == .sidecar || prior?.value.source == .frame { emit(prior) }
        if case .chart(let e) = s, e.backdropPath.flatMap({ TMDBDetailImage(kind: .backdrop, path: $0) }) == nil {
            if active() { sink.yield(nil) }; return
        }
        if case .server(let id, let item) = s {
            guard active(), permitted(s), let client = inputs.server(id) else { return }
            guard let ref = item.backdropReference else { if !uncertain { sink.yield(nil) }; return }
            let identity = Identity.server(id, ObjectIdentifier(client), ref.itemID, ref.tag)
            if let prior, prior.identity == identity { emit(prior); return }
            let key = Key.server(gen, id, ObjectIdentifier(client), ref.itemID, ref.tag)
            let payload = await request(key, allow: { [weak self] in self?.generation == gen && self?.permitted(s) == true && self?.inputs.server(id) === client }) { check in
                guard await check() else { throw CancellationError() }
                let data = try await client.image(itemID: ref.itemID, tag: ref.tag, width: 2400, kind: .backdrop)
                guard await check() else { throw CancellationError() }
                let pic = try await Task.detached { try ArtworkImageNormalizer.normalize(data, boxWidth: 2400, boxHeight: 2400) }.value
                return .image(pic, nil)
            }
            guard active(), permitted(s) else { return }
            if case .image(let pic, _) = payload, let v = await Self.make(pic, file: nil, source: .mediaServer) {
                emit(.init(value: v, identity: identity))
            }
            return
        }
        let location = await inputs.locate(s, allowed)
        guard active() else { return }
        if location.uncertain { uncertain = true }
        switch location.sidecar {
        case .known(let u) where u.isFileURL:
            switch await inputs.sidecar(u) {
            case .found(let file, let art, let stamp):
                guard active() else { return }
                let identity = Identity.sidecar(file, stamp)
                if display.best?.identity == identity { return }
                if let v = await Self.make(art, file: file, source: .sidecar) {
                    emit(.init(value: v, identity: identity))
                    if display.best?.identity == identity { return }
                }
                uncertain = true
            case .absent:
                guard active() else { return }
                if display.best?.value.source == .sidecar { display.best = nil }
                forget(s, source: .sidecar)
            case .unavailable:
                guard active() else { return }
                uncertain = true
            }
        case .known, .absent:
            if display.best?.value.source == .sidecar { display.best = nil }
            forget(s, source: .sidecar)
        case .unknown:
            // Cannot inspect side-cars (e.g. drive title outside open page/listing, or no collection part).
            // Never take away a remembered side-car or certify absence.
            uncertain = true
        }
        // For remote memory, resolve this owner's current match *before* yielding. A
        // matching revision alone is not evidence that an old path belongs to the film.
        switch location.match {
        case .known(let match):
            if let best = display.best, best.value.source == .tmdb, !matches(best.identity, match) {
                display.best = nil; forget(s, source: .tmdb)
            }
            // Also forget what was never shown here, or `cached` gives it out when the new download fails.
            // A match without a stored backdrop path can only be compared by its title.
            if let held = decoded[s]?.picture, case .tmdb(let media, let id, let path) = held.identity,
               media != match.media || id != match.id || match.backdrop.map({ $0.path != path }) == true {
                forget(s, source: .tmdb)
            }
            if let prior, prior.value.source == .tmdb, matches(prior.identity, match), allowed { emit(prior) }
            if !allowed { uncertain = true }
        case .absent:
            if display.best?.value.source == .tmdb { display.best = nil }
            forget(s, source: .tmdb)
        case .unknown:
            uncertain = true
        }

        switch location.driveFrame {
        case .known(let identity):
            // A shown frame may be of another file with the same title, so it is compared too.
            if display.best.map({ $0.value.source == .frame }) ?? true {
                switch await inputs.driveFrame(identity) {
                case .found(let p, let file):
                    guard active() else { return }
                    if display.best?.identity == .frame(file) { break }
                    if let decoded = await Task.detached(priority: .utility, operation: { Self.bitmap(p.imageData) }).value {
                        guard active() else { return }
                        emit(.init(value: Self.still(decoded, file: file, source: .frame), identity: .frame(file)))
                    } else {
                        uncertain = true
                    }
                case .absent:
                    guard active() else { return }
                    if display.best?.value.source == .frame { display.best = nil; forget(s, source: .frame) }
                case .unavailable:
                    guard active() else { return }
                    uncertain = true
                }
            }
        case .absent:
            break
        case .unknown:
            uncertain = true
        }
        if case .known(let match) = location.match, allowed {
            let remote = await backdrop(match, subject: s, gen: gen, storedOnly: false, display: display, onStored: emit)
            guard active() else { return }
            switch remote { case .found(let v): emit(v); case .failed: uncertain = true; case .absent: break }
            if display.best?.value.source == .tmdb { return }
        }
        switch location.localFrame {
        case .known(let u) where u.isFileURL:
            if display.best == nil {
                switch await localFrame(u) {
                case .found(let image, let file):
                    guard active() else { return }
                    if let rep = image.representations.max(by: { $0.pixelsWide < $1.pixelsWide }), rep.pixelsWide > 0, rep.pixelsHigh > 0 {
                        emit(.init(value: .init(image: image, file: file, pixelWidth: rep.pixelsWide, pixelHeight: rep.pixelsHigh, source: .frame), identity: .frame(u)))
                    } else { uncertain = true }
                case .absent: break
                case .unavailable: uncertain = true
                }
            }
        case .known, .absent:
            break
        case .unknown:
            uncertain = true
        }
        if display.best == nil, !uncertain, active(), (allowed || location.match.isAbsent) { sink.yield(nil) }
    }

    private func inMemoryTMDB(_ identity: Identity, subject: TitleStillSubject, display: Display?, gen: Int) -> Picture? {
        if let best = display?.best, best.identity == identity { return best }
        if let own = remembered(subject), own.identity == identity { return own }
        if let shared = decoded.values.first(where: { $0.gen == gen && $0.picture.identity == identity }) {
            return shared.picture
        }
        return nil
    }

    private func existingStillFile(key: String, gen: Int, gate: @escaping Permit) async -> URL? {
        guard !Task.isCancelled, gate(), inputs.history(), let cache = inputs.store?.stillCache else { return nil }
        let file = await Task.detached(priority: .utility) { () -> URL? in
            guard await gate() else { return nil }
            return cache.imageFile(key: key, generation: gen)
        }.value
        guard !Task.isCancelled, gate(), inputs.history() else { return nil }
        return file
    }

    private enum Result { case found(Picture), absent, failed }
    private func backdrop(_ match: Match, subject s: TitleStillSubject, gen: Int, storedOnly: Bool,
                          display: Display? = nil, onStored: ((Picture?) -> Void)? = nil) async -> Result {
        let selected = inputs.variant(s)
        let gate: Permit = { [weak self] in self?.generation == gen && self?.permitted(s) == true && self?.inputs.variant(s) == selected }
        guard !Task.isCancelled, gate() else { return .failed }
        let language = TMDBDetailLanguage.interfaceCode(FlayerL10n.current.rawValue)
        let store = inputs.store
        var image = match.backdrop
        if image == nil {
            let canRead = inputs.history()
            let saved = await Task.detached { () -> TitleDetailCache.Entry<TMDBTitleDetails>? in
                guard canRead, let cache = store?.detailCache else { return nil }
                var isDrive = false
                if case .drive = s { isDrive = true }
                return Self.savedDetails(match.media, match.id, language, isDrive: isDrive, in: cache, generation: gen)
            }.value
            guard !Task.isCancelled, gate() else { return .failed }
            if let saved, saved.expiresAt > Date() || storedOnly { image = saved.value.backdrop }
            else if storedOnly { return .absent }
            else {
                if let previous = saved?.value.backdrop, let old = await storedPicture(previous, match: match, gen: gen, gate: gate) {
                    guard !Task.isCancelled, gate() else { return .failed }
                    onStored?(old)
                }
                guard !Task.isCancelled, gate(), let client = inputs.client() else { return .failed }
                let details = inputs.details
                let subjectPermitted: @Sendable () async -> Bool = { [weak self] in
                    await MainActor.run { [weak self] in
                        guard let self else { return false }
                        return self.generation == gen && self.permitted(s) && self.inputs.history()
                    }
                }
                let payload = await request(.details(gen, match.media, match.id, language), allow: gate) { check in
                    // The live session provides the title page's single write-through path.
                    // A rig may provide a cache-free transport for isolated service tests.
                    if let details {
                        return .details(try await details(match.media, match.id, language, gen, client, check, subjectPermitted))
                    }
                    return .details(try await client.titleDetails(media: match.media, providerID: match.id, language: language, isAllowed: check))
                }
                guard !Task.isCancelled, gate() else { return .failed }
                if case .details(let details) = payload { image = details.backdrop }
                else if let old = saved?.value.backdrop { image = old } else { return .failed }
            }
        }
        guard let image, let url = image.originalStillURL else { return .absent }
        let key = LiveDriveOnlineLookup.sharedImageCacheKey(service: .tmdb, url: url)
        let target = tmdbIdentity(match, image: image)
        let memory = inMemoryTMDB(target, subject: s, display: display, gen: gen)
        if let memory {
            if !inputs.history() {
                let fileless = Picture(value: memory.value.withFile(nil), identity: target)
                remember(fileless, for: s, gen: gen)
                return .found(fileless)
            }
            if let existing = await existingStillFile(key: key, gen: gen, gate: gate) {
                let updated = Picture(value: memory.value.withFile(existing), identity: target)
                remember(updated, for: s, gen: gen)
                return .found(updated)
            }
            guard !Task.isCancelled, gate() else { return .failed }
            if storedOnly || rewrittenMissingFiles.contains(key) {
                let fileless = Picture(value: memory.value.withFile(nil), identity: target)
                remember(fileless, for: s, gen: gen)
                return .found(fileless)
            }
        } else if let v = await storedPicture(image, match: match, gen: gen, gate: gate) {
            return .found(v)
        }
        guard !Task.isCancelled, gate() else { return .failed }
        guard !storedOnly, let client = inputs.client(), gate() else { return storedOnly ? .absent : .failed }
        let payload = await request(.image(gen, url), allow: gate) { [weak self] check in
            guard let self else { throw CancellationError() }
            let pic = try await client.largeStill(image, isAllowed: check)
            guard client.detailCacheDataIsSafe(pic.data), await check() else { throw CancellationError() }
            let file = await self.persist(pic, key: key, gen: gen, permitted: check)
            guard await check() else { throw CancellationError() }
            return .image(pic, file)
        }
        guard !Task.isCancelled, gate() else { return .failed }
        if memory != nil { rewrittenMissingFiles.insert(key) }
        guard case .image(let pic, let file) = payload,
              let value = await Self.make(pic, file: file, source: .tmdb), !Task.isCancelled, gate() else {
            if let memory {
                let fileless = Picture(value: memory.value.withFile(nil), identity: target)
                remember(fileless, for: s, gen: gen)
                return .found(fileless)
            }
            return .failed
        }
        let result = Picture(value: value, identity: target)
        if memory != nil { remember(result, for: s, gen: gen) }
        return .found(result)
    }

    /// The details of a match on this disk. Expired ones are given too: whoever asks only for what is stored takes them.
    private nonisolated static func savedDetails(_ media: TMDBMediaType, _ id: String, _ language: String, isDrive: Bool, in cache: TitleDetailCache,
                                                 generation: Int) -> TitleDetailCache.Entry<TMDBTitleDetails>? {
        let key = "\(media.rawValue)/\(id)/\(language)"
        let saved = cache.read(TMDBTitleDetails.self, key: key, generation: generation)
        if let saved, saved.expiresAt > Date() { return saved }
        if isDrive, let other = cache.read(TMDBTitleDetails.self, key: "drive/title/" + key, generation: generation), other.expiresAt > Date() { return other }
        return saved
    }

    /// The cache performs atomic writes and the prune under its clear lock. Only a shared
    /// flight writes, so different readers cannot race a corrupt old jpg against a fresh png.
    /// A revoked sole owner (or history withdrawal) removes only the bytes this flight wrote.
    private func persist(_ picture: NormalizedArtwork, key: String, gen: Int,
                         permitted: @escaping @Sendable () async -> Bool) async -> URL? {
        guard inputs.history(), let cache = inputs.store?.stillCache, generation == gen, await permitted() else { return nil }
        let historyAllowed: Permit = { [weak self] in
            self?.generation == gen && self?.inputs.history() == true
        }
        let file = await Task.detached(priority: .utility) { () -> URL? in
            guard await permitted(), await historyAllowed() else { return nil }
            // If a stale file was not decodable, don't prefer it simply because it exists.
            // Remove the invalid old extension as well when the new format differs.
            let old = cache.imageFile(key: key, generation: gen)
            if let old, old.pathExtension != picture.fileExtension,
               (try? ArtworkImageNormalizer.readBoundedStillFile(old)).flatMap(Self.bitmap) == nil {
                _ = cache.clears.withGeneration(gen) { cache.files.remove(old); return true }
            }
            return cache.write(picture.data, key: key, extension: picture.fileExtension, generation: gen)
        }.value
        guard let file else { return nil }
        if await permitted(), inputs.history(), generation == gen, !Task.isCancelled { return file }
        await Task.detached(priority: .utility) {
            // Read and verify ownership outside `ClearCounter`, then check the same inode under the generation lock.
            var before = stat()
            guard stat(file.path, &before) == 0,
                  (try? ArtworkImageNormalizer.readBoundedStillFile(file)) == picture.data else { return }
            _ = cache.clears.withGeneration(gen) {
                var current = stat()
                if stat(file.path, &current) == 0,
                   current.st_dev == before.st_dev, current.st_ino == before.st_ino {
                    cache.files.remove(file)
                }
                return true
            }
        }.value
        return nil
    }

    private func storedPicture(_ image: TMDBDetailImage, match: Match, gen: Int, gate: @escaping Permit) async -> Picture? {
        guard !Task.isCancelled, gate(), inputs.history(), let cache = inputs.store?.stillCache, let url = image.originalStillURL else { return nil }
        let key = LiveDriveOnlineLookup.sharedImageCacheKey(service: .tmdb, url: url)
        let decoded = await Task.detached(priority: .utility) { () -> (DecodedPoster, URL)? in
            guard await gate(), let file = cache.imageFile(key: key, generation: gen),
                  let data = try? ArtworkImageNormalizer.readBoundedStillFile(file), let bitmap = Self.bitmap(data) else { return nil }
            return (bitmap, file)
        }.value
        guard !Task.isCancelled, gate(), inputs.history(), let (decoded, file) = decoded else { return nil }
        return .init(value: Self.still(decoded, file: file, source: .tmdb), identity: tmdbIdentity(match, image: image))
    }

    /// The stills that are on this disk already, by the key of the question: one read for a whole page. Nothing is fetched, no frame is taken and no
    /// folder is looked into. Empty while the online services may not be asked; whoever shows a file asks that again.
    func storedStills(for queries: [StoredStillQuery]) async -> StoredStills {
        guard !queries.isEmpty, inputs.history(), inputs.allowsStored(), let store = inputs.store else { return StoredStills() }
        let asked = generation, matches = inputs.matches, language = TMDBDetailLanguage.interfaceCode(FlayerL10n.current.rawValue)
        let answer = await Task.reading(priority: .userInitiated) { () -> StoredStills in
            let cache = store.stillCache, details = store.detailCache, facts = StoredMatchFacts(for: queries, from: matches(store))
            var answer = StoredStills()
            for query in queries where !HomeModelBuilder.isNetworkKey(query.key) {
                if Task.isCancelled { break }
                answer.decisions[query.key] = StoredMatchDecision(facts.records[query.key])
                guard let found = facts.still(key: query.key, members: query.memberKeys, media: query.isSeries ? .tv : .movie, partID: nil) else { continue }
                // Where the match has no path, the title page takes the one of the details it read once.
                let backdrop = found.backdrop
                    ?? Self.savedDetails(found.match.media, found.match.id, language, isDrive: false, in: details, generation: asked)?.value.backdrop
                guard let url = backdrop?.originalStillURL else { continue }
                answer.files[query.key] = cache.imageFile(key: LiveDriveOnlineLookup.sharedImageCacheKey(service: .tmdb, url: url), generation: asked)
            }
            return answer
        }
        return !Task.isCancelled && generation == asked && inputs.history() && inputs.allowsStored() ? answer : StoredStills()
    }

    private static func still(_ decoded: DecodedPoster, file: URL?, source: TitleStill.Source) -> TitleStill {
        let bitmap = decoded.image
        return .init(image: NSImage(cgImage: bitmap, size: .zero), file: file, pixelWidth: bitmap.width, pixelHeight: bitmap.height, source: source)
    }
    private static func make(_ pic: NormalizedArtwork, file: URL?, source: TitleStill.Source) async -> TitleStill? {
        guard pic.width >= pic.height else { return nil }
        let value = await Task.detached(priority: .utility) { Self.bitmap(pic.data) }.value
        guard !Task.isCancelled, let value else { return nil }
        return still(value, file: file, source: source)
    }
    private nonisolated static func bitmap(_ data: Data) -> DecodedPoster? {
        guard let provider = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(provider) as String?, type == "public.jpeg" || type == "public.png",
              let props = CGImageSourceCopyPropertiesAtIndex(provider, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              h > 0, w >= h, w <= 2400,
              let bitmap = CGImageSourceCreateImageAtIndex(provider, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              bitmap.width == w, bitmap.height == h else { return nil }
        return DecodedPoster(image: bitmap)
    }

    // The request lane is shared with posters. In addition we admit at most two still operations,
    // counting a cancelled transfer until its task actually unwinds. Each reader has its own live gate.
    private func request(_ key: Key, allow: @escaping Permit, fetch: @escaping Fetch) async -> Payload? {
        guard allow(), !Task.isCancelled, failures[key].map({ $0 <= inputs.now() }) ?? true else { return nil }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                guard !Task.isCancelled, allow() else { cont.resume(returning: nil); return }
                if let f = flights[key] { f.waiters[id] = (allow, cont) }
                else {
                    let f = Flight(fetch); f.waiters[id] = (allow, cont)
                    flights[key] = f; waiting.append(key); pump()
                }
            }
        } onCancel: { [weak self] in Task { @MainActor in self?.leave(id, key) } }
    }

    /// Number of readers currently sharing or waiting for an online operation.
    var pendingReaders: Int { flights.values.reduce(0) { $0 + $1.waiters.count } }
    /// Every admitted or queued download has unwound, including its write and its withdrawal.
    var downloadsIdleForTesting: Bool { running == 0 && waiting.isEmpty && flights.isEmpty }

    private func leave(_ id: UUID, _ key: Key) {
        guard let f = flights[key], let waiter = f.waiters.removeValue(forKey: id) else { return }
        waiter.1.resume(returning: nil)
        if f.waiters.isEmpty {
            f.running?.cancel(); flights[key] = nil; waiting.removeAll { $0 == key }
        }
    }

    private func admits(_ key: Key, flight: Flight) -> Bool {
        flights[key] === flight && flight.waiters.values.contains { $0.0() }
    }

    private func pump() {
        while running < 2, !waiting.isEmpty {
            let key = waiting.removeFirst()
            guard let f = flights[key], f.running == nil else { continue }
            running += 1
            f.running = Task { @MainActor [weak self, weak f] in
                guard let self else { return }
                guard let f else { running -= 1; pump(); return }
                let check: @Sendable () async -> Bool = { [weak self, weak f] in
                    guard !Task.isCancelled, let self, let f else { return false }
                    return await self.admits(key, flight: f)
                }
                let payload: Payload?
                do {
                    guard await check() else { throw CancellationError() }
                    payload = try await ArtworkRequestLane.$current.withValue(.interactive) { try await f.fetch(check) }
                } catch {
                    if !(error is CancellationError), await check() {
                        let now = inputs.now()
                        failures = failures.filter { $0.value > now }
                        if failures.count >= 256 { failures.removeAll(keepingCapacity: true) }
                        failures[key] = now.addingTimeInterval(LiveDriveOnlineLookup.failureCacheLifetime)
                    }
                    payload = nil
                }
                if flights[key] === f { flights[key] = nil }
                for (_, w) in f.waiters { w.1.resume(returning: w.0() ? payload : nil) }
                f.waiters.removeAll(); f.running = nil; running -= 1; pump()
            }
        }
    }

    // Local extraction has the same per-reader lifetime, independent of the two-download lane.
    @MainActor private final class FrameFlight {
        var readers: [UUID: CheckedContinuation<FlayerThumbnailCache.StillFrameResult, Never>] = [:]
        var task: Task<Void, Never>?
    }
    private var frameFlights: [URL: FrameFlight] = [:]
    var pendingFrameReaders: Int { frameFlights.values.reduce(0) { $0 + $1.readers.count } }

    private func localFrame(_ url: URL) async -> FlayerThumbnailCache.StillFrameResult {
        let id = UUID()
        guard !Task.isCancelled else { return .unavailable }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: .unavailable); return }
                if let existing = frameFlights[url] { existing.readers[id] = continuation; return }
                let flight = FrameFlight(); flight.readers[id] = continuation; frameFlights[url] = flight
                flight.task = Task { @MainActor [weak self, weak flight] in
                    guard let self, let flight else { return }
                    let result = await inputs.localFrame(url)
                    if frameFlights[url] === flight { frameFlights[url] = nil }
                    for reader in flight.readers.values { reader.resume(returning: result) }
                    flight.readers.removeAll(); flight.task = nil
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let flight = frameFlights[url], let reader = flight.readers.removeValue(forKey: id) else { return }
                reader.resume(returning: .unavailable)
                if flight.readers.isEmpty { flight.task?.cancel(); frameFlights[url] = nil }
            }
        }
    }

    func newest(in folder: DriveFolderRef) async -> (subject: TitleStillSubject, still: TitleStill)? {
        let gen = generation
        let rows = await inputs.candidates(folder).sorted { $0.date == $1.date ? $0.url.absoluteString < $1.url.absoluteString : $0.date > $1.date }
        let byURL = Dictionary(grouping: rows, by: \.url)
        var seen = Set<URL>()
        var unresponsiveVolumes = Set<String>()
        for c in rows {
            guard !Task.isCancelled, gen == generation else { return nil }
            guard seen.insert(c.url).inserted else { continue }
            if seen.count > 60 { break }
            if c.url.isFileURL {
                let volume = await inputs.sidecarVolume(c.url)
                guard !Task.isCancelled, gen == generation else { return nil }
                if !unresponsiveVolumes.contains(volume) {
                    let probe = await inputs.sidecarProbe(c.url)
                    guard !Task.isCancelled, gen == generation else { return nil }
                    if probe.volumeUnresponsive { unresponsiveVolumes.insert(volume) }
                    if case .found(let file, let art, let stamp) = probe.result,
                       let v = await Self.make(art, file: file, source: .sidecar),
                       !Task.isCancelled, gen == generation {
                        if c.mayStandForSubject { remember(.init(value: v, identity: .sidecar(file, stamp)), for: c.subject, gen: gen) }
                        return (c.subject, v.allowedFile(inputs.history()))
                    }
                }
            }
            // A library row and a cinema entry may denote the same file but have different
            // provider gates. A refused owner cannot receive the other owner's cached picture.
            var subjects = Set<TitleStillSubject>()
            for other in byURL[c.url] ?? [] where subjects.insert(other.subject).inserted {
                let subject = other.subject
                guard !Task.isCancelled, gen == generation else { return nil }
                guard permitted(subject) else { continue }
                // Only the stored match is needed here: locating a drive title's file parses the whole folder again.
                let stored: SourceLocation<Match>
                if let storedMatch = inputs.storedMatch { stored = await storedMatch(subject) }
                else { stored = await inputs.locate(subject, true).match }
                guard !Task.isCancelled, gen == generation, permitted(subject), case .known(let match) = stored else { continue }
                if let v = remembered(subject), matches(v.identity, match) { return (subject, v.value.allowedFile(inputs.history())) }
                if case .found(let v) = await backdrop(match, subject: subject, gen: gen, storedOnly: true),
                   gen == generation, !Task.isCancelled, permitted(subject) {
                    if other.mayStandForSubject { remember(v, for: subject, gen: gen) }
                    return (subject, v.value.allowedFile(inputs.history()))
                }
            }
        }
        return nil
    }
}

private extension ArtworkImageNormalizer {
    /// Read only the normalized cache's small, bounded files. Failure is a cache miss, never an internet search.
    static func readBoundedStillFile(_ file: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let limit = 8 * 1024 * 1024
        guard let data = try handle.read(upToCount: limit + 1), data.count <= limit else { throw CocoaError(.fileReadTooLarge) }
        return data
    }
}
