import AppKit
import SwiftUI

/// Sheet listing TMDB Season 0 specials so the user can hand-match a row in `特别篇` (Decision 13; UI spec).
struct SpecialEpisodeMatchDialog: View {
    @ObservedObject var model: TitleDetailModel
    let fileTitle: String
    let currentEpisodeNumber: Int?
    let finish: (Int?) -> Void

    @StateObject private var query = FlayerLocal("")
    @StateObject private var hovered = FlayerLocal<Int?>(nil)

    static let width = FlayerMetrics.matchDialogWidth

    static func present(
        model: TitleDetailModel,
        fileTitle: String,
        currentEpisodeNumber: Int?,
        window: NSWindow?
    ) async -> Int? {
        model.ensureSeason0Loaded()
        return await FlayerDialog.run(window: window, width: width) { finish in
            SpecialEpisodeMatchDialog(
                model: model,
                fileTitle: fileTitle,
                currentEpisodeNumber: currentEpisodeNumber,
                finish: finish
            )
        }
    }

    private var episodes: [TMDBEpisodeDetails] {
        let all = model.seasonData[0]?.episodes ?? []
        let trimmed = query.value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return all }
        return all.filter { ep in
            if String(ep.number).contains(trimmed) { return true }
            if let name = ep.name, name.lowercased().contains(trimmed) { return true }
            if let overview = ep.overview, overview.lowercased().contains(trimmed) { return true }
            return false
        }
    }

    private var isLoading: Bool {
        model.seasonData[0] == nil && !model.completedSeasonLoads.contains(0)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.lg) {
            VStack(alignment: .leading, spacing: FlayerSpace.xs) {
                Text(FL("匹配特别篇")).flayerFont(.sectionTitle).foregroundStyle(FlayerPalette.textPrimary)
                Text(fileTitle).flayerFont(.surfaceBody).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1).truncationMode(.middle)
            }
            FlayerField(
                placeholder: FL("搜索特别篇"),
                text: Binding(get: { query.value }, set: { query.value = $0 }),
                style: .field,
                symbol: "magnifyingglass",
                autofocus: true,
                minHeight: FlayerMetrics.homeSearchHeight + FlayerSpace.xs
            ) {}
            listBody
                .frame(height: FlayerMetrics.matchListHeight)
                .background(RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous).fill(FlayerPalette.quietFill))
                .clipShape(RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous))
            HStack {
                Spacer(minLength: 0)
                FlayerPillButton(title: FL("取消"), style: .secondary, isCancel: true) { finish(nil) }
            }
        }
        .padding(FlayerSpace.xl)
    }

    @ViewBuilder private var listBody: some View {
        if isLoading {
            VStack(spacing: FlayerSpace.md) {
                ProgressView().controlSize(.small)
                Text(TitleDetailText.loading).flayerFont(.surfaceBody).foregroundStyle(FlayerPalette.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if episodes.isEmpty {
            FlayerEmptyState(
                symbol: "sparkles.tv",
                title: FL("没有可匹配的特别篇"),
                message: FL("这部剧集的 TMDB 资料里暂时没有特别篇列表。")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            FlayerScrollView(.vertical, showsIndicators: true) {
                VStack(spacing: FlayerSpace.xxs) {
                    ForEach(episodes, id: \.number) { ep in
                        episodeRow(ep)
                    }
                }
                .padding(FlayerSpace.sm)
            }
        }
    }

    private func episodeRow(_ ep: TMDBEpisodeDetails) -> some View {
        let shape = RoundedRectangle(cornerRadius: FlayerRadius.sm, style: .continuous)
        let isCurrent = currentEpisodeNumber == ep.number
        let name = ep.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let titleText = name.isEmpty ? TitleDetailText.episode(ep.number) : "\(TitleDetailText.episode(ep.number)) · \(name)"
        let meta = [
            ep.runtimeMinutes.flatMap(TitleDetailFormat.duration(minutes:)),
            TitleDetailFormat.date(ep.airDate)
        ].compactMap { $0 }.joined(separator: " · ")

        return Button { finish(ep.number) } label: {
            HStack(spacing: FlayerSpace.md) {
                VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                    Text(titleText).flayerFont(.cardTitle).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1).truncationMode(.tail)
                    if !meta.isEmpty {
                        Text(meta).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1)
                    }
                }
                Spacer(minLength: FlayerSpace.sm)
                if isCurrent {
                    Image(systemName: "checkmark").font(.flayerGlyph(12, weight: .semibold)).foregroundStyle(FlayerPalette.accent)
                }
            }
            .padding(.horizontal, FlayerSpace.control)
            .padding(.vertical, FlayerSpace.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(hovered.value == ep.number || isCurrent ? AnyShapeStyle(FlayerPalette.selectedFill) : AnyShapeStyle(Color.clear)))
            .contentShape(shape)
        }
        .buttonStyle(FlayerPressStyle(focusShape: .rounded(FlayerRadius.sm))).focusEffectDisabled()
        .onHover { inside in
            if inside { hovered.value = ep.number } else if hovered.value == ep.number { hovered.value = nil }
        }
        .accessibilityLabel(titleText)
        .accessibilityValue(meta)
    }
}

/// Sheet presenting a searchable list of Home series so a standalone film can join one as a theatrical film
/// (`加入剧集…`, Decisions 8 & 13).
struct HomeSeriesPickerDialog: View {
    let home: FlayerHomeService
    let film: HomeTitle
    let seriesList: [HomeTitle]
    let finish: (String?) -> Void

    @StateObject private var query = FlayerLocal("")
    @StateObject private var hovered = FlayerLocal<String?>(nil)
    @StateObject private var errorText = FlayerLocal<String?>(nil)

    static let width = FlayerMetrics.matchDialogWidth

    /// Presents the dialog, writes `media_placement(role: .film, seriesKey:)` for every file of `film`,
    /// refreshes Home, and returns the chosen series key (or nil if cancelled).
    static func present(home: FlayerHomeService, film: HomeTitle, window: NSWindow?) async -> String? {
        let series = home.model.model.allTitles
            .filter { $0.kind == .series }
            .sorted { $0.lastPlayed > $1.lastPlayed }
        return await FlayerDialog.run(window: window, width: width) { finish in
            HomeSeriesPickerDialog(home: home, film: film, seriesList: series, finish: finish)
        }
    }

    private var filtered: [HomeTitle] {
        let trimmed = query.value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return seriesList }
        return seriesList.filter { $0.displayTitle.lowercased().contains(trimmed) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.lg) {
            VStack(alignment: .leading, spacing: FlayerSpace.xs) {
                Text(FL("加入剧集")).flayerFont(.sectionTitle).foregroundStyle(FlayerPalette.textPrimary)
                Text(FL("选择要将「\(verbatim: film.displayTitle)」归入的剧集。")).flayerFont(.surfaceBody).foregroundStyle(FlayerPalette.textSecondary)
                    .lineLimit(2)
            }
            FlayerField(
                placeholder: FL("搜索剧集"),
                text: Binding(get: { query.value }, set: { query.value = $0 }),
                style: .field,
                symbol: "magnifyingglass",
                autofocus: true,
                minHeight: FlayerMetrics.homeSearchHeight + FlayerSpace.xs
            ) {}
            listBody
                .frame(height: FlayerMetrics.matchListHeight)
                .background(RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous).fill(FlayerPalette.quietFill))
                .clipShape(RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous))
            HStack(spacing: FlayerSpace.md) {
                if let text = errorText.value {
                    FlayerFormMessage(text: text)
                }
                Spacer(minLength: 0)
                FlayerPillButton(title: FL("取消"), style: .secondary, isCancel: true) { finish(nil) }
            }
        }
        .padding(FlayerSpace.xl)
    }

    @ViewBuilder private var listBody: some View {
        if filtered.isEmpty {
            FlayerEmptyState(
                symbol: "tv",
                title: FL("没有找到剧集"),
                message: FL("换个关键词试试。")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            FlayerScrollView(.vertical, showsIndicators: true) {
                VStack(spacing: FlayerSpace.xxs) {
                    ForEach(filtered) { series in
                        seriesRow(series)
                    }
                }
                .padding(FlayerSpace.sm)
            }
        }
    }

    private func seriesRow(_ series: HomeTitle) -> some View {
        let shape = RoundedRectangle(cornerRadius: FlayerRadius.sm, style: .continuous)
        let meta = [series.year.map(String.init), TitleDetailFormat.count(series.items.count)].compactMap { $0 }.joined(separator: " · ")
        return Button {
            select(series)
        } label: {
            HomeArtLoader(title: series, home: home) { art in
                HStack(spacing: FlayerSpace.md) {
                    let thumbShape = RoundedRectangle(cornerRadius: FlayerRadius.xs, style: .continuous)
                    Rectangle().fill(FlayerPalette.fillHover)
                        .overlay {
                            if let image = art.image {
                                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                            }
                        }
                        .frame(width: FlayerMetrics.matchRowPoster, height: FlayerMetrics.matchRowPoster / FlayerMetrics.posterAspect)
                        .clipShape(thumbShape)
                        .overlay(thumbShape.strokeBorder(FlayerPalette.hairline, lineWidth: FlayerMetrics.outlineWidth))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                        Text(series.displayTitle).flayerFont(.cardTitle).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1).truncationMode(.tail)
                        if !meta.isEmpty {
                            Text(meta).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: FlayerSpace.md)
                }
                .padding(.horizontal, FlayerSpace.control)
                .frame(maxWidth: .infinity, minHeight: FlayerMetrics.matchRowHeight, alignment: .leading)
                .background(shape.fill(hovered.value == series.key ? AnyShapeStyle(FlayerPalette.selectedFill) : AnyShapeStyle(Color.clear)))
                .contentShape(shape)
            }
        }
        .buttonStyle(FlayerPressStyle(focusShape: .rounded(FlayerRadius.sm))).focusEffectDisabled()
        .onHover { inside in
            if inside { hovered.value = series.key } else if hovered.value == series.key { hovered.value = nil }
        }
        .accessibilityLabel(series.displayTitle)
        .accessibilityValue(meta)
    }

    private func select(_ series: HomeTitle) {
        guard let store = home.library.artworkStore else {
            finish(nil)
            return
        }
        let persist = home.preferences.value.persistHistory
        let paths = film.items.compactMap { MediaLibrary.placementPath(for: $0.url, drives: home.drives) }
        guard !paths.isEmpty else {
            finish(nil)
            return
        }
        do {
            try store.setPlacements(
                paths: paths,
                role: .film,
                seriesKey: series.key,
                tmdbRef: nil,
                preserveExistingTMDBRef: true,
                persistHistory: persist
            )
            home.model.refresh()
            finish(series.key)
        } catch ArtworkStoreError.historyOff {
            errorText.value = FL("记录播放历史已关闭")
        } catch {
            errorText.value = FL("无法保存归类")
        }
    }
}
