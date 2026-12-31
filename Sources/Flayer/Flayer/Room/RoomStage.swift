import AppKit
import CryptoKit
import SwiftUI

/// A film (or nothing at all) that the room shows. The ground changes only when `id` changes; a better picture for the same id is
/// put on with the same change-over.
struct RoomSubject: Equatable {
    enum Source: Equatable {
        case title(HomeTitle)
        case cinema(CinemaTitle)
        /// A title of a drive's folder, a row of a chart, an item of a media server. The pictures the page holds already stand on the
        /// ground until the title's own still is there.
        case drive(DriveLookupQuery, still: NSImage?, poster: NSImage?)
        case chart(VodChartEntry, poster: NSImage?)
        case server(UUID, MediaServerItem, poster: NSImage?)
        /// Pictures the page already holds, and nothing else to ask for. Which of them is a still is decided by their shape, not by the
        /// name of the property.
        case pictures(still: NSImage?, poster: NSImage?)
        case none

        static func == (a: Source, b: Source) -> Bool {
            switch (a, b) {
            case (.title(let x), .title(let y)): return x.key == y.key
            case (.cinema(let x), .cinema(let y)): return x.id == y.id && x.posterURL == y.posterURL
            // What a row says besides (its score, how far it was watched) is no reason to ask for the pictures again.
            case (.drive(_, let s, let p), .drive(_, let t, let q)): return a.stillSubject == b.stillSubject && s === t && p === q
            case (.chart(_, let p), .chart(_, let q)), (.server(_, _, let p), .server(_, _, let q)): return a.stillSubject == b.stillSubject && p === q
            case (.pictures(let s, let p), .pictures(let t, let q)): return s === t && p === q
            case (.none, .none): return true
            default: return false
            }
        }

        /// Under which name the stills service knows it; nil when there is nothing to ask for.
        var stillSubject: TitleStillSubject? {
            switch self {
            case .title(let title): return .home(title)
            case .cinema(let title): return .cinema(title)
            case .drive(let query, _, _): return .drive(query)
            case .chart(let entry, _): return .chart(entry)
            case .server(let id, let item, _): return .server(id, item)
            case .pictures, .none: return nil
            }
        }
    }

    var id: String
    var source: Source
    /// The wide picture the page holds is only a frame of the file: a clearer frame of the stills service may take its place.
    var holdsFrame = false
    /// The page has no permission (any more) for pictures from the online services: a wide one that it or the stills service gave earlier goes.
    var withoutOnline = false

    static let empty = RoomSubject(id: "", source: .none)

    /// The key of the title in the library, where the subject is one.
    var titleKey: String? {
        if case .title(let title) = source { return title.key }
        return nil
    }
}

/// How the ground looks: in focus; in focus with a wider shade at the left (a page with a long list); out of focus.
enum RoomFocus: Equatable, Sendable { case clear, list, soft }

/// One picture of a subject, ready to draw.
struct RoomStagePicture: @unchecked Sendable, Equatable {
    let image: CGImage
    let kind: RoomPicture
    /// A poster, or a (small) picture the page held: it never takes the place of the film's still from the stills service.
    let isStandIn: Bool
    /// A frame taken from the video. It stands in for a poster or an empty room, not for a wide picture that was made for the film.
    var isFrame = false
    /// A frame that takes the place of the film's own still: the service has said that it has nothing better, or the still has lost its permission.
    var replacesStill = false
    /// The stills service had it from an online service: it may be shown only for as long as that may be asked (`isRefused`).
    var isOnline = false
    /// The film's match when the stills service was asked for it (`RoomPictureProviding.stillVersion`).
    var version: UInt64?

    /// A picture is a still when it is clearly wider than high. A film poster is 2:3; a square cover is treated as a poster.
    init(_ image: CGImage, isStandIn: Bool = false) {
        self.image = image
        self.isStandIn = isStandIn
        kind = Double(image.width) >= Double(image.height) * 1.2 ? .still : .poster
    }

    /// Which of two pictures of the same film is the better one. From the last: the film's own still, the page's wide picture, a frame from the
    /// service, a frame the page held, a poster.
    var rank: Int {
        guard kind == .still else { return 0 }
        return isStandIn ? (isFrame ? 1 : 3) : (isFrame ? 2 : 4)
    }

    /// nil when the picture is not wide enough for the ground. These images give the same bitmap each time, and it is not kept here: it
    /// is a large one, and the service has a limit for them.
    @MainActor init?(still: TitleStill, version: UInt64? = nil) {
        guard let image = still.image.cgImage(forProposedRect: nil, context: nil, hints: nil), image.width > 1, image.height > 1 else { return nil }
        self.init(image)
        self.version = version
        isFrame = still.source == .frame
        isOnline = still.source == .tmdb
        guard kind == .still else { return nil }
    }

    /// The bitmap of an image that was asked for: one that is drawn on demand gives a new one each time, which would look like a new
    /// picture of the film.
    private static let bitmaps = PictureNote<CGImage>()

    /// `isFrame`: also a wide picture in the place of a poster. Flayer makes those from the video when a film has none.
    @MainActor init?(_ image: NSImage?, isFrame: Bool) {
        self.init(image)
        self.isFrame = isFrame
    }

    /// A picture the page or a poster store holds: a stand-in.
    @MainActor init?(_ image: NSImage?) {
        guard let image else { return nil }
        if let known = Self.bitmaps[image] { self.init(known, isStandIn: true); return }
        guard let picture = image.cgImage(forProposedRect: nil, context: nil, hints: nil), picture.width > 1, picture.height > 1 else { return nil }
        Self.bitmaps[image] = picture
        self.init(picture, isStandIn: true)
    }

    static func == (a: RoomStagePicture, b: RoomStagePicture) -> Bool { a.image === b.image }
}

/// Where the room's pictures come from.
@MainActor
protocol RoomPictureProviding: AnyObject {
    /// What is in memory already, without any work: the first frame uses it.
    func cached(_ subject: RoomSubject) -> RoomStagePicture?
    /// The pictures of the subject as they arrive. nil: there is none, or none has come in the time a film gets; one may still follow. After
    /// a still it means that this was not the film's; `isWithoutStill` says so too, and the poster may come again in its place.
    func updates(for subject: RoomSubject) -> AsyncStream<RoomStagePicture?>
    /// The stills alone, for a row of small pictures that has the posters already.
    func stills(for subject: RoomSubject) -> AsyncStream<RoomStagePicture?>
    /// The film certainly has no still, or the one it had was another film's (its match was corrected): one that is shown has to go.
    func isWithoutStill(_ subject: RoomSubject) -> Bool
    /// Another number once the film was matched differently: a still with an older one may be another film's. nil: nothing is known of it.
    func stillVersion(of subject: RoomSubject) -> UInt64?
    /// The online services may not be asked about the film (any more): what came from them is not shown again, whoever has kept it.
    func isRefused(_ subject: RoomSubject) -> Bool
}

extension RoomPictureProviding {
    func isWithoutStill(_ subject: RoomSubject) -> Bool { false }
    func stillVersion(of subject: RoomSubject) -> UInt64? { nil }
    func isRefused(_ subject: RoomSubject) -> Bool { false }

    /// A still of the service that is not the film's or may not be shown (any more), or a wide picture a page held under another match.
    func isGone(_ picture: RoomStagePicture, of subject: RoomSubject) -> Bool {
        guard picture.kind == .still else { return false }
        if !picture.isStandIn, isWithoutStill(subject) || picture.isOnline && isRefused(subject) { return true }
        guard let now = stillVersion(of: subject), let then = picture.version else { return false }
        return now != then
    }
    func stills(for subject: RoomSubject) -> AsyncStream<RoomStagePicture?> { updates(for: subject) }
}

/// What the main window's ground shows. Pages say which film it is (`roomSubject`) and how much of it they need (`roomFocus`); this
/// object fetches the picture, has the ground made off the main actor and keeps the last few. It lives as long as the session, so
/// the room is still there when playback ends.
@MainActor
@Observable
final class RoomStage {
    typealias Maker = @Sendable (CGImage?, RoomPicture, RoomGeometry) -> RoomGround?

    private(set) var subject = RoomSubject.empty
    private(set) var focus = RoomFocus.clear
    private(set) var ink = RoomInk.empty(dark: true)
    /// The ground of the current film (or of the one before it, until the new one is made).
    private(set) var ground: RoomGround?

    /// The window follows the system's dark appearance.
    @ObservationIgnored var isDark = true {
        didSet { if oldValue != isDark { follow() } }
    }
    /// Increase Contrast and Reduce Transparency.
    @ObservationIgnored var reading = RoomReading.usual {
        didSet { if oldValue != reading { follow() } }
    }
    @ObservationIgnored var provider: (any RoomPictureProviding)?
    /// Offscreen pictures have no time to wait: grounds are made in place.
    @ObservationIgnored var makesInPlace = false
    @ObservationIgnored var maker: Maker = { RoomGroundMaker.make(picture: $0, kind: $1, geometry: $2) }
    /// Told of every new ground. `changesFilm` is false when the same picture was made again for another size or appearance.
    @ObservationIgnored var onGround: ((RoomGround, _ changesFilm: Bool) -> Void)?
    @ObservationIgnored var onFocus: ((RoomFocus) -> Void)?
    /// The view draws the change-over and says when half of it is done; without a view the ink changes with the ground.
    @ObservationIgnored var viewSetsInk = false

    /// The last film's ground out of focus, for the first frame of a launch.
    @ObservationIgnored private(set) var lastGround: RoomGround?
    /// The film whose still it was made from (`RoomGroundArchive.mark`); nil when it was made from a poster.
    @ObservationIgnored private var lastStill: String?
    /// The stored ground has waited long enough for the film's still.
    @ObservationIgnored private var storedIsOver = false
    @ObservationIgnored private var storedWait: Task<Void, Never>?
    /// How long it waits: as long as a film without any picture has.
    @ObservationIgnored var storedPatience = RoomPictureProvider.patience
    @ObservationIgnored let archive: RoomGroundArchive
    /// Whether the last film may be kept on disk (记录播放历史 is on, and this is no snapshot).
    @ObservationIgnored var keepsLastGround: () -> Bool = { false }

    @ObservationIgnored private var pageFocus = RoomFocus.clear
    @ObservationIgnored private var covers: Set<UUID> = []
    @ObservationIgnored private var geometry: RoomGeometry?
    @ObservationIgnored private var picture: RoomStagePicture?
    /// The picture the ground was made from that stands there now; a newer one of the same film may still be in the making.
    @ObservationIgnored private var shownPicture: RoomStagePicture?
    /// Another one with every other picture, so that a ground made from an older one is not taken from the memory.
    @ObservationIgnored private var pictureVersion = 0
    /// Never used twice, not even after a picture was dropped.
    @ObservationIgnored private var lastVersion = 0
    @ObservationIgnored private var settledWithoutPicture = false
    @ObservationIgnored private var shownKey: GroundKey?
    @ObservationIgnored private var following: Task<Void, Never>?
    /// Which `following` is heard; one before it may still be coming to its end.
    @ObservationIgnored private var followingNumber = 0
    @ObservationIgnored private var dwell: Task<Void, Never>?
    @ObservationIgnored private var resize: Task<Void, Never>?
    @ObservationIgnored private var saving: Task<Void, Never>?
    @ObservationIgnored private var making: Task<Void, Never>?
    /// What is to be made next, with the picture it is made from: the current one may be another film's by then.
    private struct Order { var key: GroundKey; var image: CGImage?; var kind: RoomPicture }
    @ObservationIgnored private var wanted: Order?
    /// The history was cleared while this film stood here: it is not written again.
    @ObservationIgnored private var forgotten: String?
    @ObservationIgnored private var lastMade: ContinuousClock.Instant?
    @ObservationIgnored private var pictures: [(id: String, picture: RoomStagePicture, version: Int)] = []
    @ObservationIgnored private var grounds: [(key: GroundKey, ground: RoomGround)] = []

    /// How much the finished grounds in memory take together: one is about 15 MB in a window of 1180 × 760 and 25 MB in one that fills the
    /// screen of a notebook. The last three stay in any case, as the pictures do: going back to a film just seen shows its ground at once.
    static let groundLimit = 80 << 20
    @ObservationIgnored var groundLimit = RoomStage.groundLimit
    /// How many films' pictures: a still is about 13 MB, and the stills service, which has a limit of its own, soon lets go of one that is
    /// kept here.
    static let pictureLimit = 3
    /// A resize is over when nothing has changed for this long; while it goes on, a new ground at most this often.
    static let resizeSettle: Duration = .milliseconds(120)
    static let resizeInterval: Duration = .milliseconds(250)
    /// The last ground is written once the film has stood this long, not for every poster the pointer passes.
    static let saveDelay: Duration = .seconds(2)

    /// How long the old question for a film's still goes on beside the new one.
    static let overlap: Duration = .seconds(1)

    struct GroundKey: Equatable {
        var id: String
        var version: Int
        var geometry: RoomGeometry
    }

    init(archive: RoomGroundArchive = RoomGroundArchive()) { self.archive = archive }

    /// The still of the current film, for the push into playback; nil when there is only a poster, or nothing. While a better one is being
    /// made into a ground it is the one that is seen: two different stills must not lie over each other on the way.
    var still: CGImage? {
        if shownKey?.id == subject.id, let shownPicture, shownPicture.kind == .still, !isGone(shownPicture) { return shownPicture.image }
        guard let picture, picture.kind == .still, !isGone(picture) else { return nil }
        return picture.image
    }

    /// The picture of a film shown a little while ago.
    func knownPicture(for id: String) -> RoomStagePicture? { pictures.first { $0.id == id }?.picture }

    // MARK: What the pages say

    /// Puts a film on the ground. With `after` it happens only if nothing else is asked for meanwhile (a pointer resting on a row).
    func show(_ next: RoomSubject, after delay: TimeInterval = 0) {
        dwell?.cancel(); dwell = nil
        guard delay > 0 else { return take(next) }
        dwell = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.take(next)
        }
    }

    /// The pointer left the row before the time was up.
    func cancelPending() { dwell?.cancel(); dwell = nil }

    func setFocus(_ next: RoomFocus) {
        pageFocus = next
        settleFocus()
    }

    /// Something lies over the page (a list screen, a dialog): the ground is out of focus whatever the page asks for, and what the
    /// page asked for last is there again when it goes.
    func setCovered(_ id: UUID, _ covered: Bool) {
        if covered { covers.insert(id) } else { covers.remove(id) }
        settleFocus()
    }

    private func settleFocus() {
        let next = covers.isEmpty ? pageFocus : .soft
        guard next != focus else { return }
        focus = next
        onFocus?(next)
    }

    /// The system's switches changed: the same film, made again.
    private func follow() {
        guard var g = geometry else { return }
        g.dark = isDark; g.reading = reading
        geometry = g
        make()
    }

    func setGeometry(_ next: RoomGeometry) {
        var next = next.rounded
        next.dark = isDark; next.reading = reading
        guard next != geometry else { return }
        let first = geometry == nil || ground == nil
        geometry = next
        resize?.cancel()
        if first || makesInPlace { return make() }
        // The old ground is stretched meanwhile (the view does that by itself).
        if lastMade.map({ ContinuousClock.now - $0 >= Self.resizeInterval }) ?? true { make() }
        resize = Task { [weak self] in
            try? await Task.sleep(for: Self.resizeSettle)
            guard !Task.isCancelled else { return }
            self?.make()
        }
    }

    /// Half of the change-over is done: the glass takes the new film's colour.
    func takeInk(_ next: RoomInk) { if ink != next { ink = next } }

    // MARK: Pictures

    private func take(_ next: RoomSubject) {
        guard next != subject || following == nil else { return }
        let sameFilm = next.id == subject.id
        if sameFilm, let before = following, let asked = subject.source.stillSubject, asked == next.source.stillSubject {
            // Only the pictures the page holds are others. The service is asked anew before the old question ends, so that a download under way
            // is shared and not started over.
            Task {
                try? await Task.sleep(for: Self.overlap)
                before.cancel()
            }
        } else { following?.cancel() }
        followingNumber += 1
        let number = followingNumber
        subject = next
        settledWithoutPicture = false
        if !sameFilm {
            wanted = nil
            forgotten = nil
            let known = pictures.firstIndex { $0.id == next.id }.map { pictures.remove(at: $0) }
            if let known { pictures.append(known) }   // the one shown last goes last
            picture = known?.picture
            pictureVersion = known?.version ?? 0
            if stillIsGone { dropPicture() }
        }
        if let picture, isWithdrawn(picture, on: next) { dropPicture() }
        guard next.source != .none else {
            picture = nil; settledWithoutPicture = true
            following = Task {}
            return make()
        }
        if let ready = provider?.cached(next) { use(ready) } else if picture != nil { make() }
        guard let stream = provider?.updates(for: next) else { following = nil; return }
        following = Task { [weak self] in
            for await update in stream {
                guard !Task.isCancelled, let self, self.subject.id == next.id else { return }
                guard self.followingNumber == number else { continue }
                if let update { self.use(update); continue }
                if self.stillIsGone { self.dropPicture() }
                if self.picture == nil { self.settledWithoutPicture = true; self.make() }
            }
        }
    }

    /// Without the permission for the online services: the still of the service goes also where only the page's own pictures are shown (nobody
    /// listens to the service there), and what the page gave from those services and does not hold any more goes too.
    private func isWithdrawn(_ picture: RoomStagePicture, on next: RoomSubject) -> Bool {
        guard picture.kind == .still else { return false }
        if picture.isOnline { return provider?.isRefused(next) ?? false }
        return next.withoutOnline && picture.isStandIn && !picture.isFrame && provider?.cached(next) != picture
    }

    /// The still that is here is not the film's (any more). After the history was cleared the service has forgotten everything, which says
    /// nothing about the picture that stands here.
    private var stillIsGone: Bool { picture.map(isGone) ?? false }

    private func isGone(_ picture: RoomStagePicture) -> Bool {
        forgotten != subject.id && provider?.isGone(picture, of: subject) ?? false
    }

    private func waitWithStoredGround() {
        guard storedWait == nil else { return }
        storedWait = Task { [weak self, storedPatience] in
            try? await Task.sleep(for: storedPatience)
            guard !Task.isCancelled, let self else { return }
            self.storedIsOver = true
            self.make()
        }
    }

    private func dropPicture() {
        picture = nil
        pictureVersion = 0
        pictures.removeAll { $0.id == subject.id }
        grounds.removeAll { $0.key.id == subject.id }
    }

    /// The stored ground of a launch is this film's still. It stays until the still itself is there or there certainly is none: the poster
    /// in between would be one change-over too many. It is out of focus, so it does not wait for long (`storedPatience`).
    private var keepsStoredGround: Bool {
        guard !storedIsOver, ground == nil, let lastGround, let lastStill, lastGround.geometry.dark == isDark, lastGround.geometry.reading == reading, lastStill == RoomGroundArchive.mark(subject.id) else { return false }
        if let picture, picture.kind == .still, !picture.isStandIn { return false }
        return !(provider?.isWithoutStill(subject) ?? false)
    }

    private func use(_ next: RoomStagePicture) {
        // A still is never replaced by the poster of the same film, nor the film's own still by a small one that a page held, nor that one by
        // a frame of the file.
        if let picture, picture == next {
            // The same bitmap may have been asked for again after another match.
            self.picture = next
            if let index = pictures.firstIndex(where: { $0.id == subject.id }) { pictures[index].picture = next }
            if shownPicture == next { shownPicture = next }
            if shownKey?.id != subject.id { make() }
            return
        }
        // The film was here before with its own still, and is asked for anew: a frame that the service has at hand says nothing against the still.
        if let picture, picture.rank == 4, !stillIsGone, next.isFrame, !next.isStandIn, !next.replacesStill {
            if shownKey?.id != subject.id { make() }
            return
        }
        // Of two wide pictures of the service, or of the page, the later one counts: whoever gave the first has another one now.
        if let picture, !stillIsGone, next.rank < picture.rank, next.kind != .still || next.isStandIn != picture.isStandIn {
            if shownKey?.id != subject.id { make() }
            return
        }
        picture = next
        lastVersion += 1
        pictureVersion = lastVersion
        pictures.removeAll { $0.id == subject.id }
        pictures.append((subject.id, next, pictureVersion))
        // A ground is found again only by the picture it was made from.
        grounds.removeAll { $0.key.id == subject.id }
        if pictures.count > Self.pictureLimit {
            let gone = pictures.removeFirst().id
            grounds.removeAll { $0.key.id == gone }
        }
        settledWithoutPicture = false
        make()
    }

    // MARK: Grounds

    private func make() {
        // Before the first picture is known the old ground stays; an empty room is only shown when it is certain, or when there is none.
        guard let geometry, picture != nil || settledWithoutPicture || (ground == nil && lastGround == nil) || shownKey?.id == subject.id else { return }
        guard !keepsStoredGround else { return waitWithStoredGround() }
        let id = picture == nil ? "" : subject.id
        let key = GroundKey(id: id, version: picture == nil ? 0 : pictureVersion, geometry: geometry)
        guard key != shownKey else { wanted = nil; return }
        if let ready = grounds.first(where: { $0.key == key })?.ground { wanted = nil; return publish(ready, key: key) }
        if makesInPlace {
            if let made = maker(picture?.image, picture?.kind ?? .none, geometry) { publish(made, key: key) }
            return
        }
        wanted = Order(key: key, image: picture?.image, kind: picture?.kind ?? .none)
        startMaking()
    }

    /// One ground at a time: what is asked for while one is being made replaces what was asked for before, so films that were only
    /// passed on the way are never made.
    private func startMaking() {
        guard making == nil, let order = wanted else { return }
        wanted = nil
        let key = order.key, image = order.image, kind = order.kind, maker = maker
        lastMade = .now
        making = Task { [weak self] in
            let made = await Task.detached(priority: .userInitiated) { maker(image, kind, key.geometry) }.value
            guard let self, !Task.isCancelled else { return }
            self.making = nil
            if let made {
                // During a resize the size is a little old by now; it is still nearer than the stretched one before it. Such a ground is
                // shown and not kept. Not when the size has gone back meanwhile and the ground that fits is the one that stands there.
                let fits = key.geometry == self.geometry, changesFilm = self.wanted.map { $0.key.id != key.id || $0.key.version != key.version } ?? false
                let standsAlready = !fits && self.shownKey.map { $0.id == key.id && $0.version == key.version && $0.geometry == self.geometry } ?? false
                if self.isCurrent(key), !changesFilm {
                    if !standsAlready { self.publish(made, key: key, keeps: fits) }
                } else if fits { self.remember(made, key: key) }
            }
            self.startMaking()
        }
    }

    /// The film on the ground, in this very picture (and in the present appearance).
    private func isCurrent(_ key: GroundKey) -> Bool {
        key.geometry.dark == geometry?.dark && key.geometry.reading == geometry?.reading && (picture == nil ? key.id.isEmpty : key.id == subject.id && key.version == pictureVersion)
    }

    private func remember(_ made: RoomGround, key: GroundKey) {
        grounds.removeAll { $0.key == key }
        grounds.append((key, made))
        var bytes = grounds.reduce(0) { $0 + $1.ground.bytes }
        while bytes > groundLimit, grounds.count > Self.pictureLimit {
            // One for another size of the window is of use only if the window goes back to it.
            let index = grounds.dropLast().firstIndex { $0.key.geometry != geometry && $0.key != shownKey } ?? 0
            bytes -= grounds.remove(at: index).ground.bytes
        }
    }

    private func publish(_ made: RoomGround, key: GroundKey, keeps: Bool = true) {
        if keeps { remember(made, key: key) }
        let changes = ground == nil || shownKey?.id != key.id || shownKey?.version != key.version
        shownKey = key
        shownPicture = picture
        ground = made
        if !viewSetsInk || !changes { ink = made.ink }
        onGround?(made, changes)
        if made.kind != .none, keeps, forgotten != subject.id { scheduleSave(made) }
    }

    // MARK: The last film, for the next launch

    /// Reads the stored ground, decoded, for the frame before anything else is known. Called once, before the window is shown.
    func loadLastGround() {
        guard keepsLastGround(), ground == nil, let stored = archive.read(), stored.ink.dark == isDark, stored.geometry.reading == reading else { return }
        lastGround = stored
        lastStill = archive.film()
        ink = stored.ink
    }

    private func scheduleSave(_ made: RoomGround) {
        saving?.cancel(); saving = nil
        guard keepsLastGround() else { return }
        let film = shownPicture.flatMap { $0.kind == .still && !$0.isStandIn ? subject.id : nil }
        saving = Task { [weak self] in
            try? await Task.sleep(for: Self.saveDelay)
            guard !Task.isCancelled, let self, self.keepsLastGround() else { return }
            await self.archive.write(made, stillOf: film)
        }
    }

    /// The history was cleared or switched off: nothing of the last film stays on disk, and a write still under way does not bring it back.
    func forgetLastGround() {
        saving?.cancel(); saving = nil
        lastGround = nil; lastStill = nil
        forgotten = subject.id
        pictures.removeAll { $0.id != subject.id }
        grounds.removeAll { $0.key != shownKey }
        if let provider { HomeStillImages.of(provider).removeAll() }
        RoomTileArt.shared.removeAll()
        archive.remove()
    }

    // MARK: Tests and offscreen pictures

    /// Back to an empty room; the offscreen fixtures share one session.
    func reset() {
        for task in [following, dwell, resize, saving, making, storedWait] { task?.cancel() }
        following = nil; dwell = nil; resize = nil; saving = nil; making = nil; storedWait = nil; storedIsOver = false; wanted = nil; lastMade = nil; forgotten = nil
        subject = .empty; focus = .clear; ground = nil; geometry = nil; picture = nil; shownPicture = nil; shownKey = nil; settledWithoutPicture = false
        pictures = []; grounds = []; lastGround = nil; lastStill = nil
        ink = .empty(dark: isDark)
        pageFocus = .clear
    }

    var savesSoon: Bool { saving.map { !$0.isCancelled } ?? false }

    /// Returns when no ground is being made and no resize is waiting.
    func settle() async {
        while let task = resize ?? making {
            await task.value
            if resize == task { resize = nil }
        }
    }
}

/// The last film's ground on disk: the out-of-focus picture (small) and its colour.
final class RoomGroundArchive: @unchecked Sendable {
    private struct Record: Codable {
        var hue: Double, saturation: Double, dark: Bool
        var width: Double, height: Double, contentX: Double
        /// `mark` of the film, when the ground was made from its still.
        var film: String?
        /// Missing in a file of the usual kind.
        var reading: RoomReading?
    }

    /// Which film a stored ground belongs to, without its name on the disk.
    static func mark(_ id: String) -> String { SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined() }

    private let folder: URL
    /// Every access to the files is on this queue, so a removal is never overtaken by a write.
    private let queue = DispatchQueue(label: "app.flayer.room.archive", qos: .utility)
    /// Raised by `remove`; a write that was asked for earlier is dropped.
    private var epoch = 0
    private let lock = NSLock()

    init(folder: URL? = nil) {
        self.folder = folder ?? FlayerStorageLocations.applicationSupport.appendingPathComponent("Room", isDirectory: true)
    }

    var pictureFile: URL { folder.appendingPathComponent("last-ground.heic") }
    var recordFile: URL { folder.appendingPathComponent("last-ground.json") }

    func read() -> RoomGround? {
        queue.sync {
            guard let data = try? Data(contentsOf: recordFile), let record = try? JSONDecoder().decode(Record.self, from: data),
                  record.width >= 1, record.height >= 1, record.hue.isFinite, record.saturation.isFinite,
                  let source = CGImageSourceCreateWithURL(pictureFile as CFURL, nil),
                  // Decoded here and not in the first frame.
                  let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else { return nil }
            let geometry = RoomGeometry(size: CGSize(width: record.width, height: record.height), contentX: record.contentX, dark: record.dark, reading: record.reading ?? .usual)
            return RoomGround(soft: image, clear: image, ink: RoomInk(hue: record.hue, saturation: record.saturation, dark: record.dark),
                              geometry: geometry, kind: .still)
        }
    }

    /// The film of the stored ground, when that was made from its still.
    func film() -> String? {
        queue.sync { (try? Data(contentsOf: recordFile)).flatMap { try? JSONDecoder().decode(Record.self, from: $0) }?.film }
    }

    func write(_ ground: RoomGround, stillOf film: String? = nil) async {
        let asked = lock.withLock { epoch }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                defer { done.resume() }
                guard lock.withLock({ epoch }) == asked else { return }
                let g = ground.geometry, ink = ground.ink
                let record = Record(hue: ink.hue, saturation: ink.saturation, dark: ink.dark, width: g.size.width, height: g.size.height, contentX: g.contentX,
                                    film: film.map(Self.mark), reading: g.reading == .usual ? nil : g.reading)
                let data = NSMutableData()
                guard let json = try? JSONEncoder().encode(record),
                      let destination = CGImageDestinationCreateWithData(data, "public.heic" as CFString, 1, nil) else { return }
                CGImageDestinationAddImage(destination, ground.soft, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
                guard CGImageDestinationFinalize(destination) else { return }
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                do {
                    try (data as Data).write(to: pictureFile, options: .atomic)
                    try json.write(to: recordFile, options: .atomic)
                } catch { Log.app.error("The last ground could not be stored") }
            }
        }
    }

    func remove() {
        lock.withLock { epoch += 1 }
        queue.sync {
            for file in [pictureFile, recordFile] { try? FileManager.default.removeItem(at: file) }
        }
    }
}

// MARK: - Pictures the app has today

/// Where the stills come from: `FlayerSession.stills`, or a test's own.
@MainActor
protocol RoomStillSource: AnyObject {
    func cached(_ subject: TitleStillSubject) -> TitleStill?
    func updates(for subject: TitleStillSubject) -> AsyncStream<TitleStill?>
    /// Another number when the subject may have a (better) still now. Observable; reading it asks no source.
    func revision(of subject: TitleStillSubject) -> Int
}

extension TitleStillService: RoomStillSource {}

/// The film's still from the stills service, and until it is there the poster of the library or the cinema, or the pictures the page
/// already holds. The ground does ask the network: the stills service fetches a film's still (from TMDB, or the user's own media server)
/// and the poster stores a poster, each only with the consent it checks itself. Nothing is asked for besides, and a passive library
/// (offscreen pictures, tests) is not asked for stills at all.
@MainActor
final class RoomPictureProvider: RoomPictureProviding {
    private weak var session: FlayerSession?
    private let source: (any RoomStillSource)?
    private let patience: Duration
    /// What the service said last of a film: that it has a still, or none. The last films only.
    private var answered: [(subject: TitleStillSubject, hasStill: Bool)] = []
    /// The poster decoded for the ground: it stands sharp at the right, larger than on the wall.
    static let posterPixels = 600
    /// How long a picture may take before a film counts as having none.
    static let patience: Duration = .milliseconds(600)

    /// `stills` nil: the session's own service.
    init(session: FlayerSession, stills: (any RoomStillSource)? = nil, patience: Duration = RoomPictureProvider.patience) {
        self.session = session
        source = stills
        self.patience = patience
    }

    private var stills: (any RoomStillSource)? {
        guard let session, !session.home.posters.isPassive else { return nil }
        return source ?? session.stills
    }

    func cached(_ subject: RoomSubject) -> RoomStagePicture? {
        guard let own = subject.source.stillSubject, let source = stills, let still = remembered(subject, own, in: source) else { return standIn(subject) }
        // Of a frame and the page's own wide picture the better one is there from the first frame on.
        if still.isFrame, let standIn = standIn(subject), standIn.rank > still.rank { return standIn }
        return still
    }

    /// What is in memory besides the stills of the service.
    private func standIn(_ subject: RoomSubject) -> RoomStagePicture? {
        switch subject.source {
        case .title(let title):
            return RoomStagePicture(session?.home.posters.cachedUpdate(for: title, pixelWidth: Self.posterPixels)?.image, isFrame: true)
        case .cinema(let title):
            return RoomStagePicture(session?.cinemaStorage?.artwork.start(for: title, pixelWidth: Self.pixels(for: title)).art.image, isFrame: true)
        case .drive, .chart, .server, .pictures, .none:
            return held(subject)
        }
    }

    /// The best of the pictures that came with the subject, under the match the film has now.
    private func held(_ subject: RoomSubject) -> RoomStagePicture? {
        var picture = Self.best(of: subject.source, holdsFrame: subject.holdsFrame)
        if picture?.kind == .still { picture?.version = stillVersion(of: subject) }
        return picture
    }

    private static func best(of source: RoomSubject.Source, holdsFrame: Bool) -> RoomStagePicture? {
        switch source {
        case .drive(_, let still, let poster), .pictures(let still, let poster): return best(still: still, poster: poster, holdsFrame: holdsFrame)
        case .chart(_, let poster), .server(_, _, let poster): return best(still: nil, poster: poster)
        case .title, .cinema, .none: return nil
        }
    }

    /// The wide one of the two, whatever it was called; otherwise the first, which is the chosen item's own.
    static func best(still: NSImage?, poster: NSImage?, holdsFrame: Bool = false) -> RoomStagePicture? {
        let both = [RoomStagePicture(still, isFrame: holdsFrame), RoomStagePicture(poster, isFrame: true)].compactMap { $0 }
        return both.first { $0.kind == .still } ?? both.first
    }

    /// A poster that has to be fetched is asked for at the page's own width, so that both share the one request.
    private static func pixels(for title: CinemaTitle) -> Int {
        if let url = title.posterURL, !url.isFileURL, title.asHomeTitle() == nil { return FlayerMetrics.posterPixelWidth }
        return posterPixels
    }

    func updates(for subject: RoomSubject) -> AsyncStream<RoomStagePicture?> {
        guard let session else { return AsyncStream { $0.finish() } }
        guard let own = subject.source.stillSubject else {
            return AsyncStream { $0.yield(held(subject)); $0.finish() }
        }
        switch subject.source {
        case .title(let title):
            return merged(subject, own, posters: Self.images(session.home.posters.updates(for: title, pixelWidth: Self.posterPixels)) { $0.image })
        case .cinema(let title):
            let art = session.cinemaStorage?.artwork.updates(for: title, pixelWidth: Self.pixels(for: title), includeBackdrop: false)
            return merged(subject, own, posters: art.map { Self.images($0) { $0.image } })
        default:
            return merged(subject, own, held: held(subject), posters: nil)
        }
    }

    func stills(for subject: RoomSubject) -> AsyncStream<RoomStagePicture?> {
        guard let own = subject.source.stillSubject, let source = stills else { return AsyncStream { $0.finish() } }
        let answers = answers(subject, own, from: source)
        return AsyncStream { continuation in
            let task = Task { @MainActor in
                for await answer in answers {
                    switch answer {
                    case .still(let picture): continuation.yield(picture)
                    case .none: continuation.yield(nil)
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func isWithoutStill(_ subject: RoomSubject) -> Bool {
        guard let own = subject.source.stillSubject else { return false }
        return answered.first { $0.subject == own }?.hasStill == false
    }

    func stillVersion(of subject: RoomSubject) -> UInt64? {
        guard let posters = session?.home.posters else { return nil }
        if case .drive(let query, _, _) = subject.source { return posters.lookupRevision(forKeys: [query.titleKey, query.unitKey].compactMap { $0 }) }
        guard let title = homeTitle(of: subject) else { return nil }
        // The keys the stills service goes by.
        let keys = [title.key] + title.memberKeys + title.items.map(\.sourceKey) + title.onlineFoldedMemberKeys + title.aliasMemberKeys
            + title.absorbedFoldedKeys + title.memberFilms.flatMap { [$0.title.key] + $0.title.memberKeys }
        return posters.lookupRevision(forKeys: keys)
    }

    /// The title of the library the subject is about, as it is now. A title page hands over its pictures under the title's key.
    private func homeTitle(of subject: RoomSubject) -> HomeTitle? {
        func current(_ key: String) -> HomeTitle? { session?.home.model.model.allTitles.first { $0.key == key } }
        switch subject.source {
        case .title(let title): return current(title.key) ?? title
        case .cinema(let title): return title.asHomeTitle()
        case .pictures: return current(subject.id)
        case .drive, .chart, .server, .none: return nil
        }
    }

    private func remembered(_ subject: RoomSubject, _ own: TitleStillSubject, in source: any RoomStillSource) -> RoomStagePicture? {
        guard var still = source.cached(own).flatMap({ RoomStagePicture(still: $0, version: stillVersion(of: subject)) }) else { return nil }
        if still.isFrame { still.replacesStill = isWithoutPermission(subject, own, in: source) }
        note(own, hasStill: true)
        return still
    }

    private func note(_ subject: TitleStillSubject, hasStill: Bool?) {
        answered.removeAll { $0.subject == subject }
        guard let hasStill else { return }
        answered.append((subject, hasStill))
        if answered.count > 64 { answered.removeFirst() }
    }

    /// The room may still hold one that the service has let go of, and another listener may have heard of the change first.
    private func hadStill(_ subject: RoomSubject, _ own: TitleStillSubject) -> Bool {
        if answered.first(where: { $0.subject == own })?.hasStill == true { return true }
        return session?.ui.stage.knownPicture(for: subject.id).map { $0.kind == .still && !$0.isStandIn } ?? false
    }

    /// `takesBack`: a still was given before.
    private enum Answer { case still(RoomStagePicture), none(takesBack: Bool) }

    /// What an answer of the service rests on. `ready`: the online services can be asked; `allowsStillLookup` alone changes without telling.
    private struct Basis: Equatable {
        var version: UInt64?, allowed: Bool, ready: Bool
        /// What the library knows of the film's poster: an automatic match is stored without another `version`.
        var facts: PosterLookupFacts?
        /// The service's word that there may be a (better) still. It takes nothing back by itself, so it is not part of `version`.
        var revision: Int
    }

    private func basis(of subject: RoomSubject, _ own: TitleStillSubject, in source: any RoomStillSource) -> Basis? {
        guard let session else { return nil }
        let posters = session.home.posters
        return Basis(version: stillVersion(of: subject), allowed: allowsOnline(subject, in: session), ready: posters.allowsOnlineLookup,
                     facts: homeTitle(of: subject).flatMap { posters.lookupFacts(forKey: $0.key) },
                     revision: source.revision(of: own))
    }

    /// `.pictures`: the page of a title of the library.
    private func allowsOnline(_ subject: RoomSubject, in session: FlayerSession) -> Bool {
        let value = (session.attachedPreferences ?? .shared).value
        let matching = value.persistHistory && value.allowsOnlinePosterMatching
        switch subject.source {
        case .title, .pictures: return session.home.posters.allowsOnlineLookup && session.home.titleDetail.allowsStillLookup
        case .cinema: return matching && value.allowsLocal(.cinema) && value.cinema.onlineEnrichment
        case .drive: return matching
        case .chart: return value.vodEnabled && value.allowsOnlinePosterMatching && session.stills.chartAllowsTMDBPicture()
        case .server, .none: return true
        }
    }

    /// The service itself has the last word: what it still gives from an online service may be shown. A picture of the file says nothing about it.
    func isRefused(_ subject: RoomSubject) -> Bool {
        guard let session, let source = stills, !allowsOnline(subject, in: session),
              let own = subject.source.stillSubject ?? homeTitle(of: subject).map(TitleStillSubject.home) else { return false }
        return source.cached(own)?.source != .tmdb
    }

    /// A still that is shown came with the permission, and a frame takes its place without it.
    private func isWithoutPermission(_ subject: RoomSubject, _ own: TitleStillSubject, in source: any RoomStillSource) -> Bool {
        basis(of: subject, own, in: source)?.allowed == false
    }

    @MainActor private final class Turn {
        var hasStill = false, isFrame = false
        /// A frame that came while the film's own still stands there: it is given only when the service has nothing better.
        var heldFrame: RoomStagePicture?
        var hasOwnStill: Bool { hasStill && !isFrame }
    }

    /// The film's own still may not be shown any more. Another listener may have been given a frame in its place already.
    private static func isRevoked(_ own: TitleStillSubject, in source: any RoomStillSource, before: Basis, now: Basis) -> Bool {
        before.allowed && !now.allowed && source.cached(own).map { $0.source == .frame } ?? true
    }

    /// What the service says of a film, for as long as somebody listens. Its own stream ends with its answer, so it is asked again when that
    /// may have changed: at once when the film was matched differently (the still is taken back before), and while there is no still, or only a
    /// frame of the file, also when the online services may be asked now or an automatic match was stored. The service's own word
    /// (`revision`) counts in any case: the still may be that of a former automatic match. What is shown stays until the answer is there.
    /// Each change asks once; one that comes while the service is answering is seen afterwards, because `basis` is read before asking.
    /// `cached` being empty says nothing by itself: the service has room for a few large pictures only. After a permission was taken back it
    /// means that the picture may not be shown any more.
    private func answers(_ subject: RoomSubject, _ own: TitleStillSubject, from source: any RoomStillSource) -> AsyncStream<Answer> {
        AsyncStream { continuation in
            let task = Task { @MainActor [weak self] in
                let turn = Turn()
                defer { continuation.finish() }
                while !Task.isCancelled {
                    guard var basis = self?.basis(of: subject, own, in: source) else { return }
                    let asked = basis, version = basis.version, hadOwnStill = turn.hasOwnStill, updates = source.updates(for: own)
                    let reader = Task { @MainActor [weak self] in
                        for await update in updates {
                            guard !Task.isCancelled, let self, self.stillVersion(of: subject) == version else { return }
                            if var picture = update.flatMap({ RoomStagePicture(still: $0, version: version) }) {
                                if picture.isFrame { picture.replacesStill = self.isWithoutPermission(subject, own, in: source) }
                                if update?.source == .frame, turn.hasOwnStill { turn.heldFrame = picture; continue }
                                turn.heldFrame = nil
                                turn.hasStill = true
                                turn.isFrame = update?.source == .frame
                                self.note(own, hasStill: true)
                                continuation.yield(.still(picture))
                            } else {
                                let had = turn.hasStill || self.answered.first { $0.subject == own }?.hasStill == true
                                turn.hasStill = false
                                turn.heldFrame = nil
                                self.note(own, hasStill: false)
                                continuation.yield(.none(takesBack: had))
                            }
                        }
                    }
                    let watcher = Task { @MainActor [weak self] in
                        while !Task.isCancelled, let self, self.stillVersion(of: subject) == version {
                            // The still of an earlier answer goes with its permission, also while the service is being asked again.
                            if hadOwnStill {
                                guard let now = self.basis(of: subject, own, in: source), !Self.isRevoked(own, in: source, before: asked, now: now) else { break }
                            }
                            await FlayerObservation.nextChange { [weak self] in
                                _ = self?.stillVersion(of: subject)
                                if hadOwnStill { _ = self?.basis(of: subject, own, in: source) }
                            }
                        }
                        reader.cancel()
                    }
                    await withTaskCancellationHandler { await reader.value } onCancel: { reader.cancel(); watcher.cancel() }
                    watcher.cancel()
                    waiting: while !Task.isCancelled {
                        guard let now = self?.basis(of: subject, own, in: source) else { return }
                        if now.version != version {
                            // Without a still so far nothing goes, and the poster may be on its way.
                            let had = turn.hasStill || self?.hadStill(subject, own) ?? false
                            self?.note(own, hasStill: nil)
                            turn.hasStill = false
                            turn.heldFrame = nil
                            continuation.yield(.none(takesBack: had))
                            break waiting
                        }
                        if now != basis {
                            // A frame of the file only stands in for the film's own still, which may be had now. It stays meanwhile.
                            guard turn.hasOwnStill else { break waiting }
                            if Self.isRevoked(own, in: source, before: basis, now: now) {
                                self?.note(own, hasStill: false)
                                turn.hasStill = false
                                turn.heldFrame = nil
                                continuation.yield(.none(takesBack: true))
                                break waiting
                            }
                            // A frame that is held back waits for the next answer too: that may be the film's own still.
                            if now.revision != basis.revision || turn.heldFrame != nil { break waiting }
                            basis = now
                        } else if var frame = turn.heldFrame {
                            turn.heldFrame = nil
                            frame.replacesStill = true
                            turn.isFrame = true
                            continuation.yield(.still(frame))
                        }
                        await FlayerObservation.nextChange { [weak self] in _ = self?.basis(of: subject, own, in: source) }
                    }
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func images<Update>(_ updates: AsyncStream<Update>, _ image: @escaping @MainActor (Update) -> NSImage?) -> AsyncStream<NSImage> {
        AsyncStream { continuation in
            let task = Task { @MainActor in
                for await update in updates { if let next = image(update) { continuation.yield(next) } }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// What was given so far. It holds no still, only the small stand-in: the streams of the posters stay open as long as the film stands
    /// there.
    @MainActor private final class Given {
        private let continuation: AsyncStream<RoomStagePicture?>.Continuation
        private(set) var something = false
        private var hasStill = false, isEmpty = false, hasNoStill = false, postersAreOver = false
        private var standIn: RoomStagePicture?

        init(_ continuation: AsyncStream<RoomStagePicture?>.Continuation, standIn: RoomStagePicture?) {
            self.continuation = continuation
            self.standIn = standIn
        }

        /// A poster that comes after the still is not wanted any more.
        func give(_ picture: RoomStagePicture) {
            if picture.isStandIn { standIn = picture }
            guard !picture.isStandIn || !hasStill else { return }
            something = true; isEmpty = false
            if !picture.isStandIn { hasStill = true }
            continuation.yield(picture)
        }

        /// There is no still: the stand-in is the film's picture (again; the room may have had an older still). Without one the room is empty
        /// at once only when a still has to go or no poster can come; otherwise the poster is waited for.
        func takeBackStill(_ hadStill: Bool) {
            let had = hasStill || hadStill
            hasStill = false; hasNoStill = true
            something = standIn != nil
            if let standIn {
                isEmpty = false; continuation.yield(standIn)
            } else if had {
                // Said again even if the room was called empty before: it may have kept an older still then.
                isEmpty = true; continuation.yield(nil)
            } else if postersAreOver { empty() }
        }

        func endPosters() {
            postersAreOver = true
            if hasNoStill, !something { empty() }
        }

        /// Nobody has answered in time: the room is empty, unless something is there already.
        func giveNothing() { if !something { empty() } }

        private func empty() {
            guard !isEmpty else { return }
            isEmpty = true
            continuation.yield(nil)
        }
    }

    /// The stand-ins as soon as they are there, and the still over them. The film counts as having no picture when nobody has given one within
    /// `patience` (the service may not know, and its stream may stay open), or before that when there certainly is neither; what comes later
    /// is shown all the same.
    private func merged(_ subject: RoomSubject, _ own: TitleStillSubject, held: RoomStagePicture? = nil, posters: AsyncStream<NSImage>?) -> AsyncStream<RoomStagePicture?> {
        let source = stills, patience = patience
        return AsyncStream { continuation in
            let task = Task { @MainActor in
                let given = Given(continuation, standIn: held)
                if let first = source.flatMap({ self.remembered(subject, own, in: $0) }) ?? held { given.give(first) }
                // Without a service nothing more can come for a page's own pictures; a poster still can.
                if source == nil, posters == nil { given.giveNothing() }
                let stills = source.map { self.answers(subject, own, from: $0) }
                let poster = Task { @MainActor in
                    guard let posters else { return }
                    for await image in posters {
                        guard !Task.isCancelled else { return }
                        if let picture = RoomStagePicture(image, isFrame: true) { given.give(picture) }
                    }
                    if !Task.isCancelled { given.endPosters() }
                }
                let still = Task { @MainActor in
                    guard let stills else { return }
                    for await answer in stills {
                        guard !Task.isCancelled else { return }
                        switch answer {
                        case .still(let picture): given.give(picture)
                        case .none(let takesBack): given.takeBackStill(takesBack)
                        }
                    }
                }
                let clock = Task { @MainActor in
                    try? await Task.sleep(for: patience)
                    if !Task.isCancelled { given.giveNothing() }
                }
                await withTaskCancellationHandler {
                    await still.value
                    await poster.value
                    if given.something { clock.cancel() }
                    await clock.value
                } onCancel: { poster.cancel(); still.cancel(); clock.cancel() }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

// MARK: - What a page writes

private struct RoomStageKey: EnvironmentKey {
    static let defaultValue: RoomStage? = nil
}

extension EnvironmentValues {
    /// The ground of the window this page is in; nil in a window of its own.
    var roomStage: RoomStage? {
        get { self[RoomStageKey.self] }
        set { self[RoomStageKey.self] = newValue }
    }
}

private struct RoomSubjectModifier: ViewModifier {
    let subject: RoomSubject?
    @Environment(\.roomStage) private var stage

    func body(content: Content) -> some View {
        content.onChange(of: subject, initial: true) { _, next in if let next { stage?.show(next) } }
            // A page that lay behind the settings had no say; now the ground is its own again.
            .onChange(of: stage == nil) { if let subject { stage?.show(subject) } }
    }
}

private struct RoomFocusModifier: ViewModifier {
    let focus: RoomFocus
    @Environment(\.roomStage) private var stage

    func body(content: Content) -> some View {
        content.onChange(of: focus, initial: true) { _, next in stage?.setFocus(next) }
            .onChange(of: stage == nil) { stage?.setFocus(focus) }
    }
}

extension View {
    /// The film this page is about. nil keeps the one before it (settings, live, search).
    func roomSubject(_ subject: RoomSubject?) -> some View { modifier(RoomSubjectModifier(subject: subject)) }
    /// How much of the film this page can bear behind its text.
    func roomFocus(_ focus: RoomFocus) -> some View { modifier(RoomFocusModifier(focus: focus)) }
}
