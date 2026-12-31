import AppKit
import SwiftUI

private typealias SampleText = FlayerRenderSampleText

/// What the detail surfaces photograph: a title of the home fixture, its page, and a synthetic reading of it. Every name, summary and
/// picture is invented; the pictures are gradients and shapes drawn in code, and nothing is read from a library or asked of a service.
@MainActor
enum FlayerRenderDetail {
    enum Scene {
        case film, filmFewCast, filmLongOverview, filmOverviewExpanded
        case series, series60, seriesSources, seriesFilms, seriesSeason, seriesSpecialsCard, seriesFilmsUnnumbered
        case seriesRelated, seriesRelatedLoading, seriesRelatedUnmatched, seriesRelatedMany, seriesFilmUnits
        case noMatch, matchingOff, loading, stale, unavailable, noArt, missingPlaybackFile, scrolled, contrast
        /// 0.7.0: a predecessor's page with a split-off unit selected, and the unit's own page (`FlayerRenderSurfaces+DetailUnits`).
        case splitRelated, splitUnitPage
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
        case .seriesFilms: return starRingSeries(title, selected: .films)
        case .seriesSeason: return starRingSeries(title, selected: .numbered(2))
        case .seriesSpecialsCard: return starRingSeries(title, selected: .specials)
        case .seriesFilmsUnnumbered: return starRingSeries(title, selected: .unnumbered, includeUnnumbered: true)
        case .seriesRelated: return chronoGateSeries(title, variant: .related)
        case .seriesRelatedLoading: return chronoGateSeries(title, variant: .relatedLoading)
        case .seriesRelatedUnmatched: return chronoGateSeries(title, variant: .relatedUnmatched)
        case .seriesRelatedMany: return chronoGateSeries(title, variant: .relatedMany)
        case .seriesFilmUnits: return chronoGateSeries(title, variant: .filmUnits)
        case .splitRelated: return splitUnits(title, unitPage: false)
        case .splitUnitPage: return splitUnits(title, unitPage: true)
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
        var files: [TitleDetailFile] = [
            seriesFile(10, title, season: 0, episode: 1, duration: 900, watched: true, special: true, name: "\(title.displayTitle).SP01.\(SampleText.pick("幕后", latin: "Behind the Scenes")).mkv"),  // l10n-ignore
            TitleDetailFile(
                id: 11,
                url: URL(fileURLWithPath: "\(folder)/\(title.displayTitle)/\(title.displayTitle).S01E08.5.1080p.mkv"),
                title: "\(title.displayTitle).S01E08.5.1080p.mkv",
                season: 0,
                episode: nil,
                episodeTitle: SampleText.pick("面具之轨迹", latin: "Path of the Mask"),  // l10n-ignore
                isSpecial: true,
                fractionalEpisode: "8.5",
                duration: 1440,
                watched: true,
                lastPlayed: Date(timeIntervalSince1970: 1_799_000_011),
                technical: .init(container: "mkv", videoCodec: "H.264", audioCodec: "AAC", resolution: .init(width: 1920, height: 1080), audioTrackCount: 2, subtitleTrackCount: 2)
            ),
        ]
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

    /// Invented franchise `星环战记` (`Star Ring Chronicle`) covering theatrical films, multi-season card switching,
    /// specials/unnumbered fallback chips, placement notes (`按时长归类` and `手动归类`), and unmatched film fallback.
    private static func starRingSeries(_ title: HomeTitle, selected: TitleDetailSeason.ID, includeUnnumbered: Bool = false) -> TitleDetailFixture {
        let seriesName = SampleText.pick("星环战记", latin: "Star Ring Chronicle")  // l10n-ignore
        let baseFolder = "\(folder)/\(seriesName)"
        let s1Folder = SampleText.pick("第 1 季", latin: "Season 1")  // l10n-ignore
        let rootFolderLabel = SampleText.pick("剧集根目录", latin: "Series Root")  // l10n-ignore

        func epFile(_ id: Int64, season: Int?, episode: Int?, fractional: String? = nil, specialTag: String? = nil,
                    duration: Double = 1440, resume: Double = 0, watched: Bool = false, special: Bool = false,
                    note: TitleDetailPlacementNote? = nil, fileName: String) -> TitleDetailFile {
            TitleDetailFile(
                id: id,
                url: URL(fileURLWithPath: "\(baseFolder)/\(fileName)"),
                title: fileName,
                season: season,
                episode: episode,
                isSpecial: special,
                fractionalEpisode: fractional,
                specialTag: specialTag,
                duration: duration,
                resumePosition: resume,
                watched: watched,
                lastPlayed: (watched || resume > 0) ? Date(timeIntervalSince1970: 1_799_100_000 + Double(id)) : nil,
                technical: .init(container: "mkv", videoCodec: "HEVC", audioCodec: "AAC",
                                 resolution: .init(width: 1920, height: 1080), audioTrackCount: 2, subtitleTrackCount: 2),
                frameThumbnailFile: URL(fileURLWithPath: "/private/fixture/star-ring/frames/\(id).jpg"),
                placementNote: note
            )
        }

        // Specials (Season 0) — 2 items above the fold: one fractional recap, one OVA promoted by length
        let spFiles: [TitleDetailFile] = [
            epFile(701, season: 0, episode: nil, fractional: "8.5", duration: 1440, special: true,
                   fileName: "Specials/\(seriesName) 8.5.mkv"),
            epFile(703, season: 0, episode: nil, specialTag: "OVA", duration: 1800, special: true,
                   note: .byLengthSpecial(folderLabel: rootFolderLabel, fileMinutes: 30, episodeMinutes: 24,
                                          matchedName: SampleText.pick("OVA · 晴空的旋律", latin: "OVA · Clear Sky Melody")),  // l10n-ignore
                   fileName: "Bonus_Track.mkv"),
        ]
        // Season 1 (ep 1..6 watched, ep 7 in progress)
        var epFiles: [TitleDetailFile] = spFiles
        for n in 1...8 {
            epFiles.append(epFile(
                710 + Int64(n), season: 1, episode: n, duration: 1440,
                resume: n == 7 ? 600 : 0, watched: n < 7,
                fileName: "S01/\(seriesName).S01E\(String(format: "%02d", n)).mkv"
            ))
        }
        // Season 2 (unwatched)
        for n in 1...4 {
            epFiles.append(epFile(
                730 + Int64(n), season: 2, episode: n, duration: 1440,
                fileName: "S02/\(seriesName).S02E\(String(format: "%02d", n)).mkv"
            ))
        }
        if includeUnnumbered {
            epFiles.append(epFile(
                751, season: nil, episode: nil, duration: 1500, watched: false,
                note: .manual,
                fileName: SampleText.pick("剧集番外未编号.mkv", latin: "Unnumbered_Bonus_Cut.mkv")  // l10n-ignore
            ))
            epFiles.append(epFile(
                752, season: nil, episode: nil, duration: 1380, watched: true,
                fileName: SampleText.pick("先导预告集.mkv", latin: "Pilot_Preview.mkv")  // l10n-ignore
            ))
        }

        // Films (3 films so all key states stay above the fold:
        // #1 watched + by-length note, #2 partly watched + selected, #3 unmatched)
        let filmNames = SampleText.pick(
            ["星环战记 Ⅰ 起源", "复活的星环"],  // l10n-ignore
            latin: ["Star Ring I: Origin", "Star Ring: Awakening"]
        )
        let filmOverviews = SampleText.pick([
            "以新的视角重构第一季前半段：凌川第一次坐上星环驾驶舱的那一夜，以及晨曦号如何在包围中突围。",  // l10n-ignore
            "正篇结束一年后的完全新作。沉睡的星环在废弃的轨道城市中再次苏醒，凌川与旧日的对手不得不再度并肩作战。",  // l10n-ignore
        ], latin: [
            "Retells the opening half of season one: the night Lingchuan activates Star Ring and the Dawn's breakout from Jupiter orbit.",
            "A standalone sequel set one year after the series finale. As the dormant Star Ring awakens inside an abandoned colony, old rivals fight side by side.",
        ])
        let filmPosters = (1...2).compactMap { TMDBDetailImage(kind: .poster, path: "/star-film-p\($0).jpg") }
        let film2Backdrop = TMDBDetailImage(kind: .backdrop, path: "/star-film-b2.jpg")
        let s1Poster = TMDBDetailImage(kind: .poster, path: "/star-s1.jpg")
        let s2Poster = TMDBDetailImage(kind: .poster, path: "/star-s2.jpg")

        let film1File = TitleDetailFile(
            id: 801, url: URL(fileURLWithPath: "\(baseFolder)/S01/disc_extra_01.mkv"), title: "disc_extra_01",
            duration: 135 * 60, watched: true, lastPlayed: Date(timeIntervalSince1970: 1_799_200_000),
            placementNote: .byLengthFilm(folderLabel: s1Folder, fileMinutes: 135, episodeMinutes: 24)
        )
        let film2File = TitleDetailFile(
            id: 802, url: URL(fileURLWithPath: "\(baseFolder)/Movies/【Ⅱ 复活的星环】.mkv"), title: "【Ⅱ 复活的星环】",  // l10n-ignore
            duration: 112 * 60, resumePosition: 66 * 60, watched: false, lastPlayed: Date(timeIntervalSince1970: 1_799_300_000)
        )
        let film3File = TitleDetailFile(
            id: 803, url: URL(fileURLWithPath: "\(baseFolder)/Movies/【Ⅲ 归途】.mkv"), title: "【Ⅲ 归途】",  // l10n-ignore
            duration: 98 * 60,
            placementNote: .manual
        )

        let films: [TitleDetailMemberFilm] = [
            TitleDetailMemberFilm(
                id: "star-film-1", file: film1File, lockedTMDBMovieID: "4001", matchedTitle: filmNames[0], matchedYear: 2017,
                placementNote: film1File.placementNote,
                descriptor: .init(partNumber: 1, romanLabel: "Ⅰ", subtitle: SampleText.pick("起源", latin: "Origin"))  // l10n-ignore
            ),
            TitleDetailMemberFilm(
                id: "star-film-2", file: film2File, lockedTMDBMovieID: "4002", matchedTitle: filmNames[1], matchedYear: 2019,
                descriptor: .init(partNumber: 2, romanLabel: "Ⅱ", subtitle: SampleText.pick("复活的星环", latin: "Awakening"))  // l10n-ignore
            ),
            TitleDetailMemberFilm(
                id: "star-film-3", file: film3File,
                placementNote: .manual,
                descriptor: .init(partNumber: 3, romanLabel: "Ⅲ", subtitle: SampleText.pick("归途", latin: "Homeward"))  // l10n-ignore
            ),
        ]

        let local = TitleDetailLocal(
            titleKey: title.key, displayTitle: seriesName, year: 2006, kind: .series,
            files: epFiles, preferredFileID: 717, films: films, initialFilmKey: "star-film-2",
            fileExists: { _ in true }
        )

        let animationGenre = TMDBGenre(id: 16, name: SampleText.pick("动画", latin: "Animation"))  // l10n-ignore
        let sciFiGenre = TMDBGenre(id: 878, name: SampleText.pick("科幻", latin: "Sci-Fi"))  // l10n-ignore
        let adventureGenre = TMDBGenre(id: 12, name: SampleText.pick("冒险", latin: "Adventure"))  // l10n-ignore
        let creator = TMDBPerson(id: 10, name: SampleText.pick("远山朔", latin: "Saku Toyama"), profile: nil)  // l10n-ignore
        let film2Director = TMDBPerson(id: 11, name: SampleText.pick("白川由纪", latin: "Yuki Shirakawa"), profile: nil)  // l10n-ignore

        var seriesTMDB = TMDBTitleDetails()
        seriesTMDB.title = seriesName
        seriesTMDB.originalTitle = "Star Ring Chronicle"
        seriesTMDB.originalLanguage = "ja"
        seriesTMDB.overview = SampleText.pick(
            "星历 2140 年，环绕木星的六座轨道城市因能源配额爆发战争。少年驾驶员凌川在一次撤离中意外启动了被封存的古代机体「星环」，从此卷入一场关于真相与背叛的漫长战事。",  // l10n-ignore
            latin: "In Star Year 2140, six orbital cities around Jupiter go to war over energy quotas. During an evacuation, young pilot Lingchuan awakens the sealed ancient frame Star Ring and is drawn into a long conflict of truth and betrayal."
        )
        seriesTMDB.runtimeMinutes = 24
        seriesTMDB.releaseDate = "2006-04-06"
        seriesTMDB.genres = [animationGenre, sciFiGenre]
        seriesTMDB.creators = [creator]
        seriesTMDB.productionCountries = [TMDBProductionCountry(code: "JP", name: SampleText.pick("日本", latin: "Japan"))]  // l10n-ignore
        seriesTMDB.seasons = [
            TMDBSeasonSummary(seasonNumber: 0, name: nil, overview: nil, airDate: nil, episodeCount: 2, poster: nil),
            TMDBSeasonSummary(
                seasonNumber: 1, name: nil,
                overview: SampleText.pick(
                    "凌川加入独立舰队「晨曦号」，在木卫轨道线上与联合军周旋，并逐渐发现星环机体与失踪父亲之间的联系。",  // l10n-ignore
                    latin: "Lingchuan joins the independent vessel Dawn across the Jovian orbital front while uncovering links between Star Ring and his missing father."
                ),
                airDate: "2006-04-06", episodeCount: 25, poster: s1Poster
            ),
            TMDBSeasonSummary(
                seasonNumber: 2, name: nil,
                overview: SampleText.pick(
                    "停战两年后，昔日战友分属不同阵营。凌川受命护送一位身份不明的少女前往土星，旧日的面具下藏着第二次战争的起因。",  // l10n-ignore
                    latin: "Two years after the armistice, former allies stand on opposite sides. Ordered to escort an unnamed girl to Saturn, Lingchuan uncovers the spark of a second war."
                ),
                airDate: "2008-04-06", episodeCount: 25, poster: s2Poster
            ),
        ]
        seriesTMDB.cast = castNames.prefix(8).enumerated().map { idx, entry in
            TMDBCastMember(id: idx, name: entry.0, character: entry.1, profile: TMDBDetailImage(kind: .profile, path: "/star-person\(idx).jpg"))
        }

        let s0Episodes: [TMDBEpisodeDetails] = [
            TMDBEpisodeDetails(
                number: 1,
                name: SampleText.pick("8.5 面具之轨迹", latin: "8.5 Path of the Mask"),  // l10n-ignore
                overview: SampleText.pick("第一季与第二季之间的空白：面具男人的过去第一次被揭开。", latin: "Bridges the gap between seasons, revealing the masked officer's past."),  // l10n-ignore
                airDate: "2007-03-02", runtimeMinutes: 24, still: TMDBDetailImage(kind: .still, path: "/star-sp1.jpg")
            ),
            TMDBEpisodeDetails(
                number: 2,
                name: SampleText.pick("OVA · 晴空的旋律", latin: "OVA · Clear Sky Melody"),  // l10n-ignore
                overview: SampleText.pick("战后的一个夏日，晨曦号的船员们难得地放了一天假。", latin: "On one quiet summer afternoon after the war, the crew of the Dawn takes a rare day off."),  // l10n-ignore
                airDate: "2009-08-07", runtimeMinutes: 30, still: TMDBDetailImage(kind: .still, path: "/star-sp2.jpg")
            ),
        ]
        let s2Names = SampleText.pick(["两年后", "护送", "无名的少女", "土星航线"], latin: ["Two Years Later", "The Escort", "The Unnamed Girl", "Saturn Route"])  // l10n-ignore
        let s2Overviews = SampleText.pick([
            "停战协议签署后的第七百天，凌川在土星港口接到了一份没有署名的任务。",  // l10n-ignore
            "护送对象是一位不肯说出名字的少女，她似乎认识星环。",  // l10n-ignore
            "她说出的第一句话，是凌川父亲的代号。",  // l10n-ignore
            "进入土星光环带前夜，联合舰队的拦截信号出现在雷达边缘。",  // l10n-ignore
        ], latin: [
            "Seven hundred days after the treaty, Lingchuan receives an unsigned mission at Saturn Port.",
            "The passenger refuses to give her name, yet she seems to recognize Star Ring.",
            "The first words she speaks are Lingchuan's father's call sign.",
            "On the eve of crossing Saturn's rings, interceptor signals appear along the radar perimeter.",
        ])
        let s2Episodes = (1...4).map { n in
            TMDBEpisodeDetails(
                number: n, name: s2Names[n - 1], overview: s2Overviews[n - 1],
                airDate: String(format: "2008-04-%02d", 6 + (n - 1) * 7), runtimeMinutes: 24,
                still: TMDBDetailImage(kind: .still, path: "/star-s2-e\(n).jpg")
            )
        }

        let candidates: [TMDBMovieCandidate] = [
            TMDBMovieCandidate(id: "4001", title: filmNames[0], overview: filmOverviews[0], releaseDate: "2017-10-21", poster: filmPosters[0]),
            TMDBMovieCandidate(id: "4002", title: filmNames[1], overview: filmOverviews[1], releaseDate: "2019-02-09", poster: filmPosters[1], backdrop: film2Backdrop),
        ]
        let runtimes = [135, 112]
        let dates = ["2017-10-21", "2019-02-09"]
        var movieDetails: [String: TMDBTitleDetails] = [:]
        for idx in 0..<2 {
            var d = TMDBTitleDetails()
            d.title = filmNames[idx]
            d.originalTitle = "Star Ring Movie \(idx + 1)"
            d.overview = filmOverviews[idx]
            d.releaseDate = dates[idx]
            d.runtimeMinutes = runtimes[idx]
            d.genres = idx == 1 ? [animationGenre, sciFiGenre, adventureGenre] : [animationGenre, sciFiGenre]
            d.directors = [idx == 1 ? film2Director : creator]
            d.productionCountries = [TMDBProductionCountry(code: "JP", name: SampleText.pick("日本", latin: "Japan"))]  // l10n-ignore
            d.poster = filmPosters[idx]
            if idx == 1 {
                d.backdrop = film2Backdrop
                d.cast = castNames.prefix(6).enumerated().map { cIdx, entry in
                    TMDBCastMember(id: 50 + cIdx, name: entry.0, character: entry.1, profile: TMDBDetailImage(kind: .profile, path: "/star-person\(cIdx).jpg"))
                }
            }
            movieDetails["400\(idx + 1)"] = d
        }

        var fixture = TitleDetailFixture(local: local, enrichment: .ready(seriesTMDB, freshness: .fresh))
        fixture.poster = FlayerRenderImages.poster(seed: 19, size: NSSize(width: 360, height: 540), playMark: false)
        fixture.backdrop = backdrop(seed: 11)
        fixture.tmdbBackdrop = backdrop(seed: 11)
        fixture.seasons[0] = TMDBSeasonDetails(seasonNumber: 0, name: nil, overview: nil, airDate: nil, poster: nil, episodes: s0Episodes)
        fixture.seasons[2] = TMDBSeasonDetails(
            seasonNumber: 2, name: nil,
            overview: seriesTMDB.seasons[2].overview,
            airDate: "2008-04-06", poster: s2Poster, episodes: s2Episodes
        )
        fixture.movieCandidates = candidates
        fixture.filmDetails = movieDetails
        fixture.selectedSeason = selected
        fixture.selectedFilmKey = "star-film-2"

        if let s1Poster { fixture.images[s1Poster] = FlayerRenderImages.poster(seed: 22, size: NSSize(width: 360, height: 540), playMark: false) }
        if let s2Poster { fixture.images[s2Poster] = FlayerRenderImages.poster(seed: 35, size: NSSize(width: 360, height: 540), playMark: false) }
        for (idx, p) in filmPosters.enumerated() {
            fixture.images[p] = FlayerRenderImages.poster(seed: 41 + idx * 19, size: NSSize(width: 360, height: 540), playMark: false)
        }
        if let film2Backdrop { fixture.images[film2Backdrop] = backdrop(seed: 17) }
        for ep in s0Episodes + s2Episodes {
            if let still = ep.still {
                fixture.images[still] = FlayerRenderImages.poster(seed: ep.number * 11 + 5, size: NSSize(width: 320, height: 180), playMark: false)
            }
        }
        for (idx, member) in seriesTMDB.cast.enumerated() {
            if let profile = member.profile {
                fixture.images[profile] = FlayerRenderImages.poster(seed: idx + 6, size: NSSize(width: 144, height: 144), playMark: false)
            }
        }
        return fixture
    }

    private enum ChronoGateVariant {
        case related
        case relatedLoading
        case relatedUnmatched
        case relatedMany
        case filmUnits
    }

    /// Invented franchise `时轨之门` (`Chrono Gate`, 2011) for 0.6.2 related-series, unmatched-related,
    /// picker-overflow, and multi-part folder film unit surfaces (UI spec §5).
    private static func chronoGateSeries(_ title: HomeTitle, variant: ChronoGateVariant) -> TitleDetailFixture {
        let seriesName = SampleText.pick("时轨之门", latin: "Chrono Gate")  // l10n-ignore
        let related0Name = SampleText.pick("时轨之门 0", latin: "Chrono Gate 0")  // l10n-ignore
        let relatedEchoName = SampleText.pick("时轨之门：零之回响", latin: "Chrono Gate: Echo of Zero")  // l10n-ignore
        let relatedSideName = SampleText.pick("时轨之门 外传", latin: "Chrono Gate Side Story")  // l10n-ignore
        let unmatchedFolder = SampleText.pick("回廊记录", latin: "Corridor Logs")  // l10n-ignore
        let fogFilmTitle = SampleText.pick("时轨之门：雾港的回声", latin: "Chrono Gate: Echo of Fog Harbor")  // l10n-ignore
        let fogFolder = SampleText.pick("雾港的回声", latin: "Echo of Fog Harbor")  // l10n-ignore
        let webSeriesFolder = SampleText.pick("静默星图的计算", latin: "Silent Star Chart Calculation")  // l10n-ignore
        let singleFilmTitle = SampleText.pick("时轨之门：边界协定", latin: "Chrono Gate: Boundary Protocol")  // l10n-ignore
        let baseFolder = "\(folder)/（2011）\(seriesName)"  // l10n-ignore

        let tech = TitleDetailTechnicalFacts(
            container: "mkv", videoCodec: "HEVC", audioCodec: "FLAC",
            resolution: .init(width: 1920, height: 1080), audioTrackCount: 2, subtitleTrackCount: 2
        )

        func makeEp(_ id: Int64, path: String, season: Int?, episode: Int?, duration: Double = 1440,
                    resume: Double = 0, watched: Bool = false, frame: Bool = true) -> TitleDetailFile {
            let fileName = (path as NSString).lastPathComponent
            return TitleDetailFile(
                id: id,
                url: URL(fileURLWithPath: "\(baseFolder)/\(path)"),
                title: fileName,
                season: season,
                episode: episode,
                duration: duration,
                resumePosition: resume,
                watched: watched,
                lastPlayed: (watched || resume > 0) ? Date(timeIntervalSince1970: 1_799_500_000 + Double(id)) : nil,
                technical: tech,
                frameThumbnailFile: frame ? URL(fileURLWithPath: "/private/fixture/chrono-gate/frames/\(id).jpg") : nil
            )
        }

        var epFiles: [TitleDetailFile] = []
        let seasonCount = variant == .relatedMany ? 3 : 2
        for s in 1...seasonCount {
            for e in 1...4 {
                epFiles.append(makeEp(
                    900 + Int64(s * 20 + e),
                    path: "S0\(s)/\(seriesName) S0\(s)E\(String(format: "%02d", e)).mkv",
                    season: s,
                    episode: e,
                    watched: s == 1 && e <= 2
                ))
            }
        }
        epFiles.append(makeEp(
            999,
            path: SampleText.pick("花絮特辑.mkv", latin: "Bonus_Featurette.mkv"),  // l10n-ignore
            season: nil,
            episode: nil
        ))

        let related0Episodes: [TitleDetailFile] = (1...24).map { n in
            makeEp(
                1100 + Int64(n),
                path: " 0/[\(String(format: "%02d", n))][\(seriesName) 0][1080p].mkv",
                season: 1,
                episode: n,
                duration: 1440,
                resume: n == 2 ? 720 : 0,
                watched: n < 2,
                frame: n != 3
            )
        }
        let related0Group = TitleDetailRelatedSeries(
            key: "0",
            folderName: "0",
            compositeKey: MediaTitleParser.titleKey(title: "\(seriesName) 0", year: nil),
            compositeTitle: "\(seriesName) 0",
            tmdbSeriesID: "9102",
            matchedTitle: related0Name,
            matchedYear: 2018,
            isUserLocked: false,
            posterFile: nil,
            folderURL: URL(fileURLWithPath: "\(baseFolder)/ 0"),
            episodes: related0Episodes
        )

        let unmatchedEpisodes: [TitleDetailFile] = (1...5).map { n in
            makeEp(
                1200 + Int64(n),
                path: "\(unmatchedFolder)/\(unmatchedFolder)_\(String(format: "%02d", n)).mkv",
                season: nil,
                episode: n,
                duration: 1440,
                resume: n == 3 ? 660 : 0,
                watched: n < 3,
                frame: true
            )
        }
        let unmatchedGroup = TitleDetailRelatedSeries(
            key: unmatchedFolder,
            folderName: unmatchedFolder,
            compositeKey: MediaTitleParser.titleKey(title: "\(seriesName) \(unmatchedFolder)", year: nil),
            compositeTitle: "\(seriesName) \(unmatchedFolder)",
            tmdbSeriesID: nil,
            matchedTitle: nil,
            matchedYear: nil,
            isUserLocked: false,
            posterFile: nil,
            folderURL: URL(fileURLWithPath: "\(baseFolder)/\(unmatchedFolder)"),
            episodes: unmatchedEpisodes
        )

        var relatedGroups: [TitleDetailRelatedSeries] = [related0Group]
        if variant == .relatedUnmatched {
            relatedGroups.append(unmatchedGroup)
        } else if variant == .relatedMany {
            let echoEpisodes = (1...6).map { n in
                makeEp(1300 + Int64(n), path: "\(relatedEchoName)/0\(n).mkv", season: 1, episode: n)
            }
            let sideEpisodes = (1...4).map { n in
                makeEp(1400 + Int64(n), path: "\(relatedSideName)/0\(n).mkv", season: 1, episode: n)
            }
            relatedGroups.append(TitleDetailRelatedSeries(
                key: "echo",
                folderName: relatedEchoName,
                compositeKey: MediaTitleParser.titleKey(title: relatedEchoName, year: nil),
                compositeTitle: relatedEchoName,
                tmdbSeriesID: "9103",
                matchedTitle: relatedEchoName,
                matchedYear: 2020,
                folderURL: URL(fileURLWithPath: "\(baseFolder)/\(relatedEchoName)"),
                episodes: echoEpisodes
            ))
            relatedGroups.append(TitleDetailRelatedSeries(
                key: "side",
                folderName: relatedSideName,
                compositeKey: MediaTitleParser.titleKey(title: relatedSideName, year: nil),
                compositeTitle: relatedSideName,
                tmdbSeriesID: "9104",
                matchedTitle: relatedSideName,
                matchedYear: 2022,
                folderURL: URL(fileURLWithPath: "\(baseFolder)/\(relatedSideName)"),
                episodes: sideEpisodes
            ))
            relatedGroups.append(unmatchedGroup)
        }

        let fogFile = makeEp(1501, path: "\(fogFolder)/01.mkv", season: nil, episode: nil, duration: 90 * 60, watched: false)
        let webParts: [TitleDetailFile] = (1...4).map { idx in
            let isPart2 = idx == 2
            return makeEp(
                1510 + Int64(idx),
                path: "\(webSeriesFolder)/0\(idx).mkv",
                season: nil,
                episode: nil,
                duration: 12 * 60,
                resume: isPart2 ? 12 * 60 * 0.4 : 0,
                watched: idx < 2
            )
        }
        let singleFilmFile = makeEp(
            1520,
            path: "Movies/\(singleFilmTitle) (2015).mkv",
            season: nil,
            episode: nil,
            duration: 96 * 60,
            watched: true
        )

        let films: [TitleDetailMemberFilm] = [
            TitleDetailMemberFilm(
                id: "chrono-film-fog",
                file: fogFile,
                files: [fogFile],
                lockedTMDBMovieID: "8101",
                matchedTitle: fogFilmTitle,
                matchedYear: 2013,
                descriptor: .init(subtitle: fogFolder),
                unitFolderName: fogFolder
            ),
            TitleDetailMemberFilm(
                id: "chrono-film-web",
                file: webParts[0],
                files: webParts,
                matchedYear: 2021,
                descriptor: .init(subtitle: webSeriesFolder),
                unitFolderName: webSeriesFolder
            ),
            TitleDetailMemberFilm(
                id: "chrono-film-single",
                file: singleFilmFile,
                files: [singleFilmFile],
                lockedTMDBMovieID: "8102",
                matchedTitle: singleFilmTitle,
                matchedYear: 2015,
                descriptor: .init(subtitle: singleFilmTitle)
            ),
        ]

        let selectedGroup: TitleDetailSeason.ID
        switch variant {
        case .related, .relatedLoading, .relatedMany: selectedGroup = .related(key: "0")
        case .relatedUnmatched: selectedGroup = .relatedUnmatched(key: unmatchedFolder)
        case .filmUnits: selectedGroup = .films
        }

        let local = TitleDetailLocal(
            titleKey: title.key,
            displayTitle: seriesName,
            year: 2011,
            kind: .series,
            files: epFiles,
            preferredFileID: 923,
            films: films,
            initialFilmKey: variant == .filmUnits ? "chrono-film-web" : nil,
            relatedSeries: relatedGroups,
            fileExists: { _ in true }
        )

        let animationGenre = TMDBGenre(id: 16, name: SampleText.pick("动画", latin: "Animation"))  // l10n-ignore
        let sciFiGenre = TMDBGenre(id: 878, name: SampleText.pick("科幻", latin: "Sci-Fi"))  // l10n-ignore
        let thrillerGenre = TMDBGenre(id: 9648, name: SampleText.pick("悬疑", latin: "Mystery"))  // l10n-ignore
        let creator = TMDBPerson(id: 70, name: SampleText.pick("顾临海", latin: "Caleb Mercer"), profile: nil)  // l10n-ignore
        let related0Creator = TMDBPerson(id: 71, name: SampleText.pick("江观潮", latin: "Owen Halstead"), profile: nil)  // l10n-ignore

        var parentTMDB = TMDBTitleDetails()
        parentTMDB.title = seriesName
        parentTMDB.originalTitle = "Chrono Gate"
        parentTMDB.originalLanguage = "ja"
        parentTMDB.overview = SampleText.pick(
            "在临海旧城的一座气象观测塔里，几名修补旧式钟摆仪器的研究员意外记录到了一段来自潮汐之外的回波，整座港口的时间刻度由此开始偏移。",  // l10n-ignore
            latin: "Inside a coastal observatory tower, a team repairing pendulum instruments picks up an echo from beyond the tide, nudging the harbor's clocks out of sync."
        )
        parentTMDB.runtimeMinutes = 24
        parentTMDB.releaseDate = "2011-07-08"
        parentTMDB.genres = [animationGenre, sciFiGenre, thrillerGenre]
        parentTMDB.creators = [creator]
        parentTMDB.productionCountries = [TMDBProductionCountry(code: "JP", name: SampleText.pick("日本", latin: "Japan"))]  // l10n-ignore
        parentTMDB.seasons = (1...seasonCount).map { s in
            TMDBSeasonSummary(seasonNumber: s, name: nil, overview: nil, airDate: "\(2010 + s)-07-08", episodeCount: 12, poster: nil)
        }
        parentTMDB.cast = castNames.prefix(8).enumerated().map { idx, entry in
            TMDBCastMember(id: 200 + idx, name: entry.0, character: entry.1, profile: TMDBDetailImage(kind: .profile, path: "/chrono-person\(idx).jpg"))
        }

        let related0Poster = TMDBDetailImage(kind: .poster, path: "/chrono-rel0-poster.jpg")
        let related0Backdrop = TMDBDetailImage(kind: .backdrop, path: "/chrono-rel0-backdrop.jpg")
        var related0TMDB = TMDBTitleDetails()
        related0TMDB.title = related0Name
        related0TMDB.originalTitle = "Chrono Gate 0"
        related0TMDB.originalLanguage = "ja"
        related0TMDB.overview = SampleText.pick(
            "未能重启观测塔的那条冬日支线。离开钟表工坊的记录员在港口档案室里整理旧胶卷，直到一台能复原失落潮表的终端重新亮起。",  // l10n-ignore
            latin: "On the winter branch where the tower stayed dark, the archivist sorts old harbor reels until a tide-chart terminal powers back on."
        )
        related0TMDB.runtimeMinutes = 24
        related0TMDB.releaseDate = "2018-09-14"
        related0TMDB.genres = [animationGenre, sciFiGenre, thrillerGenre]
        related0TMDB.creators = [related0Creator]
        related0TMDB.productionCountries = [TMDBProductionCountry(code: "JP", name: SampleText.pick("日本", latin: "Japan"))]  // l10n-ignore
        related0TMDB.poster = related0Poster
        related0TMDB.backdrop = related0Backdrop
        related0TMDB.seasons = [
            TMDBSeasonSummary(seasonNumber: 1, name: nil, overview: nil, airDate: "2018-09-14", episodeCount: 24, poster: related0Poster),
        ]
        related0TMDB.cast = castNames.prefix(7).enumerated().map { idx, entry in
            TMDBCastMember(id: 300 + idx, name: entry.0, character: entry.1, profile: TMDBDetailImage(kind: .profile, path: "/chrono-person\(idx).jpg"))
        }

        let rel0EpNames = SampleText.pick([
            "零点的回响", "闭环曲线", "冬港潮汐表", "雾钟的刻度",  // l10n-ignore
            "灯塔盲区", "双轨校准", "雨夜电报", "旧胶卷目录",  // l10n-ignore
            "潮门重开", "静海余波",  // l10n-ignore
        ], latin: [
            "Echo at Zero", "Closed Loop Curve", "Winter Harbor Tide Chart", "Ticks of the Fog Bell",
            "Lighthouse Blind Spot", "Dual-Track Calibration", "Rainy Night Telegraph", "Old Reel Index",
            "Reopening the Tide Gate", "Afterglow on Still Water",
        ])
        let rel0EpOverviews = SampleText.pick([
            "海雾尚未散去的清晨，记录员在港口档案室翻出了一盘没有编号的磁带。",  // l10n-ignore
            "老式潮表终端首次通电，显示屏上跳出了三年前停运灯塔的读数。",  // l10n-ignore
            "冬夜的值班室里风声渐紧，一封没有署名的电报从旧线路传了进来。",  // l10n-ignore
            "搭档把两份互不相符的航海日志摆上桌面，要求重新核对去年的封港日期。",  // l10n-ignore
            "来自北岸气象站的访客送来一套备用齿轮，钟楼顶层的检修灯亮到天明。",  // l10n-ignore
            "大雪封路的前夜，港务局临时封锁了东码头，众人只得改道渡口会合。",  // l10n-ignore
            "无线电备用频道里反复传来同一段报时信号，每隔七分钟偏移半秒。",  // l10n-ignore
            "防波堤尽头的旧站台在涨潮前露出石阶，那里停着一班早已撤销的夜班电车。",  // l10n-ignore
            "档案室的铁柜逐层打开，里面封存着观测塔停摆前最后一轮完整的刻度记录。",  // l10n-ignore
            "赶在冬至大潮到来之前，几人决定重新校对港口的基准时钟。",  // l10n-ignore
        ], latin: [
            "On a foggy morning, the archivist pulls an unnumbered magnetic tape from the harbor vault.",
            "The old tide-chart terminal powers on and displays readings from a lighthouse shut down three years earlier.",
            "Wind rattles the winter watch room as an unsigned telegraph arrives over a retired line.",
            "A partner spreads two mismatched ship logs across the desk and asks to verify last year's harbor closure.",
            "A visitor from the north weather station brings spare brass gears, keeping the bell tower lit until dawn.",
            "On the eve of heavy snow, the port authority closes the east pier and the crew regroups by ferry.",
            "A spare radio channel repeats the same time-signal chime, drifting half a second every seven minutes.",
            "At low tide, stone steps emerge beside the breakwater where a discontinued night tram still rests.",
            "Steel cabinets in the archive unlock shelf by shelf, revealing the last full calibration logs before shutdown.",
            "Ahead of the solstice spring tide, the team sets out to recalibrate the harbor's reference clock.",
        ])
        let rel0Season1 = TMDBSeasonDetails(
            seasonNumber: 1,
            name: nil,
            overview: related0TMDB.overview,
            airDate: "2018-09-14",
            poster: related0Poster,
            episodes: (1...24).map { n in
                let idx = (n - 1) % rel0EpNames.count
                return TMDBEpisodeDetails(
                    number: n,
                    name: rel0EpNames[idx],
                    overview: rel0EpOverviews[idx],
                    airDate: String(format: "2018-09-%02d", min(28, 3 + n)),
                    runtimeMinutes: 24,
                    still: n == 3 ? nil : TMDBDetailImage(kind: .still, path: "/chrono-rel0-still\(n).jpg")
                )
            }
        )

        let fogPoster = TMDBDetailImage(kind: .poster, path: "/chrono-fog-poster.jpg")
        let fogBackdrop = TMDBDetailImage(kind: .backdrop, path: "/chrono-fog-backdrop.jpg")
        let singleFilmPoster = TMDBDetailImage(kind: .poster, path: "/chrono-single-poster.jpg")

        var fogDetails = TMDBTitleDetails()
        fogDetails.title = fogFilmTitle
        fogDetails.originalTitle = "Chrono Gate: Echo of Fog Harbor"
        fogDetails.overview = SampleText.pick(
            "港口的基准时钟恢复运转一年后，大雾笼罩的防波堤上再次传来了熟悉的报时声。为了追寻那道只在涨潮时出现的信号，众人重返旧灯塔。",  // l10n-ignore
            latin: "A year after the harbor clock steadies, a familiar chime drifts across the fog-bound breakwater, drawing the team back to the old lighthouse."
        )
        fogDetails.releaseDate = "2013-11-03"
        fogDetails.runtimeMinutes = 90
        fogDetails.genres = [animationGenre, sciFiGenre]
        fogDetails.directors = [creator]
        fogDetails.productionCountries = [TMDBProductionCountry(code: "JP", name: SampleText.pick("日本", latin: "Japan"))]  // l10n-ignore
        fogDetails.poster = fogPoster
        fogDetails.backdrop = fogBackdrop

        var singleDetails = TMDBTitleDetails()
        singleDetails.title = singleFilmTitle
        singleDetails.originalTitle = "Chrono Gate: Boundary Protocol"
        singleDetails.overview = SampleText.pick(
            "紧接主篇终章之后的剧场特别篇，记录了港口恢复通航之后几位守塔人各自的去向。",  // l10n-ignore
            latin: "A theatrical epilogue following each keeper after the harbor reopens."
        )
        singleDetails.releaseDate = "2015-05-19"
        singleDetails.runtimeMinutes = 96
        singleDetails.genres = [animationGenre, sciFiGenre]
        singleDetails.directors = [creator]
        singleDetails.poster = singleFilmPoster

        var fixture = TitleDetailFixture(local: local, enrichment: .ready(parentTMDB, freshness: .fresh))
        fixture.poster = FlayerRenderImages.poster(seed: 29, size: NSSize(width: 360, height: 540), playMark: false)
        fixture.backdrop = backdrop(seed: 14)
        fixture.tmdbBackdrop = backdrop(seed: 14)
        fixture.selectedSeason = selectedGroup
        if variant == .filmUnits {
            fixture.selectedFilmKey = "chrono-film-web"
        }
        fixture.movieCandidates = [
            TMDBMovieCandidate(id: "8101", title: fogFilmTitle, overview: fogDetails.overview, releaseDate: "2013-11-03", poster: fogPoster, backdrop: fogBackdrop),
            TMDBMovieCandidate(id: "8102", title: singleFilmTitle, overview: singleDetails.overview, releaseDate: "2015-05-19", poster: singleFilmPoster),
        ]
        fixture.filmDetails = ["8101": fogDetails, "8102": singleDetails]

        if variant == .relatedLoading {
            fixture.relatedEnrichments["0"] = .loading
        } else {
            fixture.relatedDetails["0"] = related0TMDB
            fixture.relatedEnrichments["0"] = .ready(related0TMDB, freshness: .fresh)
            fixture.relatedSeasonData["0"] = [1: rel0Season1]
            if let related0Poster {
                fixture.images[related0Poster] = FlayerRenderImages.poster(seed: 67, size: NSSize(width: 360, height: 540), playMark: false)
            }
            if let related0Backdrop {
                fixture.images[related0Backdrop] = backdrop(seed: 23)
            }
            for ep in rel0Season1.episodes {
                if let still = ep.still {
                    fixture.images[still] = FlayerRenderImages.poster(seed: ep.number * 7 + 31, size: NSSize(width: 320, height: 180), playMark: false)
                }
            }
        }

        if let fogPoster { fixture.images[fogPoster] = FlayerRenderImages.poster(seed: 53, size: NSSize(width: 360, height: 540), playMark: false) }
        if let fogBackdrop { fixture.images[fogBackdrop] = backdrop(seed: 19) }
        if let singleFilmPoster { fixture.images[singleFilmPoster] = FlayerRenderImages.poster(seed: 73, size: NSSize(width: 360, height: 540), playMark: false) }

        for (idx, member) in parentTMDB.cast.enumerated() {
            if let profile = member.profile {
                fixture.images[profile] = FlayerRenderImages.poster(seed: idx + 13, size: NSSize(width: 144, height: 144), playMark: false)
            }
        }
        for file in epFiles + related0Episodes + unmatchedEpisodes + webParts + [fogFile, singleFilmFile] {
            if let frame = file.frameThumbnailFile {
                fixture.frames[frame] = FlayerRenderImages.poster(seed: Int(file.id) % 50 + 17, size: NSSize(width: 320, height: 180), playMark: false)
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

    /// The shelf of the films and the related series alone: on the page it is below the first screen.
    private static func filmShelf() -> FlayerRenderSurface {
        .init(name: "detail-film-shelf", group: "home", size: CGSize(width: 900, height: 460)) { env in
            env.fixture.apply(.home)
            func file(_ id: Int64, resume: Double = 0) -> TitleDetailFile {
                TitleDetailFile(id: id, url: URL(fileURLWithPath: "/Fixture/\(id).mkv"), title: String(id), duration: 5400, resumePosition: resume,
                                lastPlayed: resume > 0 ? Date(timeIntervalSince1970: 1_790_000_000) : nil)
            }
            let parts = [file(1, resume: 1800), file(2), file(3)]
            let films = [
                TitleDetailMemberFilm(id: "one", file: parts[0], files: parts, matchedTitle: "星环战记", placementNote: .byLengthFilm(folderLabel: "S1", fileMinutes: 90, episodeMinutes: 24)),  // l10n-ignore
                TitleDetailMemberFilm(id: "two", file: file(4), matchedTitle: "晴空物语", placementNote: .manual),  // l10n-ignore
                TitleDetailMemberFilm(id: "three", file: file(5), matchedTitle: "雾港的回声"),  // l10n-ignore
            ]
            let related = TitleDetailRelatedSeries(key: "0", folderName: "0", compositeKey: "k0", compositeTitle: "时轨之门", tmdbSeriesID: "9102", matchedTitle: "时轨之门",  // l10n-ignore
                                                   folderURL: URL(fileURLWithPath: "/Fixture/0"), episodes: [file(6)])
            let local = TitleDetailLocal(titleKey: "k", displayTitle: "时轨之门", kind: .series, files: films.map(\.file), films: films, relatedSeries: [related])  // l10n-ignore
            guard let home = try? env.fixture.homeFixture() else { return FlayerRenderBuilt(view: NSView()) }
            home.reset()
            home.install(.many)
            FlayerRenderHome.prepare(home.session)
            guard let title = home.session.home.model.model.allTitles.first else { return FlayerRenderBuilt(view: NSView()) }
            let rows = TitleDetailFilms.rows(films: films, matches: [:], movieDetails: [:], selectedFilmKey: "two", missing: [2, 5])
            let shelf = TitleDetailRelatedShelf(films: films, rows: rows, related: [related], activeGroup: .films,
                                                model: TitleDetailModel(title: title, home: nil, fixture: TitleDetailFixture(local: local)), session: env.session,
                                                choose: { _, _ in }, play: { _, _ in }, reveal: { _ in }, revealFolder: { _ in })
                .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(FlayerPalette.Surface.background).flayerFamilyRoot(.room).flayerTextScaleRoot()
            var built = FlayerRenderBuilt(view: env.host(shelf))
            built.notes.append("Under each poster: what is left (or that the file is gone), then missing parts, then why the film is there.")
            return built
        }
    }

    static let detail: [FlayerRenderSurface] = [
        detailSurface("detail-film", .film, note: "A film matched on TMDB (fresh): twelve people in the cast, one file, the details panel."),
        detailSurface("detail-film-few-cast", .filmFewCast, note: "Three people in the cast (no fade, no chevrons); the second file is not on disk."),
        detailSurface("detail-film-long-overview", .filmLongOverview, note: "A 600-character overview, collapsed to three lines with the show-more button."),
        detailSurface("detail-film-overview-expanded", .filmOverviewExpanded, note: "The same overview expanded: the card grows and the buttons move down with it."),
        detailSurface("detail-series", .series, note: "Specials, two seasons, an inline decimal-special pointer row after episode 8, and an unnumbered file; S1E4 is partly watched and next up; S1E7-8 is one file; E6 has no still and no synopsis."),
        detailSurface("detail-series-films", .seriesFilms, size: CGSize(width: 1180, height: 980), note: "Series with Films selected: partly watched film selected in the header card, one row marked by length, and one unmatched film row marked manual."),
        filmShelf(),
        detailSurface("detail-series-season", .seriesSeason, note: "Series with Season 2 selected: the header card shows Season 2's poster, name, overview, and play button."),
        detailSurface("detail-series-specials-card", .seriesSpecialsCard, note: "Series with Specials selected: header card falls back to the series poster and overview with the fallback info chip; one OVA row carries the length note."),
        detailSurface("detail-series-films-unnumbered", .seriesFilmsUnnumbered, size: CGSize(width: 1180, height: 980), note: "Series with both Films and Unnumbered groups: Unnumbered selected with its fallback chip and a row carrying the manual placement note."),
        detailSurface("detail-narrow-640-series-films", .seriesFilms, size: CGSize(width: 640, height: 820), note: "Compact 640 pt window with Films selected: compact card, group picker, and compact 42x63 film rows."),
        detailSurface("detail-series-related", .seriesRelated, size: CGSize(width: 1180, height: 980), note: "Chrono Gate with related series Chrono Gate 0 selected: own poster, overview, eyebrow, Open Its Own Page button, E2 partly watched, E3 without still, segmented picker."),
        detailSurface("detail-series-related-loading", .seriesRelatedLoading, size: CGSize(width: 1180, height: 980), note: "Chrono Gate with related series Chrono Gate 0 while TMDB loads: overview and cast skeletons, placeholder poster, local names and frame stills."),
        detailSurface("detail-series-related-unmatched", .seriesRelatedUnmatched, note: "Chrono Gate with unmatched related folder group selected: parent poster, fallback info chip, inline Match action, local-fact episode rows."),
        detailSurface("detail-series-related-many", .seriesRelatedMany, size: CGSize(width: 1180, height: 980), note: "Chrono Gate with 3 seasons, 3 related series, unmatched group, and unnumbered files: group picker automatically switches to compact pop-up form."),
        detailSurface("detail-series-film-units", .seriesFilmUnits, size: CGSize(width: 1180, height: 980), note: "Chrono Gate Films group: matched folder film unit, selected 4-part unmatched film unit at part 2 40%, and single-file film."),
        detailSurface("detail-narrow-640-series-related", .seriesRelated, size: CGSize(width: 640, height: 820), note: "Compact 640 pt window with related series Chrono Gate 0 selected: compact card, Open Its Own Page action, segmented picker, compact episode rows with ellipsis menu."),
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
