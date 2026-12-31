import SwiftUI

/// Counts how often the detail was opened. A layer that is fading out is still the same view to SwiftUI: opened again before it has gone,
/// it would name no film for the ground and stand where it was left. With the number as its identity each opening is a layer of its own.
@MainActor private final class VodDetailOpenings {
    private var number = 0
    private var isOpen = false

    func number(isOpen now: Bool) -> Int {
        if now, !isOpen { number += 1 }
        isOpen = now
        return number
    }
}

/// The 影视 section as the home column hosts it: the page, and the detail layer over it while a title is open. It says what the
/// window's top row carries (`roomBar`), the page's search field among it; the page names the film on the ground.
struct VodSectionView: View {
    let session: FlayerSession
    let layout: HomeLayout.Frame
    let page: HomePage
    let selectPage: (HomePage) -> Void

    @StateObject private var search = FlayerLocal(VodSearchModel())
    /// How clear the ground is behind the detail layer. The page under it asks for the same, so that the two never contradict each other.
    @StateObject private var detailFocus = FlayerLocal(RoomFocus.clear)
    @StateObject private var openings = FlayerLocal(VodDetailOpenings())
    @StateObject private var isManaging = FlayerLocal(false)
    @StateObject private var scrolled = FlayerLocal(false)
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerSnapshot) private var snapshot

    private var isFixture: Bool { session.snapshotVodPage != nil }
    private var isDetailFixture: Bool { session.snapshotVodDetail != nil }

    var body: some View {
        // A fixture stands in for the store: it is never created for a snapshot.
        let showingDetail = isDetailFixture || (!isFixture && session.vod.selectedTitle != nil)
        let opening = openings.value.number(isOpen: showingDetail)
        let moved = scrolled.value || snapshot?.homeScrolled == true
        let buttons = AnyView(VodTopButtons(session: session, actions: pageActions)), field = AnyView(VodSearchField(model: search.value))
        ZStack(alignment: .top) {
            Group {
                // A detail fixture stands in for the store as well: the page behind it is not built, so nothing creates one.
                if !isDetailFixture { VodPageView(session: session, actions: pageActions, search: search.value) } else { Color.clear }
            }
            .environment(\.vodDetailFocus, showingDetail ? detailFocus.value : nil)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .roomBar(RoomBarItems(page: page, searchWidth: RoomMetrics.searchWidthCinema, scrolled: moved, trailing: buttons, field: field), covered: showingDetail) {
                HomeTopRow(compact: layout.compactTopRow, scrolled: moved, page: page, selectPage: selectPage,
                           openSearch: { session.ui.overlay = .mediaSearch }, openPalette: { session.ui.overlay = .palette },
                           openAction: { $0.run(session: session) }, searchWidth: RoomMetrics.searchWidthCinema, trailing: buttons, field: field)
            }
            .opacity(showingDetail ? 0 : 1)
            // It sinks first, and comes back once the detail has sunk.
            .animation(FlayerMotion.adaptive(showingDetail ? FlayerMotion.pageOut : FlayerMotion.page, reduceMotion: reduceMotion), value: showingDetail)
            .allowsHitTesting(!showingDetail)
            .disabled(showingDetail)
            .accessibilityHidden(showingDetail)

            if showingDetail {
                // The detail layer says what the row holds meanwhile (the way back, and once it has scrolled the title and a play button).
                VodDetailLayer(session: session, layout: layout, page: page, selectPage: selectPage,
                               manageSources: { manageSources() }, focus: detailFocus)
                    .id(opening)
                    .transition(FlayerMotion.transition(.page, reduceMotion: reduceMotion))
            }
        }
        .animation(FlayerMotion.adaptive(FlayerMotion.page, reduceMotion: reduceMotion), value: showingDetail)
        .onChange(of: showingDetail) { detailFocus.value = .clear }
    }

    /// Opens the source manager over the window; one at a time.
    private func manageSources(focusAddress: Bool = false, page: VodSourceSubpage? = nil) {
        guard !isManaging.value else { return }
        isManaging.value = true
        Task { @MainActor in
            defer { isManaging.value = false }
            await VodSourceManagerSheet.open(session: session, focusAddress: focusAddress, initialPage: page, window: session.window)
        }
    }

    private var pageActions: VodPageActions {
        var actions = VodPageActions()
        actions.selectMode = { requested in
            let preferences = (session.attachedPreferences ?? .shared).value
            let available = VodPageRules.modes(VodPageAvailability(preferences))
            session.ui.vodPageMode = VodPageRules.effectiveMode(stored: requested, available: available)
        }
        actions.wallOpened = { session.closeVodWall = $0 }
        actions.open = { VodDetailEntry.open($0, in: session) }
        actions.importSources = {
            guard (session.attachedPreferences ?? .shared).value.allowsVod(.sourceImport) else { return }
            manageSources(page: .importConfig)
        }
        actions.upcoming = { prefill in
            Task { @MainActor in
                guard (session.attachedPreferences ?? .shared).value.allowsVod(.upcomingSubscriptions) else { return }
                _ = await VodUpcomingDialog.present(session: session, title: prefill)
            }
        }
        actions.cinemaMenu = { title in
            AnyView(CinemaMenuItems.button(.vod(title, offer: nil), session: session))
        }
        actions.manageSources = { manageSources(focusAddress: $0) }
        actions.scrolled = { if scrolled.value != $0 { scrolled.value = $0 } }
        return actions
    }
}

// MARK: - The page's own buttons in the top row

/// 源 and 更多. They read the switches themselves, so that the row need not be told when one changes.
struct VodTopButtons: View {
    let session: FlayerSession
    let actions: VodPageActions

    private var availability: VodPageAvailability {
        session.snapshotVodPage?.data.availability ?? VodPageAvailability((session.attachedPreferences ?? .shared).value)
    }

    struct Item: Identifiable {
        let id: String
        let run: () -> Void
    }

    static func menu(_ availability: VodPageAvailability, actions: VodPageActions) -> [Item] {
        (availability.follow && availability.upcoming ? [Item(id: FL("提前追更…")) { actions.upcoming(nil) }] : [])
            + (availability.importSources ? [Item(id: FL("导入 TVBox 配置…"), run: actions.importSources)] : [])
            + [Item(id: FL("管理影视源")) { actions.manageSources(false) }]
    }

    var body: some View {
        HStack(spacing: RoomMetrics.topBarGap) {
            FlayerIconButton(symbol: VodPageBody.sourceSymbol, label: FL("源"), size: RoomMetrics.topButton, monochrome: true) { actions.manageSources(false) }
                .help(FL("管理影视源"))
                .accessibilityHint(FL("管理影视源"))
                .flayerLayoutProbe("vod.bar.sources")
            Menu {
                ForEach(Self.menu(availability, actions: actions)) { item in Button(item.id, action: item.run) }
            } label: {
                Image(systemName: "ellipsis").font(.flayerGlyph(RoomMetrics.topButton * RoomMetrics.glyphShare, weight: .medium))
                    .foregroundStyle(FlayerPalette.textPrimary)
                    .frame(width: RoomMetrics.topButton, height: RoomMetrics.topButton)
                    .contentShape(Circle())
                    .roomGlass(in: Circle())
            }
            .menuStyle(.button).menuIndicator(.hidden)
            .buttonStyle(FlayerPressStyle(focusShape: .circle)).focusEffectDisabled()
            .fixedSize()
            .help(FL("更多"))
            .accessibilityLabel(FL("更多"))
            .flayerLayoutProbe("vod.bar.more")
        }
    }
}

// MARK: - Entry points

/// How a poster card opens a title: the one call the page makes into the detail layer. The store loads the missing play lists and probes
/// the lines; `VodSectionView` then shows `VodDetailLayer` while `VodStore.selectedTitle` is set.
enum VodDetailEntry {
    @MainActor static func open(_ title: VodTitle, in session: FlayerSession) {
        session.vod.openDetail(for: title)
    }

    /// Opens the layer for a remembered item (a row of the side table, as 最近播放 keeps it), whose source may be gone: the layer then says
    /// so and offers the title as the other sources have it.
    @MainActor static func openRemembered(_ record: VodItemRecord, in session: FlayerSession) {
        session.vod.openRemembered(record)
    }
}
