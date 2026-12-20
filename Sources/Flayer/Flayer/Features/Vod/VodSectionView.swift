import SwiftUI

/// A request to open the source manager (UI spec 1.5). `focusAddress` puts the focus in the address field (the empty state's 添加源…).
struct VodSourceManagerRequest: Identifiable, Equatable {
    let id = UUID()
    var focusAddress: Bool
    var initialPage: VodSourceSubpage? = nil
}

/// The 影视 section as the home column hosts it: the page under the column's top row, the detail layer over it while a title is open, and
/// the source manager as a sheet. `HomeView` embeds it where it embeds the drive browser.
struct VodSectionView: View {
    let session: FlayerSession
    let layout: HomeLayout.Frame
    let page: HomePage
    let selectPage: (HomePage) -> Void

    @StateObject private var managerRequest = FlayerLocal<VodSourceManagerRequest?>(nil)
    @StateObject private var scrolled = FlayerLocal(false)
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @Environment(\.flayerSnapshot) private var snapshot

    private var isFixture: Bool { session.snapshotVodPage != nil }
    private var isDetailFixture: Bool { session.snapshotVodDetail != nil }

    var body: some View {
        // A fixture stands in for the store: it is never created for a snapshot.
        let showingDetail = isDetailFixture || (!isFixture && session.vod.selectedTitle != nil)
        ZStack(alignment: .top) {
            ZStack(alignment: .top) {
                // A detail fixture stands in for the store as well: the page behind it is not built, so nothing creates one.
                if !isDetailFixture { VodPageView(session: session, actions: pageActions) }
                HomeTopRow(compact: layout.compactTopRow, scrolled: scrolled.value || snapshot?.homeScrolled == true, page: page, selectPage: selectPage,
                           openSearch: { session.ui.overlay = .mediaSearch }, openPalette: { session.ui.overlay = .palette }, openAction: { $0.run(session: session) })
                    .animation(FlayerMotion.optional(FlayerMotion.quick, reduceMotion: reduceMotion), value: scrolled.value)
            }
            .opacity(showingDetail ? 0 : 1)
            .allowsHitTesting(!showingDetail)
            .disabled(showingDetail)
            .accessibilityHidden(showingDetail)

            if showingDetail {
                // The detail layer draws its own top row (back pill, sticky play button), as the drive browser's detail level does.
                VodDetailLayer(session: session, layout: layout, page: page, selectPage: selectPage,
                               manageSources: { managerRequest.value = VodSourceManagerRequest(focusAddress: false) })
                    .transition(FlayerMotion.transition(.move(.trailing), reduceMotion: reduceMotion))
            }
        }
        .animation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion), value: showingDetail)
        .sheet(item: Binding(get: { managerRequest.value }, set: { managerRequest.value = $0 })) { request in
            VodSourceManagerSheet(session: session, focusAddress: request.focusAddress, initialPage: request.initialPage) {
                managerRequest.value = nil
            }
        }
    }

    private var pageActions: VodPageActions {
        var actions = VodPageActions()
        actions.selectMode = { requested in
            let preferences = (session.attachedPreferences ?? .shared).value
            let available = VodPageRules.modes(VodPageAvailability(preferences))
            session.ui.vodPageMode = VodPageRules.effectiveMode(stored: requested, available: available)
        }
        actions.open = { VodDetailEntry.open($0, in: session) }
        actions.importSources = {
            guard (session.attachedPreferences ?? .shared).value.allowsVod(.sourceImport) else { return }
            managerRequest.value = VodSourceManagerRequest(focusAddress: false, initialPage: .importConfig)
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
        actions.manageSources = { managerRequest.value = VodSourceManagerRequest(focusAddress: $0) }
        actions.scrolled = { if scrolled.value != $0 { scrolled.value = $0 } }
        return actions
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
