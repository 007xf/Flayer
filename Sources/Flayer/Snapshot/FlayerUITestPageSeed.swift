import AppKit

/// Sample content for a real window on an isolated data root (`FLAYER_UI_TEST_SEED=pages`), so that the pages can be walked with a
/// real mouse. Only `launchIsolatedUITest` uses it. Everything lives under the test root: copies of one silent clip as the films and
/// episodes, pictures drawn in code, a local folder standing in for the NAS. Nothing is asked of a network or the Keychain, and
/// `FlayerSnapshotMode` stays off, so the pages run their normal paths.
@MainActor
enum FlayerUITestPageSeed {
    /// The script that opens the window puts its silent clip here, next to (not inside) the data folder.
    static let clipName = "seed-clip.mkv"

    enum Still: CaseIterable { case dusk, night, daylight }

    struct Item {
        /// Path under the media folder.
        let path: String
        let poster: FlayerRenderHome.KeyArt?
        let still: Still?
        /// Position and age of the play record; `resume` 0 with `watched` false is a title opened and left at the start.
        let resume: Double
        let watched: Bool
        let hoursAgo: Double
        var isEpisode: Bool { path.hasPrefix(FlayerUITestPageSeed.seriesFolder + "/") }
        var fileName: String { (path as NSString).lastPathComponent }
    }

    static let filmsFolder = "电影"  // l10n-ignore: sample folder name
    static let seriesFolder = "剧集/时轨之门"  // l10n-ignore: sample folder name
    static let libraryFolder = "示例影音库"  // l10n-ignore: sample folder name
    static let seriesTitle = "时轨之门"  // l10n-ignore: sample title
    static let shareName = "客厅 NAS"  // l10n-ignore: sample share name
    /// The most recently played title is the one with the very bright still, the hardest ground for text.
    static let items: [Item] = films + episodes

    private static let films: [Item] = [
        film("晴空物语 剧场版 (2023)", .neon, .daylight, resume: 150, watched: false, hoursAgo: 1),  // l10n-ignore
        film("雾港的回声 (2019)", .tealOrange, .night, resume: 260, watched: false, hoursAgo: 8),  // l10n-ignore
        film("晴空物语 (2021)", .paleCircle, nil, resume: 0, watched: true, hoursAgo: 20),  // l10n-ignore
        film("星环战记 (2023)", nil, nil, resume: 90, watched: false, hoursAgo: 26),  // l10n-ignore
    ]

    private static func film(_ name: String, _ poster: FlayerRenderHome.KeyArt?, _ still: Still?, resume: Double, watched: Bool,
                             hoursAgo: Double) -> Item {
        Item(path: filmsFolder + "/" + name + "/" + name + ".mkv", poster: poster, still: still, resume: resume, watched: watched, hoursAgo: hoursAgo)
    }

    private static let episodes: [Item] = (1...6).map(episode)

    private static func episode(_ number: Int) -> Item {
        let path: String = seriesFolder + "/Season 01/" + seriesTitle + " S01E0" + String(number) + ".mkv"
        let age: Double = number <= 2 ? Double(5 - number) : Double(30 + number)
        let resume: Double = number == 2 ? 330 : 0
        return Item(path: path, poster: nil, still: nil, resume: resume, watched: number == 1, hoursAgo: age)
    }
    /// The series keeps its own poster and still at its folder, the way media managers lay them out.
    static let seriesPoster = FlayerRenderHome.KeyArt.sunset
    static let seriesStill = Still.dusk

    struct Layout {
        let media: URL
        /// The library folder: the mounted volume of the drive browser and the source of the cinema.
        let library: URL
        /// Parallel to `items`.
        let files: [URL]
    }

    // MARK: Files

    /// Writes the media tree under `parent` (the test root). Safe to run again over an existing tree.
    static func writeMedia(under parent: URL) throws -> Layout {
        let fm = FileManager.default
        let clip = parent.appendingPathComponent(clipName)
        guard fm.fileExists(atPath: clip.path) else { throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: clip.path]) }
        let media = parent.appendingPathComponent("media", isDirectory: true)
        let library = media.appendingPathComponent(libraryFolder, isDirectory: true)
        var files: [URL] = []
        for item in items {
            let video = library.appendingPathComponent(item.path)
            try fm.createDirectory(at: video.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !fm.fileExists(atPath: video.path) { try fm.copyItem(at: clip, to: video) }
            files.append(video)
            let stem = video.deletingPathExtension()
            func beside(_ suffix: String) -> URL { stem.deletingLastPathComponent().appendingPathComponent(stem.lastPathComponent + suffix) }
            if let art = item.poster { try jpeg(art.image(title: displayName(stem.lastPathComponent)), width: 600, height: 900, to: beside("-poster.jpg")) }
            if let still = item.still { try jpeg(stillImage(still), width: 1920, height: 1080, to: beside("-fanart.jpg")) }
            if item.isEpisode { try jpeg(episodeImage(files.count), width: 640, height: 360, to: beside("-thumb.jpg")) }
            if item.still == .night {
                try Data("1\n00:00:01,000 --> 00:00:04,000\nSample line\n".utf8).write(to: beside(".zh.srt"))
            }
        }
        let series = library.appendingPathComponent(seriesFolder, isDirectory: true)
        try jpeg(seriesPoster.image(title: seriesTitle), width: 600, height: 900, to: series.appendingPathComponent("poster.jpg"))
        try jpeg(stillImage(seriesStill), width: 1920, height: 1080, to: series.appendingPathComponent("fanart.jpg"))
        return Layout(media: media, library: library, files: files)
    }

    private static func displayName(_ stem: String) -> String {
        stem.range(of: " (").map { String(stem[..<$0.lowerBound]) } ?? stem
    }

    // MARK: Pictures drawn in code

    private static func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }

    /// Three 16:9 stills that differ in both hue and lightness.
    static func stillImage(_ still: Still) -> NSImage {
        NSImage(size: NSSize(width: 960, height: 540), flipped: false) { rect in
            let w = rect.width, h = rect.height
            func sky(_ colors: [NSColor]) { NSGradient(colors: colors)?.draw(in: rect, angle: 90) }
            func disc(_ x: CGFloat, _ y: CGFloat, _ d: CGFloat, _ fill: NSColor) {
                fill.setFill(); NSBezierPath(ovalIn: NSRect(x: w * x, y: h * y, width: w * d, height: w * d)).fill()
            }
            func ridge(_ base: CGFloat, _ peak: CGFloat, _ fill: NSColor) {
                let path = NSBezierPath()
                path.move(to: .zero); path.line(to: NSPoint(x: 0, y: h * base))
                path.curve(to: NSPoint(x: w, y: h * base * 0.8), controlPoint1: NSPoint(x: w * 0.3, y: h * peak), controlPoint2: NSPoint(x: w * 0.6, y: h * base * 0.5))
                path.line(to: NSPoint(x: w, y: 0)); path.close()
                fill.setFill(); path.fill()
            }
            switch still {
            case .dusk:
                sky([color(0xF08A4B), color(0x9C3D78), color(0x2E2163)])
                disc(0.62, 0.34, 0.16, color(0xFFE2A8))
                ridge(0.36, 0.52, color(0x3A1E52)); ridge(0.22, 0.30, color(0x190F2C))
            case .night:
                sky([color(0x0C2A30), color(0x06141C), color(0x02060C)])
                disc(0.74, 0.62, 0.07, color(0xBFD6D2))
                ridge(0.26, 0.38, color(0x04101A))
                color(0xF2B45A).setFill()
                for index in 0..<9 { NSBezierPath(rect: NSRect(x: w * (0.08 + 0.1 * CGFloat(index)), y: h * 0.12, width: 6, height: 10)).fill() }
            case .daylight:
                sky([color(0xFFFDF6), color(0xEAF6FF), color(0xBFE3FF)])
                disc(0.70, 0.56, 0.13, color(0xFFFFFF))
                for (x, y) in [(0.08, 0.58), (0.15, 0.62), (0.40, 0.72), (0.47, 0.70)] { disc(x, y, 0.11, color(0xFFFFFF, 0.92)) }
                ridge(0.28, 0.42, color(0xD9EFD0)); ridge(0.16, 0.22, color(0xF4F1DC))
            }
            return true
        }
    }

    static func episodeImage(_ number: Int) -> NSImage {
        NSImage(size: NSSize(width: 640, height: 360), flipped: false) { rect in
            let hue = CGFloat((number * 61) % 360) / 360
            NSGradient(starting: NSColor(hue: hue, saturation: 0.7, brightness: 0.30, alpha: 1),
                       ending: NSColor(hue: hue + 0.08, saturation: 0.5, brightness: 0.85, alpha: 1))?.draw(in: rect, angle: 35)
            NSColor.black.withAlphaComponent(0.5).setFill()
            NSBezierPath(ovalIn: NSRect(x: 60 + CGFloat(number) * 55, y: 60, width: 150, height: 150)).fill()
            return true
        }
    }

    private static func jpeg(_ image: NSImage, width: Int, height: Int, to url: URL) throws {
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        try jpegData(image, width: width, height: height).write(to: url)
    }

    static func jpegData(_ image: NSImage, width: Int, height: Int) throws -> Data {
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
                                            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { throw CocoaError(.fileWriteUnknown) }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        image.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.restoreGraphicsState()
        guard let data = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.9]) else { throw CocoaError(.fileWriteUnknown) }
        return data
    }

    // MARK: Installing into a session

    /// Fills the library, switches the cinema and 影视 on, and puts the sample NAS in place of the drive browser.
    static func install(into session: FlayerSession, preferences: FlayerPreferencesStore, layout: Layout,
                        probeWait: Duration = .seconds(1.5), asksAboutMatching: Bool = FlayerUITestOptions.current.asksAboutMatching) async throws {
        var prefs = preferences.value
        prefs.vodEnabled = true
        prefs.cinemaEnabled = true
        prefs.onlinePosterNoticeDismissed = !asksAboutMatching
        prefs.onlinePosterNoticeVersion = asksAboutMatching ? 0 : FlayerPreferences.currentOnlinePosterNoticeVersion
        prefs.smbShares = [FlayerSMBShare(name: shareName, url: URL(string: "smb://nas.example.invalid/media")!)]
        preferences.value = prefs

        let library = session.controller.library
        for url in layout.files { library.noteOpened(source: MediaSource(url: url, kind: .file)) }
        // The background probes of the files finish before the play records are written.
        try await Task.sleep(for: probeWait)
        // The probed length of the clip; the script's default length when nothing could read it.
        let clipDuration = layout.files.first.flatMap { library.item(for: $0)?.duration }.flatMap { $0 > 0 ? $0 : nil } ?? 600
        let records = zip(items, layout.files).map { item, url in
            (url, FlayerRenderHomeFixture.Spec(file: item.fileName, duration: clipDuration, resume: item.resume, watched: item.watched, hoursAgo: item.hoursAgo))
        }
        FlayerRenderHomeFixture.writePlayRecords(records, into: library)

        _ = try await session.cinema.addLocalOrUSBFolder(layout.library)
        session.snapshotVodPage = FlayerRenderSurfaces.vodPageFixture(named: "vod-browse-grid")
        session.driveBrowser = try await driveBrowser(for: session, preferences: preferences, layout: layout)
        await session.home.model.refreshAndWait()
    }

    /// The drive browser over the local folder: real listings, watch states and playback; drawn pictures; fake lookup, no drives.
    static func driveBrowser(for session: FlayerSession, preferences: FlayerPreferencesStore, layout: Layout) async throws -> NASBrowserState {
        let folder = layout.library
        let environment = NASBrowserEnvironment(
            mounter: SampleShareMounter(folder: folder), playlist: session.controller.playlist,
            open: { [weak session] in session?.open($0) },
            openItem: { _, _ in },
            loadSubtitle: { [weak session] url in
                guard let session, session.hasMedia else { return }
                session.loadExternal(url, kind: .subtitle)
            },
            makeClient: { MediaServerClient(account: $0, deviceID: "sample") }, probe: { _ in throw CancellationError() },
            dismiss: { [weak session] in session?.ui.overlay = .none },
            mountedVolumes: { [folder] }, drives: { [] },
            verifyWebDAV: { _, _, _ in throw CancellationError() }, storeWebDAVPassword: { _, _ in throw CancellationError() })

        let listing = LiveDriveListing(drives: { [] })
        let pictures = FakeDrivePictureService()
        var sources: [DriveBrowserSource] = [.volume(folder)]
        sources += preferences.value.smbShares.map { .share($0.id) }
        var pending = [folder], number = 0
        while let next = pending.popLast() {
            for entry in try await listing.list(DriveFolderRef(source: .volume(folder), url: next)) {
                if entry.kind == .folder { pending.append(entry.url) }
                guard entry.kind == .media else { continue }
                number += 1
                let data = try jpegData(episodeImage(number), width: 320, height: 180)
                for source in sources {
                    guard let identity = listing.identity(for: entry, in: DriveFolderRef(source: source, url: next)) else { continue }
                    pictures.script(.picture(DrivePicture(kind: .shareFrame, imageData: data, pixelWidth: 320, pixelHeight: 180,
                                                          cacheKey: "sample:\(number)")), for: identity)
                }
            }
        }
        let watch = LiveDriveWatchStore(library: session.controller.library, recordsHistory: { preferences.value.persistHistory })
        let state = NASBrowserState(environment: environment,
                                    services: DriveBrowserServices(listing: listing, watch: watch, pictures: pictures, lookup: FakeDriveOnlineLookup(),
                                                                   art: session.driveArt))
        state.openDetail = { [weak state] entry in state?.showDetail(entry) }
        state.refreshVolumes()
        return state
    }

    /// Puts the window on its first page. The settings window is opened by the caller, after the main window is up.
    static func show(_ page: FlayerUITestOptions.Page, in session: FlayerSession) {
        switch page {
        case .home, .settings: session.ui.navigation.select(.home)
        case .recents: session.ui.navigation.select(.recents)
        case .cinema: session.ui.navigation.select(.cinema)
        case .vod: session.ui.navigation.select(.vod)
        case .drives: session.ui.navigation.select(.drives)
        case .detail:
            if let series = session.home.model.model.allTitles.first(where: { $0.displayTitle == seriesTitle }) {
                session.ui.navigation.openTitle(key: series.key)
            }
        }
    }
}

/// "Connecting" the sample share hands back the local folder; no network and no mount.
private struct SampleShareMounter: NetworkShareMounting {
    let folder: URL
    func mount(_ url: URL, guest: Bool) async throws -> URL { folder }
    func unmount(_ volume: URL) async throws {}
}
