import AppKit
import SwiftUI

/// State of the online-poster rows in Settings: whether a TMDB key is saved or built in, and the messages of the buttons.
/// The key itself never reaches this object: it only asks `MetadataKeyLookup` for its origin.
@MainActor
final class OnlinePosterSettingsModel: ObservableObject {
    /// Posted when a TMDB key is saved or removed and when downloaded posters are cleared; the owner of the resolver
    /// installs its providers again and the wall reloads.
    static let changedNotification = Notification.Name("FlayerOnlinePosterConfigurationChanged")

    @Published private(set) var hasSavedKey = false
    @Published private(set) var hasBuiltInKey = false
    @Published var message: String?
    let keys: MetadataKeyLookup

    init(keys: MetadataKeyLookup = MetadataKeyLookup()) {
        self.keys = keys
        refresh()
    }

    var tmdbInUse: Bool { hasSavedKey || hasBuiltInKey }

    func refresh() {
        hasSavedKey = keys.hasSavedKey
        hasBuiltInKey = keys.hasBuiltInKey
    }

    func save(_ text: String) {
        do {
            message = try keys.saveTMDBKey(text) ? FL("TMDB 密钥已保存到钥匙串") : FL("这不是有效的 TMDB v3 密钥（32 位十六进制）")
        } catch { message = FL("无法保存 TMDB 密钥") }
        refresh()
        NotificationCenter.default.post(name: Self.changedNotification, object: nil)
    }

    func remove() {
        do { try keys.removeSavedTMDBKey(); message = FL("已移除保存的 TMDB 密钥") } catch { message = FL("无法移除 TMDB 密钥") }
        refresh()
        NotificationCenter.default.post(name: Self.changedNotification, object: nil)
    }

    func clearPosters(in store: ArtworkStore?) {
        let removed = store?.clearOnlineArtwork() ?? 0
        message = removed == 0 ? FL("没有已下载的海报") : FL("已清除 \(removed) 张已下载的海报")
        NotificationCenter.default.post(name: Self.changedNotification, object: nil)
    }
}

/// 设置 › 通用 › 隐私: online poster matching. The rows of one section: the switch and what it sends, the three services
/// with their attribution lines (the TMDB logo only while TMDB is in use), the TMDB key, and the button that clears the
/// downloaded posters. Self-contained: the pane only places it inside its 隐私 section.
struct OnlinePosterMatchingSection: View {
    let session: FlayerSession
    @Bindable private var store = FlayerPreferencesStore.shared
    @StateObject private var model: OnlinePosterSettingsModel
    @StateObject private var keyText = FlayerLocal("")

    init(session: FlayerSession, model: OnlinePosterSettingsModel? = nil) {
        self.session = session
        _model = StateObject(wrappedValue: model ?? OnlinePosterSettingsModel())
    }

    static let tmdbNotice = "This application uses TMDB and the TMDB APIs but is not endorsed, certified, or otherwise approved by TMDB."
    static let tvmazeLine = "TV metadata and images from TVmaze.com (CC BY-SA)"
    static let bangumiLine = "Anime data from Bangumi (bgm.tv)"

    var body: some View {
        Group {
            Toggle(FL("在线匹配海报"), isOn: $store.value.onlinePosterMatching)
            SettingsNote(text: FL("开启后，已播放视频清理后的标题（取自文件名、文件夹名或 NFO，其中的人名也会发送）会发送给下列服务以查找海报；不会发送路径、未处理的文件名或账户信息。"))
            service(name: "Bangumi", address: "https://bgm.tv", line: Self.bangumiLine)
            service(name: "TVmaze", address: "https://www.tvmaze.com", line: Self.tvmazeLine)
            tmdbRow
            tmdbKeyRows
            LabeledContent(FL("已下载的海报")) {
                SettingsButton(FL("清除已下载的海报")) { model.clearPosters(in: session.controller.library.artworkStore) }
            }
            if let text = model.message { SettingsNote(text: text) }
        }
    }

    private func service(name: String, address: String, line: String) -> some View {
        VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
            if let url = URL(string: address) { Link(destination: url) { Text(verbatim: name) } } else { Text(verbatim: name) }
            Text(verbatim: line).settingsCaption().fixedSize(horizontal: false, vertical: true)
        }
    }

    private var tmdbRow: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            if model.tmdbInUse {
                if let url = URL(string: "https://www.themoviedb.org") {
                    Link(destination: url) { TMDBLogoView() }
                }
                Text(verbatim: Self.tmdbNotice).settingsCaption().fixedSize(horizontal: false, vertical: true)
            } else {
                Text(verbatim: "TMDB")
                Text(FL("没有 TMDB 密钥时不会使用 TMDB。")).settingsCaption()
            }
        }
    }

    @ViewBuilder private var tmdbKeyRows: some View {
        if model.hasSavedKey {
            LabeledContent(FL("TMDB 密钥")) {
                HStack {
                    Label(FL("已保存"), systemImage: "checkmark.circle.fill").foregroundStyle(FlayerPalette.success)
                    SettingsButton(FL("移除")) { model.remove() }
                }
            }
        } else {
            SettingsFieldRow(label: FL("TMDB v3 密钥（保存在钥匙串）"), text: $keyText.value, isSecure: true)
            HStack {
                SettingsButton(FL("保存密钥")) { model.save(keyText.value); keyText.value = "" }.disabled(keyText.value.isEmpty)
            }
        }
        if model.hasBuiltInKey {
            SettingsNote(text: model.hasSavedKey ? FL("已保存的密钥优先于 Flayer 内置的 TMDB 密钥。") : FL("正在使用 Flayer 内置的 TMDB 密钥。"))
        }
    }
}

/// TMDB's own logo, unmodified (colours and proportions), smaller than Flayer's mark.
struct TMDBLogoView: View {
    static let height: CGFloat = 12
    private static let image: NSImage? = {
        guard let url = FlayerResources.bundle.url(forResource: "TMDB-logo-blue-short", withExtension: "svg", subdirectory: "Resources/Attribution")
                ?? FlayerResources.bundle.url(forResource: "TMDB-logo-blue-short", withExtension: "svg") else { return nil }
        return NSImage(contentsOf: url)
    }()

    var body: some View {
        if let image = Self.image {
            Image(nsImage: image).resizable().aspectRatio(contentMode: .fit).frame(height: Self.height).accessibilityLabel(Text(verbatim: "TMDB"))
        } else {
            Text(verbatim: "TMDB")
        }
    }
}
