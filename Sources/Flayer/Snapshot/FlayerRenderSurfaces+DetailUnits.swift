import AppKit
import SwiftUI

private typealias SampleText = FlayerRenderSampleText

// MARK: - Fixtures: a split-off season unit (0.7.0 UI spec 5)

extension FlayerRenderDetail {
    /// The invented franchise `晴空物语` (`Sky Tale`, 2009): season 1 on the predecessor's page, and the split-off season `晴空物语2` (2013,
    /// 13 episodes, its own poster) either as the related segment of that page (`unitPage` false) or as its own page (`K#sN`).
    static func splitUnits(_ title: HomeTitle, unitPage: Bool) -> TitleDetailFixture {
        let anchorName = SampleText.pick("晴空物语", latin: "Sky Tale")  // l10n-ignore
        let unitName = SampleText.pick("晴空物语2", latin: "Sky Tale 2")  // l10n-ignore
        let seasonFolder = SampleText.pick("第二季", latin: "Season 2")  // l10n-ignore
        let root = SampleText.pick("/Volumes/Shelf/动画/（2009）晴空物语", latin: "/Volumes/Shelf/Anime/(2009) Sky Tale")  // l10n-ignore
        let unitScope = SeriesUnitScope(anchorKey: title.key, season: 2)
        let tech = TitleDetailTechnicalFacts(container: "mkv", videoCodec: "HEVC", audioCodec: "FLAC",
                                             resolution: .init(width: 1920, height: 1080), audioTrackCount: 2, subtitleTrackCount: 2)

        func episode(_ id: Int64, folder: String, name: String, number: Int, resume: Double = 0, watched: Bool = false) -> TitleDetailFile {
            let fileName = "\(name) \(String(format: "%02d", number)).mkv"
            return TitleDetailFile(id: id, url: URL(fileURLWithPath: "\(root)/\(folder)/\(fileName)"), title: fileName, season: 1, episode: number,
                                   duration: 1440, resumePosition: resume, watched: watched,
                                   lastPlayed: (watched || resume > 0) ? Date(timeIntervalSince1970: 1_799_500_000 + Double(id)) : nil,
                                   technical: tech, frameThumbnailFile: URL(fileURLWithPath: "/private/fixture/sky-tale/frames/\(id).jpg"))
        }
        let anchorFiles = (1...6).map { episode(2000 + Int64($0), folder: SampleText.pick("第一季", latin: "Season 1"), name: anchorName, number: $0,  // l10n-ignore
                                                resume: $0 == 4 ? 600 : 0, watched: $0 <= 3) }
        let unitFiles = (1...13).map { episode(2100 + Int64($0), folder: seasonFolder, name: unitName, number: $0,
                                               resume: $0 == 3 ? 720 : 0, watched: $0 <= 2) }

        let animation = TMDBGenre(id: 16, name: SampleText.pick("动画", latin: "Animation"))  // l10n-ignore
        let fantasy = TMDBGenre(id: 10765, name: SampleText.pick("奇幻", latin: "Fantasy"))  // l10n-ignore
        let creator = TMDBPerson(id: 90, name: SampleText.pick("林初晴", latin: "Edith Rowan"), profile: nil)  // l10n-ignore
        let country = TMDBProductionCountry(code: "JP", name: SampleText.pick("日本", latin: "Japan"))  // l10n-ignore

        var anchorTMDB = TMDBTitleDetails()
        anchorTMDB.title = anchorName
        anchorTMDB.originalTitle = "Sky Tale"
        anchorTMDB.originalLanguage = "ja"
        anchorTMDB.overview = SampleText.pick("云层之上的小镇里，少女在邮局的阁楼发现了一批寄不出去的信。每一封都写着同一个收信地址：一座只在晴天出现的浮岛。",  // l10n-ignore
                                              latin: "In a town above the clouds, a girl finds a stack of undeliverable letters in the post office attic, every one addressed to a floating island that only appears in clear skies.")
        anchorTMDB.runtimeMinutes = 24
        anchorTMDB.releaseDate = "2009-04-05"
        anchorTMDB.genres = [animation, fantasy]
        anchorTMDB.creators = [creator]
        anchorTMDB.productionCountries = [country]
        anchorTMDB.seasons = [TMDBSeasonSummary(seasonNumber: 1, name: nil, overview: nil, airDate: "2009-04-05", episodeCount: 26, poster: nil)]
        anchorTMDB.cast = castNames.prefix(8).enumerated().map { index, entry in
            TMDBCastMember(id: 400 + index, name: entry.0, character: entry.1, profile: TMDBDetailImage(kind: .profile, path: "/sky-person\(index).jpg"))
        }

        let unitPoster = TMDBDetailImage(kind: .poster, path: "/sky-tale-2-poster.jpg")
        let unitBackdrop = TMDBDetailImage(kind: .backdrop, path: "/sky-tale-2-backdrop.jpg")
        var unitTMDB = TMDBTitleDetails()
        unitTMDB.title = unitName
        unitTMDB.originalTitle = "Sky Tale 2"
        unitTMDB.originalLanguage = "ja"
        unitTMDB.overview = SampleText.pick("浮岛降落之后的第四年，邮局迎来了第一位从岛上寄信的人。少女循着邮戳出发，却发现信里写的日期还没有到来。",  // l10n-ignore
                                            latin: "Four years after the island landed, the post office receives its first letter posted from the island. The girl follows the postmark and finds that its date has not yet arrived.")
        unitTMDB.runtimeMinutes = 24
        unitTMDB.releaseDate = "2013-10-06"
        unitTMDB.genres = [animation, fantasy]
        unitTMDB.creators = [creator]
        unitTMDB.productionCountries = [country]
        unitTMDB.poster = unitPoster
        unitTMDB.backdrop = unitBackdrop
        unitTMDB.seasons = [TMDBSeasonSummary(seasonNumber: 1, name: nil, overview: nil, airDate: "2013-10-06", episodeCount: 13, poster: unitPoster)]
        unitTMDB.cast = castNames.prefix(7).enumerated().map { index, entry in
            TMDBCastMember(id: 500 + index, name: entry.0, character: entry.1, profile: TMDBDetailImage(kind: .profile, path: "/sky-person\(index).jpg"))
        }

        // l10n-ignore
        let names = SampleText.pick(["未寄出的信", "邮戳的方向", "阁楼的灯", "云上的车站", "晴天限定", "第四年的雨", "岛上的邮筒",
                                     "迟到的日期", "纸飞机", "回信", "风向标", "停靠", "晴空"],  // l10n-ignore
                                    latin: ["The Unsent Letters", "Direction of the Postmark", "Attic Light", "Station in the Clouds", "Clear Skies Only",
                                            "Rain of the Fourth Year", "Mailbox on the Island", "The Late Date", "Paper Planes", "Reply", "Weather Vane",
                                            "Mooring", "Clear Sky"])
        let unitSeason = TMDBSeasonDetails(
            seasonNumber: 1, name: nil, overview: unitTMDB.overview, airDate: "2013-10-06", poster: unitPoster,
            episodes: (1...13).map { number in
                TMDBEpisodeDetails(number: number, name: names[number - 1], overview: nil,
                                   airDate: String(format: "2013-10-%02d", min(28, 6 + number)), runtimeMinutes: 24,
                                   still: number == 5 ? nil : TMDBDetailImage(kind: .still, path: "/sky-unit-still\(number).jpg"))
            })

        let local: TitleDetailLocal
        var selected: TitleDetailSeason.ID?
        if unitPage {
            local = TitleDetailLocal(titleKey: unitScope?.unitKey ?? title.key + "#s2", displayTitle: unitName, year: 2013, kind: .series, files: unitFiles,
                                     preferredFileID: 2103, isUserLocked: true, splitUnitScope: unitScope, fileExists: { _ in true })
            selected = .numbered(1)
        } else {
            let group = TitleDetailRelatedSeries(
                key: "unit-s2", folderName: seasonFolder, compositeKey: unitScope?.unitKey ?? title.key + "#s2", compositeTitle: unitName,
                tmdbSeriesID: "200", matchedTitle: unitName, matchedYear: 2013, isUserLocked: true,
                folderURL: URL(fileURLWithPath: "\(root)/\(seasonFolder)"), episodes: unitFiles, splitUnitScope: unitScope)
            local = TitleDetailLocal(titleKey: title.key, displayTitle: anchorName, year: 2009, kind: .series, files: anchorFiles, preferredFileID: 2004,
                                     relatedSeries: [group], fileExists: { _ in true })
            selected = group.seasonID
        }

        var fixture = TitleDetailFixture(local: local, enrichment: .ready(unitPage ? unitTMDB : anchorTMDB, freshness: .fresh))
        fixture.selectedSeason = selected
        fixture.poster = FlayerRenderImages.poster(seed: unitPage ? 83 : 79, size: NSSize(width: 360, height: 540), playMark: false)
        fixture.backdrop = backdrop(seed: unitPage ? 31 : 27)
        fixture.tmdbBackdrop = fixture.backdrop
        if unitPage {
            fixture.seasons[1] = unitSeason
        } else {
            fixture.seasons[1] = TMDBSeasonDetails(seasonNumber: 1, name: nil, overview: nil, airDate: "2009-04-05", poster: nil, episodes: [])
            fixture.relatedDetails["unit-s2"] = unitTMDB
            fixture.relatedEnrichments["unit-s2"] = .ready(unitTMDB, freshness: .fresh)
            fixture.relatedSeasonData["unit-s2"] = [1: unitSeason]
        }
        if let unitPoster { fixture.images[unitPoster] = FlayerRenderImages.poster(seed: 83, size: NSSize(width: 360, height: 540), playMark: false) }
        if let unitBackdrop { fixture.images[unitBackdrop] = backdrop(seed: 31) }
        for episode in unitSeason.episodes {
            if let still = episode.still { fixture.images[still] = FlayerRenderImages.poster(seed: episode.number * 5 + 41, size: NSSize(width: 320, height: 180), playMark: false) }
        }
        for (index, member) in (unitPage ? unitTMDB : anchorTMDB).cast.enumerated() {
            if let profile = member.profile { fixture.images[profile] = FlayerRenderImages.poster(seed: index + 61, size: NSSize(width: 144, height: 144), playMark: false) }
        }
        for file in anchorFiles + unitFiles {
            if let frame = file.frameThumbnailFile {
                fixture.frames[frame] = FlayerRenderImages.poster(seed: Int(file.id) % 45 + 11, size: NSSize(width: 320, height: 180), playMark: false)
            }
        }
        return fixture
    }
}

// MARK: - Surfaces

extension FlayerRenderSurfaces {
    /// The film page with the poster's play circle or focus ring forced. `darkPoster` swaps the cream poster for a dark one, so the circle
    /// is seen on both kinds; `size` is the compact window of `detail-narrow-640`.
    private static func posterStage(_ name: String, state: FlayerSnapshotContext.DetailPosterState, darkPoster: Bool = false, size: CGSize? = nil,
                                    note: String) -> FlayerRenderSurface {
        let build: (FlayerRenderEnv) -> FlayerRenderBuilt = { env in
            var built = homeStage(env, .many,
                                  detail: DetailRequest(pick: FlayerRenderDetail.pick(.film), make: {
                                      var fixture = FlayerRenderDetail.fixture(.film, title: $0)
                                      if darkPoster { fixture.poster = FlayerRenderImages.poster(seed: 19, size: NSSize(width: 360, height: 540), playMark: false) }
                                      return fixture
                                  }),
                                  detailPoster: state)
            built.notes.append(note)
            return built
        }
        if let size { return FlayerRenderSurface(name: name, group: "home", size: size, build: build) }
        return FlayerRenderSurface(name: name, group: "home", usesWindowSize: true, build: build)
    }

    private static func unitStage(_ name: String, _ scene: FlayerRenderDetail.Scene, size: CGSize? = nil, note: String) -> FlayerRenderSurface {
        let build: (FlayerRenderEnv) -> FlayerRenderBuilt = { env in
            var built = homeStage(env, .many, detail: DetailRequest(pick: FlayerRenderDetail.pick(scene), make: { FlayerRenderDetail.fixture(scene, title: $0) }))
            built.notes.append(note)
            return built
        }
        if let size { return FlayerRenderSurface(name: name, group: "home", size: size, build: build) }
        return FlayerRenderSurface(name: name, group: "home", usesWindowSize: true, build: build)
    }

    /// The season-scoped match dialog: the scope line, the anchor's own entry with its badge, three more candidates.
    @MainActor private static func seasonMatchModel(phase: HomeMatchModel.Phase = .results) -> HomeMatchModel {
        let anchorName = SampleText.pick("晴空物语", latin: "Sky Tale")  // l10n-ignore
        let unitName = SampleText.pick("晴空物语2", latin: "Sky Tale 2")  // l10n-ignore
        let rows: [(String, Int, ArtworkService)] = [(unitName, 2013, .tmdb), (anchorName, 2009, .tmdb),
                                                     (SampleText.pick("晴空物语：浮岛篇", latin: "Sky Tale: Island Arc"), 2015, .bangumi),  // l10n-ignore
                                                     (SampleText.pick("晴空物语 外传", latin: "Sky Tale Side Story"), 2012, .tvmaze)]  // l10n-ignore
        let candidates = rows.enumerated().compactMap { index, row -> ArtworkSearchCandidate? in
            URL(string: "https://example.invalid/poster/sky-\(index)").map {
                ArtworkSearchCandidate(service: row.2, providerID: "sky-\(index)", title: row.0, year: row.1, kind: .series, posterURL: $0)
            }
        }
        var images: [String: NSImage] = [:]
        for candidate in candidates {
            if let image = GeneratedPosterRenderer.render(GeneratedPosterContent(title: candidate.title), width: 120) {
                images[candidate.id] = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
            }
        }
        let folder = SampleText.pick("第二季", latin: "Season 2")  // l10n-ignore
        let scope = HomeMatchScope(folderName: folder, fileCount: 13, season: 2, anchor: candidates[1])
        let backend = HomeMatchModel.Backend(search: { _, _, _ in ArtworkCandidateSearch(state: .searched, candidates: [], failedServices: []) },
                                             poster: { _ in nil }, choose: { _ in .success(()) }, turnOnMatching: {})
        return HomeMatchModel(title: unitName, year: nil, kind: .series, phase: phase, candidates: phase == .results ? candidates : [], images: images, scope: scope, backend: backend)
    }

    static let detailUnits: [FlayerRenderSurface] = [
        posterStage("detail-poster-hover", state: .hover, note: "The detail poster under the pointer (forced): the 32 pt play circle sits 7 pt in from the poster's bottom-leading corner, as on a wall tile."),
        posterStage("detail-poster-focus", state: .focus, note: "The detail poster with keyboard focus (forced): the focus ring around the poster and the play circle."),
        posterStage("detail-poster-hover-dark-poster", state: .hover, darkPoster: true,
                    note: "The same hover state on a dark poster: the play circle is seen on both kinds of poster."),
        posterStage("detail-poster-hover-compact", state: .hover, size: CGSize(width: 640, height: 400),
                    note: "The hover state on the compact poster (112 pt) of the 640 pt window."),
        posterStage("detail-poster-focus-compact", state: .focus, size: CGSize(width: 640, height: 400),
                    note: "The focus ring on the compact poster: it sits outside the poster and nothing clips it."),
        .init(name: "detail-poster-menus", group: "home", size: CGSize(width: 1180, height: 900)) { env in
            var built = FlayerRenderBuilt(view: env.host(DetailPosterMenuGallery().flayerTextScaleRoot()))
            built.notes.append("The poster menu cannot be opened offscreen: this lists what it holds for every kind of page (the real menu is an NSMenu). Items that do not apply are left out; a dimmed item is disabled because the play-history record is off.")
            return built
        },
        unitStage("detail-series-split-related", .splitRelated, size: CGSize(width: 1180, height: 980),
                  note: "The predecessor's page with the split-off unit selected: the picker offers season 1 and the unit, the header shows the unit's own poster, the related-series eyebrow with year and count, and the open-own-page link."),
        unitStage("detail-split-unit-page", .splitUnitPage,
                  note: "The split-off unit's own page: an ordinary series page of that entry, one group and no picker."),
        .init(name: "dialog-match-season", group: "dialog") { env in
            dialog(env, width: HomeMatchDialog.width) { HomeMatchDialog(model: seasonMatchModel(), autoSearch: false) { _ in } }
        },
        .init(name: "dialog-match-season-matching-off", group: "dialog") { env in
            var built = dialog(env, width: HomeMatchDialog.width) { HomeMatchDialog(model: seasonMatchModel(phase: .matchingOff), autoSearch: false) { _ in } }
            built.notes.append("Online matching is off: the anchor's own entry stays a row above the notice, and the notice keeps its button.")
            return built
        },
        .init(name: "dialog-match-season-de", group: "dialog", language: .de) { env in
            dialog(env, width: HomeMatchDialog.width) { HomeMatchDialog(model: seasonMatchModel(), autoSearch: false) { _ in } }
        },
    ]
}

// MARK: - Poster menu gallery

/// What the poster menu holds for every kind of page, drawn as lists in the surface style (a stand-in for the NSMenu, like `home-tile-menu`).
private struct DetailPosterMenuGallery: View {
    private struct Case {
        let name: String
        let facts: TitleDetailPosterMenu.Facts
    }

    private static var resume: String { TitleDetailText.resume }

    private static var cases: [Case] { [
        Case(name: "Series, own season", facts: .init(page: .series(.plain), primaryTitle: resume, offersFromStart: true)),
        Case(name: "Series, folder season 2", facts: .init(page: .series(.folderSeason), primaryTitle: resume, offersFromStart: true)),
        Case(name: "Series, folder season 2, locked", facts: .init(page: .series(.folderSeason), primaryTitle: resume, offersFromStart: true, unitLocked: true)),
        Case(name: "Series, split unit selected, locked", facts: .init(page: .series(.splitUnit), primaryTitle: FL("播放"), tileLocked: true, unitLocked: true)),
        Case(name: "Series, unmatched related group", facts: .init(page: .series(.unmatchedRelated), primaryTitle: FL("播放"))),
        Case(name: "Series, film unit selected", facts: .init(page: .series(.memberFilm), primaryTitle: resume, offersFromStart: true)),
        Case(name: "A split unit's own page", facts: .init(page: .splitUnitPage, primaryTitle: resume, offersFromStart: true, tileLocked: true)),
        Case(name: "Film, can join a series", facts: .init(page: .film, primaryTitle: resume, offersFromStart: true, canAddToSeries: true)),
        Case(name: "Film, hand-matched, history off", facts: .init(page: .film, primaryTitle: FL("播放"), tileLocked: true, historyOn: false, canAddToSeries: true)),
        Case(name: "Bare file", facts: .init(page: .bareFile, primaryTitle: FL("播放"))),
        Case(name: "Web video", facts: .init(page: .webVideo, primaryTitle: FL("播放"))),
        Case(name: "Drive detail", facts: .init(page: .drive, primaryTitle: resume, offersFromStart: true)),
    ] }

    private static func menuWidth() -> CGFloat {
        let font = FlayerFit.nsFont(.rowLabel)
        let widest = cases.flatMap { TitleDetailPosterMenu.groups($0.facts).flatMap { $0 } }.map { FlayerFit.textWidth($0.title, font: font) }.max() ?? 0
        return max(150, ceil(widest) + FlayerSpace.control * 2 + FlayerSpace.xs * 2 + 2)
    }

    var body: some View {
        let width = Self.menuWidth()
        FlayerFlowLayout(spacing: FlayerSpace.xl) {
            ForEach(Self.cases, id: \.name) { item in
                VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                    Text(item.name).flayerFont(.eyebrow).foregroundStyle(FlayerPalette.textTertiary).fixedSize(horizontal: false, vertical: true)
                    VStack(alignment: .leading, spacing: 0) {
                        let groups = TitleDetailPosterMenu.groups(item.facts)
                        ForEach(Array(groups.enumerated()), id: \.offset) { index, group in
                            if index > 0 { Rectangle().fill(FlayerPalette.hairline).frame(height: 1).padding(.vertical, FlayerSpace.xs) }
                            ForEach(Array(group.enumerated()), id: \.offset) { _, entry in
                                Text(entry.title).flayerFont(.rowLabel)
                                    .foregroundStyle(entry.isEnabled ? FlayerPalette.textPrimary : FlayerPalette.textTertiary)
                                    .padding(.horizontal, FlayerSpace.control).frame(height: FlayerMetrics.sidebarRowHeight - FlayerSpace.sm, alignment: .leading)
                            }
                        }
                    }
                    .padding(FlayerSpace.xs)
                    .frame(width: width, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous).fill(FlayerPalette.raised))
                    .overlay(RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous).strokeBorder(FlayerPalette.hairline))
                    .flayerShadow(.popover)
                }
                .frame(width: width, alignment: .topLeading)
            }
        }
        .padding(FlayerSpace.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(FlayerPalette.Surface.background)
    }
}
