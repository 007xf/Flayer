import AppKit
import SwiftUI

private typealias SampleText = FlayerRenderSampleText

/// What the detail surfaces photograph: a title of the home fixture, its page, and a synthetic reading of it. Every name, summary and
/// picture is invented; the pictures are gradients and shapes drawn in code, and nothing is read from a library or asked of a service.
@MainActor
enum FlayerRenderDetail {
    enum Scene {
        case film, filmFewCast, filmLongOverview, filmOverviewExpanded
        case series, series60, seriesSources, noMatch, matchingOff, loading, stale, unavailable, noArt, missingPlaybackFile, scrolled, contrast
    }

    private static var folder: String { SampleText.pick("/Volumes/Shelf/影片", latin: "/Volumes/Shelf/Films") }  // l10n-ignore

    /// The title the scene opens: the film or the series of the home fixture.
    static func pick(_ scene: Scene) -> (HomeModel) -> HomeTitle? {
        let film: Set<Scene> = [.film, .filmFewCast, .filmLongOverview, .filmOverviewExpanded, .noArt, .missingPlaybackFile, .loading, .stale]
        return { model in
            if film.contains(scene) { return model.allTitles.first { $0.kind == .film && $0.isUnfinished } ?? model.allTitles.first { $0.kind == .film } }
            return model.hero ?? model.allTitles.first { $0.kind == .series }
        }
    }

    static func fixture(_ scene: Scene, title: HomeTitle) -> TitleDetailFixture {
        switch scene {
        case .film: return film(title)
        case .filmFewCast:
            var value = film(title, cast: 3, extraMissingFile: true)
            value.enrichment = .ready(details(of: value, cast: 3), freshness: .fresh)
            return value
        case .filmLongOverview: return film(title, overview: longOverview)
        case .filmOverviewExpanded:
            var value = film(title, overview: longOverview)
            value.overviewExpanded = true
            return value
        case .series: return series(title)
        case .series60: return series60(title)
        case .seriesSources: return seriesSources(title)
        case .noMatch: return localOnly(title, state: .none(.noMatch))
        case .matchingOff: return localOnly(title, state: .none(.matchingOff))
        case .unavailable: return localOnly(title, state: .unavailable)
        case .loading:
            var value = film(title)
            value.enrichment = .loading
            value.tmdbBackdrop = nil
            return value
        case .stale:
            var value = film(title)
            if case .ready(let details, _)? = value.enrichment { value.enrichment = .ready(details, freshness: .stale) }
            return value
        case .noArt:
            var value = film(title)
            value.backdrop = nil
            value.tmdbBackdrop = nil
            value.hidesPoster = true
            value.images = [:]
            return value
        case .missingPlaybackFile:
            var value = film(title)
            if let file = value.local.playbackFile { value.missing = [file.id] }
            return value
        case .scrolled:
            var value = series(title)
            value.scrolled = true
            return value
        case .contrast:
            var value = series(title)
            value.tmdbBackdrop = white(size: NSSize(width: 1280, height: 720))
            value.backdrop = nil
            return value
        }
    }

    // MARK: Film

    /// Invented cast of the film and the series (name, role). `--sample-text latin` swaps the Chinese names and roles for English ones.
    static var castNames: [(String, String)] { SampleText.pick([
        ("林知夏", "苏念"), ("周砚", "陈默"), ("许青禾", "渡船船长"), ("唐一鸣", "少年陈默"), ("沈未央", "邮差"), ("顾北辰", "阿岚"),  // l10n-ignore
        ("叶小舟", "灯塔管理员"), ("程野", "年轻的苏念"), ("白露", "镇长"), ("陆川行", "医生"), ("宋闻溪", "报幕员"), ("季和光", "站长"),  // l10n-ignore
    ], latin: [
        ("Mira Lowell", "Nora Hale"), ("Daniel Ashby", "Ethan Cole"), ("Tessa Brandt", "Ferry Captain"), ("Owen Marsh", "Young Ethan"),
        ("Lena Whitlock", "Postman"), ("Victor Hale", "Alan"), ("Jonas Pike", "Lighthouse Keeper"), ("Rafe Doran", "Young Nora"),
        ("Willa Frost", "Mayor"), ("Gideon Roche", "Doctor"), ("Iris Calder", "Announcer"), ("Silas Ward", "Station Master"),
    ]) }

    private static func film(_ title: HomeTitle, overview: String? = nil, cast: Int = 12, extraMissingFile: Bool = false) -> TitleDetailFixture {
        let tech = TitleDetailTechnicalFacts(container: "mkv", videoCodec: "HEVC", audioCodec: "E-AC-3",
                                             resolution: .init(width: 3840, height: 2160), audioTrackCount: 3, subtitleTrackCount: 5)
        var files = [TitleDetailFile(id: 1, url: URL(fileURLWithPath: "\(folder)/\(title.displayTitle)/\(title.displayTitle).2020.2160p.mkv"), title: title.displayTitle, duration: 7680,
                                     resumePosition: 4920, lastPlayed: Date(timeIntervalSince1970: 1_799_000_000), technical: tech)]
        if extraMissingFile {
            files.append(TitleDetailFile(id: 2, url: URL(fileURLWithPath: "\(folder)/\(title.displayTitle)/\(title.displayTitle).2020.1080p.mp4"), title: title.displayTitle, duration: 7680,
                                         technical: .init(container: "mp4", videoCodec: "H.264", audioCodec: "AAC", resolution: .init(width: 1920, height: 1080), audioTrackCount: 1, subtitleTrackCount: 0)))
        }
        let local = TitleDetailLocal(titleKey: title.key, displayTitle: title.displayTitle, year: 2020, kind: .film, files: files, preferredFileID: 1)
        var fixture = TitleDetailFixture(local: local, enrichment: nil)
        fixture.missing = extraMissingFile ? [2] : []
        fixture.backdrop = backdrop(seed: 2)
        fixture.tmdbBackdrop = backdrop(seed: 2)
        let details = filmDetails(title, overview: overview, cast: cast)
        fixture.enrichment = .ready(details, freshness: .fresh)
        for (index, member) in details.cast.enumerated() {
            if let profile = member.profile { fixture.images[profile] = FlayerRenderImages.poster(seed: index + 3, size: NSSize(width: 144, height: 144), playMark: false) }
        }
        return fixture
    }

    private static func details(of fixture: TitleDetailFixture, cast: Int) -> TMDBTitleDetails {
        if case .ready(var details, _)? = fixture.enrichment { details.cast = Array(details.cast.prefix(cast)); return details }
        return TMDBTitleDetails()
    }

    private static var filmOverview: String { SampleText.pick("一座在地图上早已消失的小站，每到深夜还会有一班没有时刻表的列车进站。站长的女儿为了找到失踪的父亲，登上了这班车，却发现每节车厢里都停着一段被人遗忘的夜晚。天亮之前她必须决定，是带着答案下车，还是留在车上继续寻找。",  // l10n-ignore
        latin: "A small station that vanished from every map still receives one timetable-less train after midnight. To find her missing father, the station master's daughter boards it and discovers that each carriage holds a night someone has forgotten. Before dawn she must decide whether to step off with an answer or stay on and keep searching.") }

    private static var longOverview: String {
        String(repeating: SampleText.pick("一座在地图上早已消失的小站，每到深夜还会有一班没有时刻表的列车进站，站长的女儿登上了这班车，发现每节车厢里都停着一段被人遗忘的夜晚。",  // l10n-ignore
                                          latin: "A small station that vanished from every map still receives one timetable-less train after midnight, and the station master's daughter boards it to find that each carriage holds a night someone has forgotten. "),
               count: 4)
    }

    private static func filmDetails(_ title: HomeTitle, overview: String?, cast: Int) -> TMDBTitleDetails {
        var details = TMDBTitleDetails()
        details.title = title.displayTitle
        details.originalTitle = "Platform Seven"
        details.originalLanguage = "zh"
        details.overview = overview ?? filmOverview
        details.runtimeMinutes = 128
        details.releaseDate = "2020-09-17"
        details.genres = [TMDBGenre(id: 1, name: SampleText.pick("剧情", latin: "Drama")), TMDBGenre(id: 2, name: SampleText.pick("悬疑", latin: "Mystery"))]  // l10n-ignore
        details.directors = [TMDBPerson(id: 1, name: SampleText.pick("周砚", latin: "Daniel Ashby"), profile: nil)]  // l10n-ignore
        details.productionCountries = [TMDBProductionCountry(code: "CN", name: SampleText.pick("中国大陆", latin: "China"))]  // l10n-ignore
        details.cast = castNames.prefix(cast).enumerated().map { index, entry in
            TMDBCastMember(id: index, name: entry.0, character: entry.1, profile: index == 3 ? nil : TMDBDetailImage(kind: .profile, path: "/person\(index).jpg"))
        }
        details.backdrop = TMDBDetailImage(kind: .backdrop, path: "/backdrop.jpg")
        return details
    }

    // MARK: Series

    private static func seriesFile(_ id: Int64, _ title: HomeTitle, season: Int?, episode: Int?, end: Int? = nil, duration: Double = 2700, resume: Double = 0,
                                   watched: Bool = false, special: Bool = false, frame: Bool = true, name: String? = nil) -> TitleDetailFile {
        let tag = season.map { "S\(String(format: "%02d", $0))" } ?? "SP"
        let number = episode.map { "E\(String(format: "%02d", $0))" } ?? ""
        let file = name ?? "\(title.displayTitle).\(tag)\(number).1080p.mkv"
        return TitleDetailFile(id: id, url: URL(fileURLWithPath: "\(folder)/\(title.displayTitle)/\(file)"), title: title.displayTitle, season: season, seasonEnd: nil, episode: episode,
                               episodeEnd: end, isSpecial: special, duration: duration, resumePosition: resume, watched: watched,
                               lastPlayed: watched || resume > 0 ? Date(timeIntervalSince1970: 1_799_000_000 + Double(id)) : nil,
                               technical: .init(container: "mkv", videoCodec: "H.264", audioCodec: "AAC", resolution: .init(width: 1920, height: 1080), audioTrackCount: 2, subtitleTrackCount: 2),
                               frameThumbnailFile: frame ? URL(fileURLWithPath: "/fixture/frames/\(id).jpg") : nil)
    }

    private static var episodeNames: [String] {
        SampleText.pick(["白色走廊", "第一张处方", "值班室的灯", "漫长的白班", "雪夜", "", "风暴之夜", "交班", "天亮以后", "旧病历"],  // l10n-ignore
                        latin: ["The White Corridor", "The First Prescription", "The Ward Light", "The Long Day Shift", "Snow Night", "", "Night of the Storm",
                                "Handover", "After Daybreak", "The Old Chart"])
    }
    private static var episodeOverviews: [String] { SampleText.pick([
        "新来的医生在第一个夜班里被推进了急诊室，他必须在没有人指导的情况下处理三位同时到达的病人。",  // l10n-ignore
        "一张写错剂量的处方被及时发现，却牵出了药房里一桩没有人愿意提起的旧事。",  // l10n-ignore
        "值班室的灯总在凌晨三点闪烁，护士长说那是线路的问题，可没有人愿意独自留在那里。",  // l10n-ignore
        "夜班医生被临时调去白班，第一次在阳光下看见这家医院的样子，也第一次和白天的主任正面冲突。",  // l10n-ignore
        "大雪封路，救护车进不来，医生只能在电话里指导一位父亲为孩子做急救。",  // l10n-ignore
        "",
        "台风过境的一夜，医院同时收治了一场车祸的六名伤者。两集连播，保存为同一个文件。",  // l10n-ignore
        "护士长要调走了，最后一个夜班，她把那本记了七年的值班日志交给了医生。",  // l10n-ignore
        "第一季终。医生要决定是回到市中心的大医院，还是留在这里继续值夜班。",  // l10n-ignore
        "一份十年前的病历被意外翻出，上面的签名属于一位早已离开的医生。",  // l10n-ignore
    ], latin: [
        "On the first night shift a new doctor is pushed into the emergency room and must treat three patients who arrive at once, with nobody to guide him.",
        "A prescription with the wrong dose is caught in time, but it stirs up an old affair in the pharmacy that no one wants to mention.",
        "The light in the duty room flickers every night at three. The head nurse blames the wiring, yet nobody wants to stay there alone.",
        "The night doctor is moved to the day shift, sees the hospital in sunlight for the first time, and clashes with the daytime chief.",
        "Heavy snow closes the road and the ambulance cannot get through, so the doctor talks a father through first aid for his child by phone.",
        "",
        "On the night a typhoon passes, the hospital takes in six people hurt in a crash. Two episodes in a row, saved as one file.",
        "The head nurse is being transferred. On her last night shift she hands the doctor the duty log she has kept for seven years.",
        "Season finale. The doctor must decide whether to return to the big city hospital or stay here and keep working nights.",
        "A medical chart from ten years ago turns up by accident, signed by a doctor who left long ago.",
    ]) }

    private static func series(_ title: HomeTitle) -> TitleDetailFixture {
        var files: [TitleDetailFile] = [seriesFile(10, title, season: 0, episode: 1, duration: 900, watched: true, special: true, name: "\(title.displayTitle).SP01.\(SampleText.pick("幕后", latin: "Behind the Scenes")).mkv")]  // l10n-ignore
        for number in 1...10 {
            switch number {
            case 1, 2, 3: files.append(seriesFile(100 + Int64(number), title, season: 1, episode: number, watched: true))
            case 4: files.append(seriesFile(104, title, season: 1, episode: 4, resume: 1500))
            case 6: files.append(seriesFile(106, title, season: 1, episode: 6, frame: false))
            case 7: files.append(seriesFile(107, title, season: 1, episode: 7, end: 8, duration: 5460))
            case 8: break
            default: files.append(seriesFile(100 + Int64(number), title, season: 1, episode: number))
            }
        }
        files.append(seriesFile(201, title, season: 2, episode: 1))
        files.append(seriesFile(202, title, season: 2, episode: 2))
        files.append(seriesFile(300, title, season: nil, episode: nil, name: SampleText.pick("花絮合集.mkv", latin: "Outtakes Compilation.mkv")))  // l10n-ignore
        let local = TitleDetailLocal(titleKey: title.key, displayTitle: title.displayTitle, year: 2019, kind: .series, files: files, preferredFileID: 104)
        var fixture = TitleDetailFixture(local: local, enrichment: nil)
        let details = seriesDetails(title)
        fixture.enrichment = .ready(details, freshness: .fresh)
        fixture.backdrop = backdrop(seed: 5)
        fixture.tmdbBackdrop = backdrop(seed: 5)
        fixture.seasons[1] = seasonOne()
        for episode in seasonOne().episodes { if let still = episode.still { fixture.images[still] = FlayerRenderImages.poster(seed: episode.number + 20, size: NSSize(width: 320, height: 180), playMark: false) } }
        for file in files { if let frame = file.frameThumbnailFile { fixture.frames[frame] = FlayerRenderImages.poster(seed: Int(file.id) % 40 + 9, size: NSSize(width: 320, height: 180), playMark: false) } }
        for (index, member) in details.cast.enumerated() {
            if let profile = member.profile { fixture.images[profile] = FlayerRenderImages.poster(seed: index + 3, size: NSSize(width: 144, height: 144), playMark: false) }
        }
        fixture.selectedSeason = .numbered(1)
        return fixture
    }

    private static func seriesDetails(_ title: HomeTitle) -> TMDBTitleDetails {
        var details = TMDBTitleDetails()
        details.title = title.displayTitle
        details.originalTitle = "Night Shift Doctors"
        details.originalLanguage = "zh"
        details.overview = SampleText.pick("一家郊区医院的夜班，没有明星医生，只有一群在凌晨和疲惫打交道的人。每一集是一个夜晚，也是一个关于责任和选择的小故事。",  // l10n-ignore
                                           latin: "Night shifts at a suburban hospital: no star doctors, only people who spend the small hours dealing with exhaustion. Each episode is one night and one small story about duty and choice.")
        details.runtimeMinutes = 45
        details.releaseDate = "2019-03-01"
        details.genres = [TMDBGenre(id: 1, name: SampleText.pick("剧情", latin: "Drama")), TMDBGenre(id: 2, name: SampleText.pick("医疗", latin: "Medical"))]  // l10n-ignore
        details.creators = [TMDBPerson(id: 1, name: SampleText.pick("陈默", latin: "Marcus Ellery"), profile: nil)]  // l10n-ignore
        details.productionCountries = [TMDBProductionCountry(code: "CN", name: SampleText.pick("中国大陆", latin: "China"))]  // l10n-ignore
        details.seasons = [TMDBSeasonSummary(seasonNumber: 0, name: nil, overview: nil, airDate: nil, episodeCount: 1, poster: nil),
                           TMDBSeasonSummary(seasonNumber: 1, name: nil, overview: nil, airDate: "2019-03-01", episodeCount: 10, poster: nil),
                           TMDBSeasonSummary(seasonNumber: 2, name: nil, overview: nil, airDate: "2020-03-01", episodeCount: 8, poster: nil)]
        details.cast = castNames.prefix(9).enumerated().map { index, entry in
            TMDBCastMember(id: index, name: entry.0, character: entry.1, profile: index == 4 ? nil : TMDBDetailImage(kind: .profile, path: "/person\(index).jpg"))
        }
        details.backdrop = TMDBDetailImage(kind: .backdrop, path: "/backdrop.jpg")
        return details
    }

    private static func seasonOne() -> TMDBSeasonDetails {
        let episodes = (1...10).map { number -> TMDBEpisodeDetails in
            let name = episodeNames[number - 1]
            return TMDBEpisodeDetails(number: number, name: name.isEmpty ? nil : name, overview: episodeOverviews[number - 1].isEmpty ? nil : episodeOverviews[number - 1],
                                      airDate: String(format: "2019-03-%02d", 1 + (number - 1) * 3), runtimeMinutes: number == 6 ? 45 : 44 + number % 4,
                                      still: number == 6 ? nil : TMDBDetailImage(kind: .still, path: "/still\(number).jpg"))
        }
        return TMDBSeasonDetails(seasonNumber: 1, name: nil, overview: nil, airDate: "2019-03-01", poster: nil, episodes: episodes)
    }

    private static func series60(_ title: HomeTitle) -> TitleDetailFixture {
        let files = (1...60).map { seriesFile(1000 + Int64($0), title, season: 1, episode: $0, watched: $0 < 12, frame: true) }
        let local = TitleDetailLocal(titleKey: title.key, displayTitle: title.displayTitle, year: 2019, kind: .series, files: files, preferredFileID: 1012)
        var fixture = TitleDetailFixture(local: local, enrichment: nil)
        var details = seriesDetails(title)
        details.seasons = [TMDBSeasonSummary(seasonNumber: 1, name: nil, overview: nil, airDate: "2019-03-01", episodeCount: 60, poster: nil)]
        fixture.enrichment = .ready(details, freshness: .fresh)
        fixture.backdrop = backdrop(seed: 5)
        fixture.tmdbBackdrop = backdrop(seed: 5)
        fixture.seasons[1] = TMDBSeasonDetails(seasonNumber: 1, name: nil, overview: nil, airDate: "2019-03-01", poster: nil, episodes: (1...60).map {
            TMDBEpisodeDetails(number: $0, name: SampleText.pick("夜巡 \($0)", latin: "Night Round \($0)"), overview: SampleText.pick("第 \($0) 夜的值班记录。", latin: "The duty log of night \($0)."), airDate: nil, runtimeMinutes: 45, still: nil)  // l10n-ignore
        })
        for file in files { if let frame = file.frameThumbnailFile { fixture.frames[frame] = FlayerRenderImages.poster(seed: Int(file.id) % 40 + 9, size: NSSize(width: 320, height: 180), playMark: false) } }
        fixture.selectedSeason = .numbered(1)
        fixture.scrolled = true
        return fixture
    }

    private struct FixtureDrives: RemoteDriveResolving {
        let namesByHost: [String: String]

        func owns(_ url: URL) -> Bool {
            guard let host = url.host else { return false }
            return namesByHost[host] != nil
        }

        func driveID(of url: URL) -> String? {
            guard let host = url.host, namesByHost[host] != nil else { return nil }
            return "fixture-\(host)"
        }

        func displayName(of url: URL) -> String? {
            guard let host = url.host else { return nil }
            return namesByHost[host]
        }

        func resolve(_ source: MediaSource) async throws -> MediaSource { source }
    }

    /// One season of six episodes mixing local files, remote drives, merged alternate copies, zero/known track counts and
    /// listed-but-never-played in-memory entries, with no file-system or drive access.
    private static func seriesSources(_ title: HomeTitle) -> TitleDetailFixture {
        let names = episodeNames
        let titles = [names[0], names[1], names[2], names[3], names[4], names[9]]
        let archiveHost = "archive-drive.example.invalid"
        let cloudHost = "cloud-box.example.invalid"
        let drives = FixtureDrives(namesByHost: [archiveHost: "Archive Drive", cloudHost: "Cloud Box"])
        func localURL(_ episode: Int) -> URL {
            URL(fileURLWithPath: "\(folder)/\(title.displayTitle)/\(title.displayTitle).S01E\(String(format: "%02d", episode)).1080p.mkv")
        }
        func driveURL(host: String, _ episode: Int) -> URL {
            URL(string: "https://\(host)/dav/ep\(String(format: "%02d", episode)).mkv")!
        }

        let ep4URL = driveURL(host: archiveHost, 4)
        let ep5URL = localURL(5)
        let files: [TitleDetailFile] = [
            // 1: watched, local file, 2 audio / 3 subtitles
            TitleDetailFile(id: 501, url: localURL(1), title: "\(title.displayTitle).S01E01.1080p", season: 1, episode: 1, episodeTitle: titles[0],
                            duration: 2700, watched: true, lastPlayed: Date(timeIntervalSince1970: 1_799_000_501),
                            technical: .init(container: "mkv", videoCodec: "H.264", audioCodec: "AAC",
                                             resolution: .init(width: 1920, height: 1080), audioTrackCount: 2, subtitleTrackCount: 3),
                            frameThumbnailFile: URL(fileURLWithPath: "/fixture/frames/501.jpg")),
            // 2: part-way through, local primary + alternate on Archive Drive
            TitleDetailFile(id: 502, url: localURL(2), title: "\(title.displayTitle).S01E02.1080p", season: 1, episode: 2, episodeTitle: titles[1],
                            duration: 2700, resumePosition: 1500, watched: false, lastPlayed: Date(timeIntervalSince1970: 1_799_000_502),
                            technical: .init(container: "mkv", videoCodec: "H.264", audioCodec: "AAC",
                                             resolution: .init(width: 1920, height: 1080), audioTrackCount: 2, subtitleTrackCount: 2),
                            frameThumbnailFile: URL(fileURLWithPath: "/fixture/frames/502.jpg")),
            TitleDetailFile(id: 512, url: driveURL(host: archiveHost, 2), title: "\(title.displayTitle) S01E02", season: 1, episode: 2,
                            episodeTitle: titles[1], duration: 2700),
            // 3: drive file only (Archive Drive), played, 1 audio / 0 subtitles
            TitleDetailFile(id: 503, url: driveURL(host: archiveHost, 3), title: "\(title.displayTitle) S01E03", season: 1, episode: 3,
                            episodeTitle: titles[2], duration: 2700, watched: true, lastPlayed: Date(timeIntervalSince1970: 1_799_000_503),
                            technical: .init(container: "mkv", videoCodec: "HEVC", audioCodec: "AAC",
                                             resolution: .init(width: 1920, height: 1080), audioTrackCount: 1, subtitleTrackCount: 0),
                            frameThumbnailFile: URL(fileURLWithPath: "/fixture/frames/503.jpg")),
            // 4: drive file only (Archive Drive), listed but never played (in-memory id, no track counts)
            TitleDetailFile(id: TitleDetailFile.ephemeralID(for: ep4URL), url: ep4URL, title: "\(title.displayTitle) S01E04", season: 1, episode: 4,
                            episodeTitle: titles[3], technical: .init(container: "mkv")),
            // 5: local file, listed but never played (in-memory id, no track counts)
            TitleDetailFile(id: TitleDetailFile.ephemeralID(for: ep5URL), url: ep5URL, title: "\(title.displayTitle).S01E05.1080p", season: 1, episode: 5,
                            episodeTitle: titles[4], technical: .init(container: "mkv")),
            // 6: local primary + alternate on Cloud Box, watched, 1 audio / 0 subtitles
            TitleDetailFile(id: 506, url: localURL(6), title: "\(title.displayTitle).S01E06.1080p", season: 1, episode: 6, episodeTitle: titles[5],
                            duration: 2700, watched: true, lastPlayed: Date(timeIntervalSince1970: 1_799_000_506),
                            technical: .init(container: "mkv", videoCodec: "H.264", audioCodec: "AAC",
                                             resolution: .init(width: 1920, height: 1080), audioTrackCount: 1, subtitleTrackCount: 0),
                            frameThumbnailFile: URL(fileURLWithPath: "/fixture/frames/506.jpg")),
            TitleDetailFile(id: 516, url: driveURL(host: cloudHost, 6), title: "\(title.displayTitle) S01E06", season: 1, episode: 6,
                            episodeTitle: titles[5], duration: 2700),
        ]
        let local = TitleDetailLocal(titleKey: title.key, displayTitle: title.displayTitle, year: 2019, kind: .series, files: files,
                                     preferredFileID: 502, fileExists: { _ in true })
        var fixture = TitleDetailFixture(local: local, enrichment: .none(.noMatch))
        fixture.backdrop = backdrop(seed: 5)
        fixture.selectedSeason = .numbered(1)
        fixture.drives = drives
        for file in local.files {
            if let frame = file.frameThumbnailFile {
                fixture.frames[frame] = FlayerRenderImages.poster(seed: Int(file.id) % 40 + 9, size: NSSize(width: 320, height: 180), playMark: false)
            }
        }
        return fixture
    }

    /// A title TMDB knows nothing of: the local frames, the file names and the technical facts carry the page.
    private static func localOnly(_ title: HomeTitle, state: TitleDetailEnrichment<TMDBTitleDetails>) -> TitleDetailFixture {
        var files: [TitleDetailFile] = []
        for number in 1...4 {
            files.append(seriesFile(400 + Int64(number), title, season: 1, episode: number, resume: number == 3 ? 1200 : 0, watched: number < 3, name: SampleText.pick("\(title.displayTitle) 第\(number)集.mkv", latin: "\(title.displayTitle) Episode \(number).mkv")))  // l10n-ignore
        }
        let local = TitleDetailLocal(titleKey: title.key, displayTitle: title.displayTitle, year: nil, kind: .series, files: files, preferredFileID: 403)
        var fixture = TitleDetailFixture(local: local, enrichment: state)
        fixture.backdrop = backdrop(seed: 8)
        for file in files { if let frame = file.frameThumbnailFile { fixture.frames[frame] = FlayerRenderImages.poster(seed: Int(file.id) % 40 + 4, size: NSSize(width: 320, height: 180), playMark: false) } }
        return fixture
    }

    // MARK: Pictures

    /// A wide picture in code: a dusk gradient with a pale sun and a dark ridge. `seed` moves the hue.
    static func backdrop(seed: Int) -> NSImage {
        NSImage(size: NSSize(width: 1280, height: 720), flipped: false) { rect in
            let hue = CGFloat((seed * 37) % 100) / 100
            NSGradient(colors: [NSColor(hue: hue, saturation: 0.55, brightness: 0.30, alpha: 1), NSColor(hue: (hue + 0.06).truncatingRemainder(dividingBy: 1), saturation: 0.62, brightness: 0.75, alpha: 1),
                                NSColor(hue: (hue + 0.10).truncatingRemainder(dividingBy: 1), saturation: 0.45, brightness: 0.95, alpha: 1)])?.draw(in: rect, angle: 80)
            NSColor(white: 1, alpha: 0.85).setFill()
            NSBezierPath(ovalIn: NSRect(x: rect.width * 0.66, y: rect.height * 0.42, width: 150, height: 150)).fill()
            NSColor(white: 0.05, alpha: 1).setFill()
            let ridge = NSBezierPath()
            ridge.move(to: NSPoint(x: 0, y: 0)); ridge.line(to: NSPoint(x: 0, y: rect.height * 0.22))
            ridge.curve(to: NSPoint(x: rect.width * 0.5, y: rect.height * 0.28), controlPoint1: NSPoint(x: rect.width * 0.2, y: rect.height * 0.34), controlPoint2: NSPoint(x: rect.width * 0.35, y: rect.height * 0.2))
            ridge.curve(to: NSPoint(x: rect.width, y: rect.height * 0.2), controlPoint1: NSPoint(x: rect.width * 0.7, y: rect.height * 0.36), controlPoint2: NSPoint(x: rect.width * 0.85, y: rect.height * 0.14))
            ridge.line(to: NSPoint(x: rect.width, y: 0)); ridge.close(); ridge.fill()
            return true
        }
    }

    static func white(size: NSSize) -> NSImage {
        NSImage(size: size, flipped: false) { rect in NSColor.white.setFill(); rect.fill(); return true }
    }
}

extension FlayerRenderSurfaces {
    private static func detailSurface(_ name: String, _ scene: FlayerRenderDetail.Scene, size: CGSize? = nil, whiteHero: Bool = false, note: String,
                                      configure: @escaping (FlayerSession) -> Void = { _ in }) -> FlayerRenderSurface {
        let build: (FlayerRenderEnv) -> FlayerRenderBuilt = { env in
            var built = homeStage(env, .many, whiteHero: whiteHero,
                                  detail: DetailRequest(pick: FlayerRenderDetail.pick(scene), make: { FlayerRenderDetail.fixture(scene, title: $0) }),
                                  configure: configure)
            built.notes.append(note)
            return built
        }
        if let size { return FlayerRenderSurface(name: name, group: "home", size: size, build: build) }
        return FlayerRenderSurface(name: name, group: "home", usesWindowSize: true, build: build)
    }

    static let detail: [FlayerRenderSurface] = [
        detailSurface("detail-film", .film, note: "A film matched on TMDB (fresh): twelve people in the cast, one file, the details panel."),
        detailSurface("detail-film-few-cast", .filmFewCast, note: "Three people in the cast (no fade, no chevrons); the second file is not on disk."),
        detailSurface("detail-film-long-overview", .filmLongOverview, note: "A 600-character overview, collapsed to three lines with the show-more button."),
        detailSurface("detail-film-overview-expanded", .filmOverviewExpanded, note: "The same overview expanded: the card grows and the buttons move down with it."),
        detailSurface("detail-series", .series, note: "Specials, two seasons and an unnumbered file; S1E4 is partly watched and next up; S1E7-8 is one file; E6 has no still and no synopsis."),
        detailSurface("detail-series-60", .series60, note: "A 60-episode season, scrolled so that the pinned header shows under the top row."),
        detailSurface("detail-series-sources", .seriesSources, size: CGSize(width: 1180, height: 1280), note: "One season of six episodes across local files and two remote drives (Archive Drive, Cloud Box): merged alternate copies with also-on text, drive-only rows with drive display names, listed-but-never-played rows without track badges, and known track counts including zero."),
        detailSurface("detail-no-match", .noMatch, note: "No TMDB match: local frames, file names and technical facts, and the inline match-poster action."),
        detailSurface("detail-matching-off", .matchingOff, note: "Online matching is off: one quiet line in place of the overview."),
        detailSurface("detail-loading", .loading, note: "TMDB loading: skeleton bars for the overview and skeleton avatars in the cast slot; the local content is complete."),
        detailSurface("detail-stale", .stale, note: "Cached data shown with the stale chip."),
        detailSurface("detail-unavailable", .unavailable, note: "TMDB temporarily unavailable: local content and one hint line."),
        detailSurface("detail-no-art", .noArt, note: "No poster, no backdrop, no frame: the card ground is the dark panel with the faint brand gradient."),
        detailSurface("detail-missing-playback-file", .missingPlaybackFile, note: "The file the buttons would play is missing: both are off and the title says so."),
        detailSurface("detail-scrolled", .scrolled, note: "The card's buttons have scrolled away: the top row shows the title and a compact play button."),
        detailSurface("detail-narrow-640", .film, size: CGSize(width: 640, height: 400), note: "The minimum window: no sidebar, compact card."),
        detailSurface("detail-narrow-640-series", .series, size: CGSize(width: 640, height: 720), note: "Compact episode rows."),
        detailSurface("detail-wide-1920", .series, size: CGSize(width: 1920, height: 1080), note: "A wide window: the card spans the width, the sections stay at 1100 pt."),
        detailSurface("detail-error-drive-file", .film, note: "Playing the title's drive file failed with the back end's HTTP 404 file error: the notice at the top of the page with the Retry button.") { session in
            session.model.phase = .failed(FlayerRenderFixture.driveFileMissingFailure)
            session.snapshotFailedOpenDriveName = FlayerRenderFixture.failedDriveName
        },
        detailSurface("detail-contrast", .contrast, whiteHero: true, note: "A plain white backdrop and poster through the scrim: the worst case for the card's text (pairs with the contrast test)."),
        .init(name: "home-tile-hover-play", group: "home", size: CGSize(width: 640, height: 220)) { env in
            var built = FlayerRenderBuilt(view: env.host(HomeTileHoverPlayGallery().flayerTextScaleRoot()))
            built.notes.append("A wall tile with the pointer over it (hover is forced): the play button sits 7 pt in from the poster's bottom-leading corner. The tile beside it is at rest.")
            return built
        },
    ]
}

/// Two wall tiles: one under the pointer (hover forced) with the play button, one at rest.
private struct HomeTileHoverPlayGallery: View {
    var body: some View {
        HStack(alignment: .top, spacing: FlayerMetrics.homeTileGap) {
            FlayerPosterTile(title: "Night Shift", caption: "S1 · E4", image: FlayerRenderImages.poster(seed: 3, size: NSSize(width: 324, height: 486)), progress: 0.5, playOnHover: {}) {}
                .environment(\.flayerHoverOverride, true).frame(width: 150)
            FlayerPosterTile(title: "Platform Seven", caption: "2020", image: FlayerRenderImages.poster(seed: 11, size: NSSize(width: 324, height: 486)), progress: nil, playOnHover: {}) {}
                .environment(\.flayerHoverOverride, false).frame(width: 150)
        }
        .padding(FlayerMetrics.homeMargin)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(FlayerPalette.Surface.background)
    }
}
