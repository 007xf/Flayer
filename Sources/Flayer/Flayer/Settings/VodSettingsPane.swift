import SwiftUI

/// The places of the 影视 settings page that another window can scroll to (`FlayerSettingsFocus.vod`).
enum VodSettingsAnchor: Hashable {
    case master, sourceFeatures, sources, search, follow, playback, panSou, creators, libraryTools, privacy

    /// The anchors whose sections the page has while the master switch is off.
    private static let alwaysThere: Set<VodSettingsAnchor> = [.master, .sources, .privacy]

    /// Where the page scrolls to for `anchor`: the anchor itself, or the master switch when its section is not there.
    static func scrollTarget(for anchor: VodSettingsAnchor, vodEnabled: Bool) -> VodSettingsAnchor {
        vodEnabled || alwaysThere.contains(anchor) ? anchor : .master
    }
}

// MARK: - Settings › 影视

/// The settings page 影视 (UI spec 1.6): per-feature settings surround the source manager.
struct VodSettingsPane: View {
    let session: FlayerSession
    var fixture: VodSourceManagerFixture? = nil
    var settingsFixture: VodSettingsFixture? = nil
    /// The control another window asked to bring into view; the page takes it.
    var focus: Binding<FlayerSettingsFocus?> = .constant(nil)
    @Environment(\.flayerReduceMotion) private var reduceMotion
    @StateObject private var recommendedFailure = FlayerLocal(false)

    // The older source-manager snapshots don't carry preferences. Keep them isolated, too.
    private var sample: VodSettingsFixture? {
        if let settingsFixture { return settingsFixture }
        guard let fixture else { return nil }
        var preferences = FlayerPreferences()
        preferences.vodEnabled = fixture.vodEnabled
        return VodSettingsFixture(preferences: preferences)
    }

    var body: some View {
        let snapshot = sample
        let p = snapshot?.preferences ?? FlayerPreferencesStore.shared.value
        let error = snapshot == nil ? FlayerPreferencesStore.shared.lastApplyError : snapshot?.saveError
        let sources = fixture ?? snapshot.map { VodSourceManagerFixture(sources: [], vodEnabled: $0.preferences.vodEnabled) }
        ScrollViewReader { proxy in
            Form {
                if let error, !error.isEmpty {
                    Section { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(FlayerPalette.warning) }
                }
                Section {
                    VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                        Toggle(FL("在侧栏显示“影视”"), isOn: Binding(get: { p.vodEnabled }, set: { value in
                            guard snapshot == nil else { return }
                            withAnimation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion)) {
                                recommendedFailure.value = false
                                FlayerPreferencesStore.shared.value.vodEnabled = value
                            }
                        }))
                        SettingsNote(text: FL("Flayer 不提供任何片源。影视里的内容全部来自你自己填写的接口，请只添加你有权使用的来源。"))
                        if VodSourceManagerRules.showsOffNote(vodEnabled: p.vodEnabled) {
                            SettingsNote(text: FL("开关关闭时，侧栏里不显示影视，也不会联网搜索。"))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if p.vodEnabled { recommendedRow(p) }
                }
                .id(VodSettingsAnchor.master)

                if p.vodEnabled {
                    VodFeatureSettingsLive(session: session, fixture: snapshot, section: .sourceFeatures)
                }
                VodSourceManagerLive(session: session, fixture: sources).id(VodSettingsAnchor.sources)
                if p.vodEnabled {
                    VodFeatureSettingsLive(session: session, fixture: snapshot, section: .search)
                    VodFeatureSettingsLive(session: session, fixture: snapshot, section: .follow)
                    VodFeatureSettingsLive(session: session, fixture: snapshot, section: .playback)
                    VodPanSouSettingsSection(session: session, fixture: snapshot)
                    VodFeatureSettingsLive(session: session, fixture: snapshot, section: .creators)
                    VodFeatureSettingsLive(session: session, fixture: snapshot, section: .libraryTools)
                }

                Section(FL("隐私")) {
                    SettingsNote(text: FL("搜索时只把片名发给你启用的源；播放时直接连接源返回的视频地址。海报和测速结果只留在内存里，不写到磁盘。"))
                    SettingsNote(text: FL("榜单、PanSou 与订阅链接只连接你开启或添加的地址。"))
                    if let note = VodSettingsHelpTexts.cinemaOnlineArtworkNote(p) { SettingsNote(text: note) }
                }
                .id(VodSettingsAnchor.privacy)
            }
            .onAppear { reveal(vodEnabled: p.vodEnabled) { proxy.scrollTo($0, anchor: .top) } }
            .onChange(of: focus.wrappedValue) { reveal(vodEnabled: p.vodEnabled) { proxy.scrollTo($0, anchor: .top) } }
        }
    }

    private var recommendation: some View {
        VStack(alignment: .leading) {
            Text(FL("推荐功能"))
            Text(FL("一次开启“先到先显示搜索结果”“显示选线理由”“按剧跳过片头片尾”“按剧记住倍速”四项。不会添加任何源，也不会关闭你已开启的功能。")).settingsCaption()
        }
    }

    @ViewBuilder private func recommendationAction(_ p: FlayerPreferences) -> some View {
        if VodRecommendedSet.isFullyOn(p) {
            Label(FL("已全部开启"), systemImage: "checkmark.circle.fill")
                .foregroundStyle(FlayerPalette.success).flayerFont(.cardCaption)
        } else {
            SettingsButton(FL("开启推荐功能")) {
                guard sample == nil, FlayerPreferencesStore.shared.value.vodEnabled else { return }
                do {
                    try withAnimation(FlayerMotion.adaptive(FlayerMotion.standard, reduceMotion: reduceMotion)) {
                        try VodRecommendedSet.apply(to: FlayerPreferencesStore.shared)
                    }
                    recommendedFailure.value = false
                    AccessibilityNotification.Announcement(FL("已开启推荐功能")).post()
                } catch {
                    recommendedFailure.value = true
                    AccessibilityNotification.Announcement(VodRecommendedSet.failureText).post()
                }
            }
        }
    }

    private func recommendedRow(_ p: FlayerPreferences) -> some View {
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            if VodRecommendedSet.isFullyOn(p) {
                recommendationContent(p)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(FL("推荐功能"))
                    .accessibilityValue(FL("已全部开启"))
            } else {
                recommendationContent(p)
            }
            if recommendedFailure.value && !VodRecommendedSet.isFullyOn(p) {
                FlayerStatusNotice(symbol: "exclamationmark.triangle.fill", tint: FlayerPalette.warning, text: VodRecommendedSet.failureText)
            }
        }
        .animation(FlayerMotion.adaptive(FlayerMotion.quick, reduceMotion: reduceMotion), value: recommendedFailure.value)
    }

    private func recommendationContent(_ p: FlayerPreferences) -> some View {
        ViewThatFits(in: .horizontal) {
            LabeledContent { recommendationAction(p) } label: { recommendation.frame(idealWidth: 340) }
            VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                recommendation
                recommendationAction(p)
            }
        }
    }

    /// Scrolls to the anchor another window asked for, once.
    private func reveal(vodEnabled: Bool, scrollTo: (VodSettingsAnchor) -> Void) {
        guard case .vod(let anchor)? = focus.wrappedValue else { return }
        scrollTo(VodSettingsAnchor.scrollTarget(for: anchor, vodEnabled: vodEnabled))
        focus.wrappedValue = nil
    }
}
