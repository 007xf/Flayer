import AppKit

/// Where every order to play and to go back meets the camera (`RoomCamera`). Pages, menus, keys and cards never talk to the camera:
/// a film started through `open` pushes in, and `leavePlayback` is the one way out.
@MainActor
extension FlayerSession {
    /// A film is about to open: tells the camera in the same turn as the click. `task` is the open itself; if nothing came of it, the
    /// camera goes back.
    func cameraFollows(_ request: FlayerOpenRequest, _ task: Task<Void, Never>) {
        guard let order = cameraBegins(request) else { return }
        Task { [weak self] in
            await task.value
            self?.cameraEnds(order)
        }
    }

    /// The number of this order to play, for `cameraEnds`; nil when the camera has nothing to do with it.
    func cameraBegins(_ request: FlayerOpenRequest) -> Int? {
        guard let camera = roomCamera, !request.appendToPlaylist else { return nil }
        cameraOrder += 1
        camera.enter(roomCue(of: request.source))
        return cameraOrder
    }

    /// The open is over, whatever became of it. Only the latest order speaks for the camera: one that was superseded (a title's offline
    /// copy that was not there, a second click) ends while the newer one has not yet reached the player.
    func cameraEnds(_ order: Int) {
        if order == cameraOrder { roomCamera?.openEnded() }
    }

    /// Back from the film to the room: the menu, ⌘W, Esc in a window, the back button and the cards that close. The player is closed
    /// when the camera has arrived, and only once.
    func leavePlayback() {
        if ui.roomMove == .leaving { return }
        // Nothing to go back from: closing the player all the same would give up the engine that is ready for the first film.
        guard canLeavePlayback || controller.hasOpenInFlight || model.media != nil else { return }
        ui.filmWasLeft()
        selectionWhenLeft = ui.homeSelection
        timesLeft += 1
        // Turned back before the player had begun: the order itself is withdrawn, so it does not start on the way.
        if ui.roomMove == .entering, !hasMedia { cancelOpen() }
        ui.controlsStayOut = !controlsShown
        if let camera = roomCamera, camera.leave(still: roomCue(for: model.media?.sourceURL).still) { return }
        ui.controlsStayOut = false
        controller.close()
    }

    /// The camera has arrived in the room: the film that was left is closed. What a page could not play meanwhile is told only now: an error
    /// has no place while there is a film, and the close would have made it an old one. Not when something else was opened since.
    func closeOnArrival() {
        let before = controller.generation, failed = failedOnTheWay
        failedOnTheWay = nil
        controller.close()
        closedOnArrival = (before, controller.generation)
        if let failed, failed.generation == before { report(failed.error) }
    }

    /// What an order that needs time before it reaches the player keeps of the moment in which it was given.
    struct OpeningMark {
        fileprivate let generation: UInt64, timesLeft: Int
        /// Once the order's own open has begun.
        var opened: OpeningMark { OpeningMark(generation: generation &+ 1, timesLeft: timesLeft) }
    }
    var openingMark: OpeningMark { OpeningMark(generation: controller.generation, timesLeft: timesLeft) }

    /// Whether such an order still counts: nothing else was opened or closed since, and the user has not gone back from a film since. The
    /// close on arrival is nothing of the kind for an order given on the way back: the film was left already.
    func isStill(_ mark: OpeningMark) -> Bool {
        let now = controller.generation
        guard mark.timesLeft == timesLeft else { return false }
        return now == mark.generation || closedOnArrival.map { $0.before == mark.generation && $0.after == now } ?? false
    }

    /// Whether there is a film to go back from.
    var canLeavePlayback: Bool { ui.roomMove != .leaving && (hasMedia || ui.roomMove == .entering) }

    /// Whether there is a film for the pages and for every entry into them (a click, a menu item, a shortcut). On the way back there is none
    /// any more, although the player still has it: it is closed on arrival. The camera, the picture and the player's own layer ask `hasMedia`.
    var filmIsHere: Bool { hasMedia && ui.roomMove != .leaving }

    /// The player says that it plays, but this open has shown no picture yet. That can last as long as the source likes.
    var awaitsFirstPicture: Bool { model.phase == .playing && controller.item.stage != .none && !controller.firstFramePresented }

    /// What is inside a folder or a playlist is known only when it plays, however it was handed over: a drop and the open panel give both
    /// as plain files. (A playlist on the net is a stream.)
    func roomCue(of source: FlayerOpenRequest.Source) -> RoomCue {
        var cue = roomCue(for: Self.firstURL(of: source))
        switch source {
        case .folder, .playlist: cue.kindIsKnown = false
        case .url, .files:
            if let url = Self.firstURL(of: source), url.isFileURL, url.hasDirectoryPath || PlaylistStore.isPlaylistFile(url) { cue.kindIsKnown = false }
        case .text: break
        }
        return cue
    }

    // MARK: What the start of a film changes on the pages

    /// The start of a film changes the home page (the history has a new first film, another one is current), but nobody is to see that while
    /// the page fades out, and one evaluation of it is a late frame. So from the order to play on the page keeps what it shows. It gets the
    /// new state when it is out of the tree, or, when the camera turned round, once the window rests in the room again.
    func settlePages() {
        defer { followWatchedFilm() }
        if ui.roomMove == .entering {
            guard !pagesAreHeld else { return }
            pagesAreHeld = true
            home.model.hold()
            return
        }
        guard pagesAreHeld, !ui.pagesMounted || ui.roomMove == nil && !hasMedia else { return }
        pagesAreHeld = false
        home.model.release()
        guard let played = playedWhileHeld else { return }
        playedWhileHeld = nil
        // On the way back the pages can be clicked already: a film the user chose meanwhile stays.
        if ui.homeSelection == played.before { choosePlayed(played.url) }
    }

    /// While a film has the window there is no page to name the film of the ground, and the page that comes back for the way back would first
    /// have to read the library and look for a picture, over the ground of the film before. So the ground is named and made meanwhile.
    private func followWatchedFilm() {
        guard !ui.pagesMounted else {
            watchedFilm?.cancel(); watchedFilm = nil
            return
        }
        guard watchedFilm == nil else { return }
        let changes = controller.library.watchStateChanges()
        watchedFilm = Task { [weak self] in
            await self?.nameWatchedFilm()
            for await _ in changes {
                guard !Task.isCancelled else { return }
                await self?.nameWatchedFilm()
            }
        }
    }

    /// `url` is what the player has loaded: its film is the current one of the home page.
    func pagesFollow(_ url: URL) {
        guard pagesAreHeld else {
            // On the way back the user may have chosen another one already.
            if filmIsHere || ui.roomMove == .leaving && ui.homeSelection == selectionWhenLeft { choosePlayed(url) }
            return
        }
        // It is told again with every change of the player's state; what the user has chosen since the first time counts. A slow source may
        // tell it for the first time on the way back: then it is what has been chosen since the film was left.
        if playedWhileHeld?.url != url { playedWhileHeld = (url, ui.roomMove == .leaving ? selectionWhenLeft : ui.homeSelection) }
    }

    private func choosePlayed(_ url: URL) {
        let choice = HomeSelection.playing(url, in: home.model.model)
        if ui.homeSelection != choice { ui.homeSelection = choice }
    }

    static func firstURL(of source: FlayerOpenRequest.Source) -> URL? {
        switch source {
        case .url(let url), .folder(let url), .playlist(let url): return url
        case .files(let urls): return urls.first
        case .text: return nil
        }
    }

    /// What the window can know about a file before the player has opened it: the still of its film if that is in memory, and its shape
    /// if the library has seen it. A still of another film is worse than none.
    func roomCue(for url: URL?) -> RoomCue {
        guard let url else { return RoomCue() }
        var cue = RoomCue()
        cue.isMusic = PlaylistStore.isAudioFile(url)
        cue.keepsWindow = cue.isMusic || MediaSource(url: url, kind: .file).isImage
        if let known = knownAspects[url] { cue.aspect = known }
        else if let item = controller.library.item(for: url), item.width > 0, item.height > 0 { cue.aspect = Double(item.width) / Double(item.height) }
        if !cue.keepsWindow { cue.still = roomStill(for: url) }
        return cue
    }

    /// Music, whatever the player calls its cover: a picture inside the file is a video track to mpv, so `isAudioOnly` is false then. It
    /// goes by the file's name, and otherwise by its tracks: sound, and one picture that is no film.
    static func isMusic(_ media: FlayerMediaInfo, tracks: [FlayerTrack]) -> Bool {
        if media.isAudioOnly { return true }
        if let url = media.sourceURL, !media.isLive, PlaylistStore.isAudioFile(url) { return true }
        let pictures = tracks.filter { $0.id.kind == .video }
        guard pictures.count == 1, tracks.contains(where: { $0.id.kind == .audio }), let codec = pictures[0].codec?.lowercased() else { return false }
        if ["png", "bmp", "webp", "tiff"].contains(codec) { return true }
        // Cameras record Motion JPEG too, but into these containers.
        return codec == "mjpeg" && !["avi", "mov", "mkv", "mjpeg", "mjpg"].contains(media.container?.lowercased() ?? "")
    }

    /// The shape the player gave a file, rotated and with its pixels' own shape: the library knows only the stored width and height.
    func noteAspect(_ aspect: Double) {
        guard let url = model.media?.sourceURL else { return }
        if knownAspects[url] != aspect { knownAspects[url] = aspect }
    }

    private func roomStill(for url: URL) -> CGImage? {
        let stage = ui.stage
        switch stage.subject.source {
        case .title(let title) where Self.files(of: title).contains(url): return stage.still
        case .cinema(let title) where title.entries.contains { $0.stableURL == url }: return stage.still
        // A page that hands over its own pictures plays its own film when it said so (`playbackStartedFromDetail`); a file dropped on it
        // or opened from the menu is another one.
        case .pictures, .drive, .chart, .server:
            if let origin = ui.navigation.origin, origin.key == ui.navigation.route.titleKey, origin.urls.contains(url) { return stage.still }
        default: break
        }
        guard let title = home.model.model.allTitles.first(where: { Self.files(of: $0).contains(url) }) else { return nil }
        // The room may know the film by its poster only while its still is in memory by now (its card in 继续观看 asked for it).
        let subject = RoomSubject(id: title.key, source: .title(title))
        let picture = stage.provider?.cached(subject)
        if let picture, picture.kind == .still, !picture.isStandIn { return picture.image }
        if let known = stage.knownPicture(for: title.key), known.kind == .still, stage.provider?.isGone(known, of: subject) != true { return known.image }
        return picture?.kind == .still ? picture?.image : nil
    }

    private static func files(of title: HomeTitle) -> Set<URL> {
        Set(title.items.map(\.url) + [title.resumeItem.url] + title.memberFilms.flatMap { $0.title.items.map(\.url) })
    }
}
