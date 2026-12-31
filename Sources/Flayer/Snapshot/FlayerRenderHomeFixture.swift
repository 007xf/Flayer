import AppKit

/// The library the home surfaces are photographed with: its own session and database (so that the other surfaces keep the small
/// fixture library they have), filled with invented titles. Which of them are "played" is decided per scene by writing the rows
/// again before each picture. Posters are drawn in code and seeded into the (passive) poster store; nothing is read from the
/// user's library and nothing is asked of a service.
@MainActor
final class FlayerRenderHomeFixture {
    /// One played file: its name decides the title, season and episode the way a real file name does.
    struct Spec {
        let file: String
        let duration: Double
        let resume: Double
        let watched: Bool
        let hoursAgo: Double
    }

    enum Scene {
        /// Many titles: a hero, the 接着看 strip and a wall of 23.
        case many
        /// A few titles: a hero and three tiles.
        case few
        /// Nothing played.
        case first
        /// Four days on Recently Played with every kind of picture a film may have: a still, a frame, a poster, none.
        case mixedRecents
        /// The same titles and one file with a very long name on Recently Played.
        case longRecents
    }

    // Invented names. Chinese ones carry the marker the localisation check expects on a literal that is data, not text.
    // The latin mode (`--sample-text latin`) names every title in English; one title has the same latin name in every list and on every page.
    private typealias SampleText = FlayerRenderSampleText

    static var many: [Spec] { [
        Spec(file: SampleText.pick("夜班医生 S02E05.mkv", latin: "Night Ward S02E05.mkv"), duration: 2700, resume: 1980, watched: false, hoursAgo: 1),  // l10n-ignore
        Spec(file: SampleText.pick("春日列车 S01E03.mkv", latin: "Spring Express S01E03.mkv"), duration: 2700, resume: 1500, watched: false, hoursAgo: 5),  // l10n-ignore
        Spec(file: SampleText.pick("第七号站台 (2020).mkv", latin: "Platform Seven (2020).mkv"), duration: 7200, resume: 3480, watched: false, hoursAgo: 9),  // l10n-ignore
        Spec(file: SampleText.pick("白塔档案 S01E09.mkv", latin: "White Tower Files S01E09.mkv"), duration: 2700, resume: 2340, watched: false, hoursAgo: 13),  // l10n-ignore
        Spec(file: SampleText.pick("雾港 (2019).mkv", latin: "Foggy Harbor (2019).mkv"), duration: 6000, resume: 0, watched: true, hoursAgo: 20),  // l10n-ignore
        Spec(file: SampleText.pick("群星之下 S01E01.mkv", latin: "Under the Stars S01E01.mkv"), duration: 2700, resume: 0, watched: true, hoursAgo: 26),  // l10n-ignore
        Spec(file: SampleText.pick("群星之下 S01E02.mkv", latin: "Under the Stars S01E02.mkv"), duration: 2700, resume: 0, watched: true, hoursAgo: 27),  // l10n-ignore
        Spec(file: SampleText.pick("群星之下 S01E03.mkv", latin: "Under the Stars S01E03.mkv"), duration: 2700, resume: 0, watched: true, hoursAgo: 28),  // l10n-ignore
        Spec(file: SampleText.pick("群星之下 S01E04.mkv", latin: "Under the Stars S01E04.mkv"), duration: 2700, resume: 0, watched: true, hoursAgo: 29),  // l10n-ignore
        Spec(file: SampleText.pick("纸鸢 (2016).mkv", latin: "Paper Kite (2016).mkv"), duration: 5400, resume: 2376, watched: false, hoursAgo: 34),  // l10n-ignore
        Spec(file: SampleText.pick("长夏 S02E04.mkv", latin: "Long Summer S02E04.mkv"), duration: 2700, resume: 1620, watched: false, hoursAgo: 40),  // l10n-ignore
        Spec(file: "Night Harbor (2022).mkv", duration: 6600, resume: 0, watched: true, hoursAgo: 46),
        Spec(file: SampleText.pick("灰烬与盐 (2018).mkv", latin: "Ash and Salt (2018).mkv"), duration: 5400, resume: 648, watched: false, hoursAgo: 52),  // l10n-ignore
        Spec(file: SampleText.pick("北纬线 S01E06.mkv", latin: "Northern Line S01E06.mkv"), duration: 2700, resume: 1971, watched: false, hoursAgo: 60),  // l10n-ignore
        Spec(file: SampleText.pick("小镇来信 (2020).mkv", latin: "Small Town Letters (2020).mkv"), duration: 5100, resume: 0, watched: true, hoursAgo: 70),  // l10n-ignore
        Spec(file: "The Quiet Tide (2017).mkv", duration: 5700, resume: 0, watched: true, hoursAgo: 80),
        Spec(file: "Glass Orchard (2015).mkv", duration: 6000, resume: 0, watched: true, hoursAgo: 90),
        Spec(file: "Winter Signal (2023).mkv", duration: 6300, resume: 2000, watched: false, hoursAgo: 100),
        Spec(file: "Copper Hills (2014).mkv", duration: 5200, resume: 0, watched: true, hoursAgo: 110),
        Spec(file: "Red Lantern Road (2013).mkv", duration: 5000, resume: 0, watched: true, hoursAgo: 120),
        Spec(file: "Tidewater (2012).mkv", duration: 5400, resume: 0, watched: true, hoursAgo: 130),
        Spec(file: "Silent Meridian (2011).mkv", duration: 6100, resume: 0, watched: true, hoursAgo: 140),
        Spec(file: "Harvest Moon (2010).mkv", duration: 5200, resume: 0, watched: true, hoursAgo: 150),
        Spec(file: "Blue Hour (2009).mkv", duration: 4800, resume: 0, watched: true, hoursAgo: 160),
        Spec(file: "Iron Garden (2008).mkv", duration: 5600, resume: 0, watched: true, hoursAgo: 170),
        Spec(file: "Salt Lines (2007).mkv", duration: 5900, resume: 0, watched: true, hoursAgo: 180),
        Spec(file: SampleText.pick("落日大道 (2006).mkv", latin: "Sunset Avenue (2006).mkv"), duration: 5400, resume: 0, watched: true, hoursAgo: 190),  // l10n-ignore
    ] }

    static var few: [Spec] { [
        Spec(file: SampleText.pick("深海灯塔 (2021).mkv", latin: "Lantern Reef (2021).mkv"), duration: 5400, resume: 2520, watched: false, hoursAgo: 2),  // l10n-ignore
        Spec(file: SampleText.pick("纸鸢 (2016).mkv", latin: "Paper Kite (2016).mkv"), duration: 5400, resume: 0, watched: true, hoursAgo: 30),  // l10n-ignore
        Spec(file: SampleText.pick("雾港 (2019).mkv", latin: "Foggy Harbor (2019).mkv"), duration: 6000, resume: 0, watched: true, hoursAgo: 50),  // l10n-ignore
        Spec(file: "Night Harbor (2022).mkv", duration: 6600, resume: 0, watched: true, hoursAgo: 70),
    ] }

    /// The titles of today and yesterday on Recently Played; `FlayerRenderRecents` says which picture each of them has.
    static var mixedRecents: [Spec] { [
        Spec(file: SampleText.pick("夜班医生 第01集.mkv", latin: "Night Ward S01E01.mkv"), duration: 2700, resume: 1200, watched: false, hoursAgo: 1),  // l10n-ignore
        Spec(file: SampleText.pick("山间航拍记录.mkv", latin: "Mountain Aerial Footage.mkv"), duration: 1820, resume: 640, watched: false, hoursAgo: 2),  // l10n-ignore
        Spec(file: SampleText.pick("未命名录像.mkv", latin: "Untitled Recording.mkv"), duration: 1560, resume: 0, watched: false, hoursAgo: 3),  // l10n-ignore
        Spec(file: SampleText.pick("第七号站台 (2020).mkv", latin: "Platform Seven (2020).mkv"), duration: 7200, resume: 3480, watched: false, hoursAgo: 26),  // l10n-ignore
        Spec(file: SampleText.pick("海边日落片段.mkv", latin: "Seaside Sunset Clip.mkv"), duration: 1240, resume: 0, watched: true, hoursAgo: 28),  // l10n-ignore
        Spec(file: SampleText.pick("会议录屏.mkv", latin: "Meeting Screen Capture.mkv"), duration: 960, resume: 0, watched: false, hoursAgo: 30),  // l10n-ignore
    ] }

    /// The days before those.
    static var earlierRecents: [Spec] { [
        Spec(file: SampleText.pick("时轨之门 (2011).mkv", latin: "Chrono Gate (2011).mkv"), duration: 6900, resume: 0, watched: true, hoursAgo: 34),  // l10n-ignore
        Spec(file: SampleText.pick("星环战记 S02E05.mkv", latin: "Star Ring Chronicle S02E05.mkv"), duration: 1440, resume: 720, watched: false, hoursAgo: 80),  // l10n-ignore
        Spec(file: SampleText.pick("雾港的回声 (2016).mkv", latin: "Echo of Fog Harbor (2016).mkv"), duration: 7020, resume: 4740, watched: false, hoursAgo: 400),  // l10n-ignore
    ] }

    /// A name that is no film title: it is cut under its picture and moves nothing. And the longest caption an episode has.
    static var longRecents: [Spec] { mixedRecents + earlierRecents + [
        Spec(file: SampleText.pick("白塔档案 S02E12.mkv", latin: "White Tower Files S02E12.mkv"), duration: 5400, resume: 1080, watched: false, hoursAgo: 0.5),  // l10n-ignore
        Spec(file: SampleText.pick("晴空物语 导演剪辑版 收藏纪念珍藏 蓝光原盘 第一次放映的完整录像与幕后花絮以及主创访谈合集.mkv",  // l10n-ignore
                                   latin: "Clear Sky Story the whole recording of the first screening with everything from behind the scenes and all interviews.mkv"),
             duration: 5400, resume: 1800, watched: false, hoursAgo: 1.5),
    ] }

    let library: MediaLibrary
    let playlist: PlaylistStore
    let coordinator: PlaybackCoordinator
    let session: FlayerSession
    private let files: [String: URL]
    /// Where a scene writes the pictures its tiles read.
    let pictures: URL

    init(work: URL) throws {
        let folder = work.appendingPathComponent("home-fixture", isDirectory: true)
        let media = folder.appendingPathComponent("media", isDirectory: true)
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        pictures = folder.appendingPathComponent("pictures", isDirectory: true)
        let defaults = FlayerUITestEnvironment.defaults ?? .standard
        library = MediaLibrary(databaseURL: folder.appendingPathComponent("library.sqlite"))
        playlist = PlaylistStore(fileURL: folder.appendingPathComponent("playlist.json"), defaults: defaults)
        coordinator = PlaybackCoordinator(configuration: .init(softwareRendering: true, audioEnabled: false, persistHistory: false),
                                          playlist: playlist, library: library, commandDefaults: defaults)
        session = FlayerSession(controller: coordinator)
        session.handoff = FlayerRenderSurfaces.standInHandoffCoordinator()
        var urls: [String: URL] = [:]
        for spec in Self.many + Self.few + Self.longRecents where urls[spec.file] == nil {
            let url = media.appendingPathComponent(spec.file)
            if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: Data()) }
            urls[spec.file] = url
        }
        files = urls
        for url in urls.values.sorted(by: { $0.path < $1.path }) { library.noteOpened(source: MediaSource(url: url, kind: .file)) }
        // Let the background metadata probes of the placeholder files finish before their values are written.
        RunLoop.main.run(until: Date().addingTimeInterval(2))
    }

    // MARK: Live rooms

    /// A room as the library keeps it: with the streamer and a picture of the last time, or (an old record) with nothing but its address.
    struct LiveRoomSpec {
        let url: String
        var title = ""
        var streamer = ""
        var cover: (film: FlayerRenderTileArt.Film, size: CGSize)?
        let hoursAgo: Double
    }

    private var liveRooms: [URL] = []

    /// Puts rooms into the library as watched so many hours ago; the next scene takes them out again.
    func watchLiveRooms(_ rooms: [LiveRoomSpec]) {
        for room in rooms {
            guard let url = URL(string: room.url) else { continue }
            library.noteOpened(source: MediaSource(url: url, kind: .url, title: room.title))
            liveRooms.append(url)
            guard let id = library.item(for: url)?.id else { continue }
            let cover = room.cover.map { FlayerRenderTileArt.write(FlayerRenderTileArt.cover($0.film, size: $0.size), to: pictures.appendingPathComponent("room-\(id).jpg")).path }
            _ = try? library.database?.run("UPDATE media SET last_played = ?, artist = ?, thumbnail_path = ? WHERE id = ?",
                                           [.real(Date().timeIntervalSince1970 - room.hoursAgo * 3600), .text(room.streamer), cover.map { .text($0) } ?? .null, .integer(id)])
        }
        library.refreshAll()
    }

    // MARK: Scenes

    /// Back to a clean session: no overlay, no error, no notices, default preferences (the first-time notice is shown or not by the scene).
    func reset() {
        FlayerRenderFixture.resetSession(session)
        FlayerRenderFixture.resetSharedSnapshotState()
    }

    /// Writes the rows of a scene: the files of the scene are played at the given times, every other file is not played at all.
    func install(_ scene: Scene) {
        for url in liveRooms { library.database.flatMap { _ = try? $0.run("UPDATE media SET last_played = NULL WHERE path = ?", [.text(url.absoluteString)]) } }
        let specs: [Spec]
        switch scene {
        case .many: specs = Self.many
        case .few: specs = Self.few
        case .first: specs = []
        case .mixedRecents: specs = Self.mixedRecents + Self.earlierRecents
        case .longRecents: specs = Self.longRecents
        }
        // The notice about online matching is part of the few-titles picture only (and dedicated online-notice surfaces).
        FlayerPreferencesStore.shared.value.onlinePosterNoticeDismissed = scene != .few
        FlayerPreferencesStore.shared.value.onlinePosterNoticeVersion = scene == .few ? 0 : FlayerPreferences.currentOnlinePosterNoticeVersion
        let chosen = Dictionary(specs.map { ($0.file, $0) }, uniquingKeysWith: { first, _ in first })
        Self.writePlayRecords(files.map { ($0.value, chosen[$0.key]) }, into: library)
    }

    /// Writes duration, position and play time of files the library already holds; a nil record marks a file as never played.
    static func writePlayRecords(_ records: [(URL, Spec?)], into library: MediaLibrary) {
        let now = Date().timeIntervalSince1970
        for (url, spec) in records {
            guard let id = library.item(for: url)?.id else { continue }
            if let spec {
                _ = try? library.database?.run("UPDATE media SET duration = ?, resume_position = ?, watched = ?, last_played = ? WHERE id = ?",
                                               [.real(spec.duration), .real(spec.resume), .integer(spec.watched ? 1 : 0), .real(now - spec.hoursAgo * 3600), .integer(id)])
            } else {
                _ = try? library.database?.run("UPDATE media SET duration = 0, resume_position = 0, watched = 0, last_played = NULL WHERE id = ?", [.integer(id)])
            }
        }
        library.refreshAll()
    }
}

/// Builds the home model of a session and gives every title a poster drawn in code, so that a picture shows the page as it looks once
/// the posters have arrived. With `keyArt` the hero, the 接着看 strip and a few tiles of the wall get bright, saturated pictures
/// that look like real key art (the rest keep the generated style), so that the hero is judged over posters of both kinds.
@MainActor
enum FlayerRenderHome {
    private final class Flag: @unchecked Sendable { var done = false }

    /// Waits (spinning the run loop) until the model reflects the library, then seeds the posters. `whiteHero` gives the hero's title a
    /// plain white poster (the contrast check). `mixedRecents` seeds a row with a portrait poster, a landscape frame picture, and
    /// unseeded placeholder tiles.
    static func prepare(_ session: FlayerSession, whiteHero: Bool = false, keyArt: Bool = false, mixedRecents: Bool = false) {
        let store = session.home.model
        let flag = Flag()
        Task { @MainActor in
            await store.refreshAndWait()
            flag.done = true
        }
        var spins = 0
        while !flag.done && spins < 600 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.025))
            spins += 1
        }
        let model = store.model
        if mixedRecents {
            session.home.posters.clearSeeded()
            for (index, title) in model.allTitles.enumerated() {
                let image: NSImage?
                switch index % 6 {
                case 0: image = KeyArt.sunset.image(title: title.displayTitle)
                case 1: image = FlayerRenderImages.poster(seed: 5, size: NSSize(width: 480, height: 270), playMark: false)
                case 2: image = nil
                case 3: image = poster(for: title)
                case 4: image = FlayerRenderImages.poster(seed: 9, size: NSSize(width: 480, height: 270), playMark: false)
                default: image = nil
                }
                if let image { session.home.posters.seed(image, forKey: title.key) }
            }
            return
        }
        var special: [String: Int] = [:]
        if keyArt {
            if let hero = model.hero { special[hero.key] = 0 }
            for (index, title) in model.continueWatching.enumerated() { special[title.key] = 1 + index % (KeyArt.allCases.count - 1) }
            for (index, title) in model.wall.enumerated() where index % 3 == 1 && special[title.key] == nil { special[title.key] = index / 3 % KeyArt.allCases.count }
        }
        for title in model.allTitles {
            let image: NSImage?
            if whiteHero, title.key == model.hero?.key {
                image = NSImage(size: NSSize(width: 324, height: 486), flipped: false) { rect in NSColor.white.setFill(); rect.fill(); return true }
            } else if let index = special[title.key], let art = KeyArt(rawValue: index) {
                image = art.image(title: title.displayTitle)
            } else {
                image = poster(for: title)
            }
            if let image { session.home.posters.seed(image, forKey: title.key) }
        }
    }

    /// Four bright, saturated posters drawn in code (no third-party artwork): a sunset with a dark silhouette, a teal and orange diagonal
    /// split, a pale poster with a large dark circle, and a neon gradient with stripes. The title is lettered on each.
    enum KeyArt: Int, CaseIterable {
        case sunset, tealOrange, paleCircle, neon

        func image(title: String) -> NSImage {
            NSImage(size: NSSize(width: 324, height: 486), flipped: false) { rect in
                let w = rect.width, h = rect.height
                func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
                    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
                }
                var ink = NSColor.white
                switch self {
                case .sunset:
                    NSGradient(colors: [color(0x3B1C6B), color(0xC2386E), color(0xFF8A3D), color(0xFFD36B)], atLocations: [0, 0.4, 0.72, 1], colorSpace: .sRGB)?
                        .draw(in: rect, angle: 90)
                    color(0xFFF1B8).setFill()
                    NSBezierPath(ovalIn: NSRect(x: w * 0.30, y: h * 0.40, width: w * 0.40, height: w * 0.40)).fill()
                    let ridge = NSBezierPath()
                    ridge.move(to: NSPoint(x: 0, y: 0)); ridge.line(to: NSPoint(x: 0, y: h * 0.30))
                    ridge.curve(to: NSPoint(x: w * 0.45, y: h * 0.36), controlPoint1: NSPoint(x: w * 0.12, y: h * 0.40), controlPoint2: NSPoint(x: w * 0.30, y: h * 0.30))
                    ridge.curve(to: NSPoint(x: w, y: h * 0.27), controlPoint1: NSPoint(x: w * 0.65, y: h * 0.44), controlPoint2: NSPoint(x: w * 0.85, y: h * 0.22))
                    ridge.line(to: NSPoint(x: w, y: 0)); ridge.close()
                    color(0x1A0E2B).setFill(); ridge.fill()
                    let figure = NSBezierPath(ovalIn: NSRect(x: w * 0.47, y: h * 0.395, width: w * 0.06, height: w * 0.06))
                    figure.append(NSBezierPath(roundedRect: NSRect(x: w * 0.465, y: h * 0.30, width: w * 0.07, height: h * 0.10), xRadius: 6, yRadius: 6))
                    color(0x1A0E2B).setFill(); figure.fill()
                case .tealOrange:
                    color(0x0E8F9C).setFill(); rect.fill()
                    let split = NSBezierPath()
                    split.move(to: NSPoint(x: w, y: 0)); split.line(to: NSPoint(x: w, y: h)); split.line(to: NSPoint(x: w * 0.25, y: h)); split.line(to: NSPoint(x: w * 0.75, y: 0)); split.close()
                    NSGradient(colors: [color(0xFF7A1A), color(0xFFB347)], atLocations: [0, 1], colorSpace: .sRGB)?.draw(in: split, angle: 60)
                    color(0x0B1F2A).setFill()
                    NSBezierPath(ovalIn: NSRect(x: w * 0.36, y: h * 0.50, width: w * 0.28, height: w * 0.28)).fill()
                    NSBezierPath(roundedRect: NSRect(x: w * 0.30, y: h * 0.18, width: w * 0.40, height: h * 0.34), xRadius: 40, yRadius: 40).fill()
                case .paleCircle:
                    color(0xF1EBDD).setFill(); rect.fill()
                    color(0x15161B).setFill()
                    NSBezierPath(ovalIn: NSRect(x: w * 0.10, y: h * 0.26, width: w * 0.80, height: w * 0.80)).fill()
                    color(0xE4572E).setFill()
                    NSBezierPath(ovalIn: NSRect(x: w * 0.62, y: h * 0.70, width: w * 0.16, height: w * 0.16)).fill()
                    ink = color(0x15161B)
                case .neon:
                    NSGradient(colors: [color(0x1B1464), color(0x7B2FF7), color(0xFF2E93), color(0xFFB000)], atLocations: [0, 0.35, 0.7, 1], colorSpace: .sRGB)?
                        .draw(in: rect, angle: 70)
                    color(0xFFFFFF, 0.22).setFill()
                    for index in 0..<7 { NSBezierPath(rect: NSRect(x: 0, y: h * 0.18 + CGFloat(index) * 14, width: w, height: 5)).fill() }
                    color(0x0B0B1E).setFill()
                    NSBezierPath(ovalIn: NSRect(x: w * 0.28, y: h * 0.42, width: w * 0.44, height: w * 0.44)).fill()
                }
                let style = NSMutableParagraphStyle(); style.alignment = .left
                let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 30, weight: .heavy), .foregroundColor: ink, .paragraphStyle: style]
                (title as NSString).draw(in: NSRect(x: 22, y: 26, width: w - 44, height: 80), withAttributes: attributes)
                return true
            }
        }
    }

    /// A generated poster, drawn in code with the app's own generator (seeded with the title's key, as the app seeds it; no text on it).
    static func poster(for title: HomeTitle) -> NSImage? {
        guard let image = GeneratedPosterRenderer.render(GeneratedPosterContent(title: title.displayTitle, seed: title.key), width: FlayerMetrics.posterPixelWidth) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }
}

/// The pictures of 最近播放 as they are once the page has its answers: nothing is read out of the fixture's library, and no video is opened.
@MainActor
enum FlayerRenderRecents {
    private enum Kind { case still, frame, poster, none }

    static func install(_ scene: FlayerRenderHomeFixture.Scene, in fixture: FlayerRenderHomeFixture) {
        let session = fixture.session, posters = session.home.posters, films = FlayerRenderTileArt.Film.allCases
        let kinds: [Kind] = scene == .many ? [.still, .still, .still, .poster, .still, .still, .poster] : [.still, .frame, .none, .poster, .still, .none, .still, .poster, .still, .frame]
        var stills: [String: URL] = [:], frames: [String: NSImage] = [:]
        posters.clearSeeded()
        for (index, title) in session.home.model.model.allTitles.sorted(by: { $0.lastPlayed > $1.lastPlayed }).enumerated() {
            let film = films[index % films.count]
            switch kinds[index % kinds.count] {
            case .still: stills[title.key] = FlayerRenderTileArt.write(FlayerRenderTileArt.still(film), to: fixture.pictures.appendingPathComponent("recents-\(film.rawValue).jpg"))
            case .frame: frames[title.key] = picture(FlayerRenderTileArt.still(film))
            case .poster: posters.seed(picture(FlayerRenderTileArt.poster(film, title: title.displayTitle)), forKey: title.key)
            case .none: break
            }
        }
        // The films of the home page have a still in memory, which comes first: with every kind of picture only the one on the ground keeps it.
        let ground = session.home.model.model.hero.flatMap { hero in session.ui.stage.provider?.cached(RoomSubject(id: hero.key, source: .title(hero))).map { (hero.key, $0.image) } }
        if scene != .many, let ground { stills[ground.0] = FlayerRenderTileArt.write(ground.1, to: fixture.pictures.appendingPathComponent("recents-ground.jpg")) }
        session.slots.set(RecentsArt(posters: posters, sources: .init(pictures: { [weak session] in scene == .many ? session?.ui.stage.provider : nil }, stored: { [stills] _ in StoredStills(files: stills) },
                                                                     mayShowStored: { true }, frame: { [frames] in frames[$0.key] })), for: FlayerSession.recentsArtSlot)
    }

    private static func picture(_ image: CGImage) -> NSImage { NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height)) }
}

extension FlayerRenderFixture {
    /// The home fixture, made on first use.
    func homeFixture() throws -> FlayerRenderHomeFixture {
        if let existing = homeFixtureStorage { return existing }
        let made = try FlayerRenderHomeFixture(work: work)
        homeFixtureStorage = made
        return made
    }
}
