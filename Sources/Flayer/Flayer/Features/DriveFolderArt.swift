import AppKit
import Combine

/// The picture of one folder of a listing: what the library knows of the films in it, and only where that is nothing the backdrop that
/// `DriveFolderPicture` looks for by the folder's name. The listing asks the library once for all its folders and hands each its answer; a folder asks
/// for nothing itself but the files of its own picture.
@MainActor
final class DriveFolderArt: ObservableObject {
    enum State: Equatable {
        /// Nobody has answered yet, or the picture is being read.
        case waiting
        case none
        case picture(NSImage)
    }

    /// What the library said.
    struct Answer: Equatable {
        var still: URL?
        /// One, or up to three that stand side by side.
        var posters: [URL] = []
        /// The season of a series several folders of the listing belong to.
        var season: Int?

        var isEmpty: Bool { still == nil && posters.isEmpty }

        /// The best first; a file that cannot be read leaves the next.
        func pictures(width: Int) -> [RoomTileArt.Key] {
            if posters.count > 1 { return [.collage(paths: posters.map(\.path), width: width)] }
            return [still.map { .still(path: $0.path, width: width) }, posters.first.map { .poster(path: $0.path, width: width) }].compactMap { $0 }
        }
    }

    /// For the ground of the window, where the folder comes to rest under the pointer or the keyboard.
    enum Ground {
        /// A wide picture, and the title it is of where it was looked up by name.
        case wide(NSImage, DriveLookupQuery?)
        case poster(NSImage)
    }

    @Published private(set) var state: State = .waiting
    @Published private(set) var season: Int?
    /// How many posters stand side by side in the library's picture; 1 for any other.
    var strips: Int { following == nil ? max(answer?.posters.count ?? 0, 1) : 1 }
    /// The lookup by name, which may go online.
    let online: DriveFolderPicture?
    private(set) var isVisible = false

    private let tiles: RoomTileArt
    private let width: @MainActor () -> Int
    private var answer: Answer?
    private var task: Task<Void, Never>?
    private var following: AnyCancellable?
    /// The picture in `state` was made from `answer`, not from an earlier one.
    private var isOfAnswer = false

    init(online: DriveFolderPicture?, answer: Answer?, tiles: RoomTileArt = .shared, width: @escaping @MainActor () -> Int = { DriveFrameDecoder.pixelWidth }) {
        self.online = online
        self.answer = answer
        self.tiles = tiles
        self.width = width
        season = answer?.season
    }

    deinit { task?.cancel() }

    /// What is drawn: a picture in memory is there in the first frame.
    var shown: State {
        guard case .waiting = state else { return state }
        if let hit = cached ?? (answer?.isEmpty == true ? online?.image : nil) { return .picture(hit) }
        return state
    }
    private var cached: NSImage? { answer?.pictures(width: width()).lazy.compactMap { [tiles] in tiles.cached($0) }.first }

    func appear() {
        isVisible = true
        if task == nil, following == nil { look() }
        else if following != nil { online?.appear() }
    }

    func disappear() {
        isVisible = false
        task?.cancel(); task = nil
        following = nil
        online?.disappear()
        // The tile has gone out of sight: the store of the pictures keeps this one as long as it has room.
        if case .picture = state { state = .waiting }
        isOfAnswer = false
    }

    func take(_ next: Answer) {
        guard next != answer else { return }
        let old = answer
        answer = next
        if season != next.season { season = next.season }
        if let old, old.still == next.still, old.posters == next.posters { return }
        isOfAnswer = false
        guard isVisible else { state = .waiting; return }
        // A backdrop that is there already is the better picture than a poster set in 16:9.
        if next.still == nil, following != nil, online?.image != nil { return }
        task?.cancel(); task = nil
        // The library has it now: what was being looked up online is given up.
        if !next.isEmpty, following != nil { following = nil; online?.disappear() }
        look()
    }

    /// The tiles have become wider. The present picture stays until the sharper one is made, and also where the files are gone: for a picture that is
    /// there nobody goes online.
    func sharpen() {
        online?.sharpen()
        guard isVisible, following == nil, answer?.isEmpty == false else { return }
        task?.cancel(); task = nil
        look(keepsPicture: isOfAnswer)
    }

    private func look(keepsPicture: Bool = false) {
        guard let answer else { return }
        let pictures = answer.pictures(width: width())
        guard !pictures.isEmpty else { return follow() }
        if let hit = tiles.cached(pictures[0]) { state = .picture(hit); isOfAnswer = true; return }
        task = Task { [weak self, tiles] in
            for key in pictures {
                let image = await tiles.image(key)
                guard !Task.isCancelled, let self else { return }
                if let image { self.state = .picture(image); self.isOfAnswer = true; self.task = nil; return }
            }
            guard let self else { return }
            self.task = nil
            if !keepsPicture { self.follow() }
        }
    }

    /// The library has no picture: the one that is looked up by name, or none.
    private func follow() {
        guard following == nil else { return }
        guard let online else { if state != .none { state = .none }; return }
        online.appear()
        following = online.$image.combineLatest(online.$isAwaited).sink { [weak self] image, isAwaited in
            let next: State = image.map { .picture($0) } ?? (isAwaited ? .waiting : .none)
            if let self, self.state != next { self.state = next }
        }
    }

    // MARK: The ground

    /// The width a still is read at for the window. It is not kept with the small pictures.
    static let groundWidth = 1920

    /// The still, else the backdrop that was looked up, else one poster: never a picture put together from several.
    func ground() async -> Ground? {
        if let still = answer?.still, let image = await Self.read({ RoomTileArt.make(.still(path: still.path, width: Self.groundWidth)) }) { return .wide(image, nil) }
        if let image = online?.image { return .wide(image, online?.query) }
        guard let poster = answer?.posters.first else { return nil }
        return await Self.read({ PosterDecoder.decode(fileAt: poster, pixelWidth: RoomTileArt.Width.tile)?.image }).map(Ground.poster)
    }

    private static func read(_ make: @escaping @Sendable () -> CGImage?) async -> NSImage? {
        guard let made = await Task.detached(priority: .userInitiated, operation: make).value else { return nil }
        return NSImage(cgImage: made, size: NSSize(width: made.width, height: made.height))
    }
}
