import AppKit
import SwiftUI

/// In a narrow pane the status, rather than the key label or the remove action, takes a second line.
struct SavedTMDBKeyRow: View {
    let remove: () -> Void

    var body: some View {
        SettingsValueControlRow {
            Text(FL("TMDB 密钥")).fixedSize()
        } readout: {
            HStack(alignment: .firstTextBaseline, spacing: FlayerSpace.xs) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(FlayerPalette.success)
                    .accessibilityHidden(true)
                Text(FL("正在使用你自己的密钥"))
                    .foregroundStyle(FlayerPalette.textSecondary)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } control: {
            SettingsButton(FL("移除"), action: remove)
        }
    }
}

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
    /// The key field was asked for while the built-in key is in use ("改用自己的密钥…").
    @StateObject private var fieldRevealed: FlayerLocal<Bool>

    /// `startsRevealed` only seeds the snapshot gallery with the field already open.
    init(session: FlayerSession, model: OnlinePosterSettingsModel? = nil, startsRevealed: Bool = false) {
        self.session = session
        _model = StateObject(wrappedValue: model ?? OnlinePosterSettingsModel())
        _fieldRevealed = StateObject(wrappedValue: FlayerLocal(startsRevealed))
    }

    static let tmdbNotice = "This application uses TMDB and the TMDB APIs but is not endorsed, certified, or otherwise approved by TMDB."
    static let tvmazeLine = "TV metadata and images from TVmaze.com (CC BY-SA)"
    static let bangumiLine = "Anime data from Bangumi (bgm.tv)"

    static func matchingChoice(_ store: FlayerPreferencesStore) -> Binding<Bool> {
        Binding(get: { store.value.onlinePosterMatching }, set: { store.setOnlinePosterMatching($0) })
    }

    var body: some View {
        Group {
            Toggle(FL("在线匹配海报"), isOn: Self.matchingChoice(store))
            SettingsNote(text: FL("开启后，已播放视频、在“NAS 与媒体库”中浏览的文件夹以及在其中打开详情页的视频清理后的标题（取自文件名、文件夹名或 NFO，其中的人名也会发送）会发送给下列服务以查找海报和剧照；不会发送路径、未处理的文件名或账户信息。"))
            SettingsNote(text: FL("打开详情页时，还会向 TMDB 请求简介、演职员表和分集列表（发送 TMDB 编号、季数和界面语言），并从 image.tmdb.org 下载图片；简介与演职员表会在本地缓存 7 天。"))
            if store.value.persistHistory && store.showsOnlinePosterNotice {
                FlayerInlineNotice(text: TitleDetailText.noticeUnanswered, actions: [
                    FlayerNoticeAction(title: FL("知道了")) { store.keepOnlinePosterMatching() },
                    FlayerNoticeAction(title: FL("关闭联网匹配")) { store.turnOffOnlinePosterMatching() },
                ])
            }
            if let note = VodSettingsHelpTexts.cinemaOnlineArtworkNote(store.value) { SettingsNote(text: note) }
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

    /// Three states, so that an empty field is never read as a key that has to be pasted: the built-in key in use (one row and a
    /// button), the person's own key (one row and a remove button), and, with neither, the field itself.
    @ViewBuilder private var tmdbKeyRows: some View {
        if model.hasSavedKey {
            SavedTMDBKeyRow { model.remove() }
            if model.hasBuiltInKey {
                SettingsNote(text: FL("已保存的密钥优先于 Flayer 内置的 TMDB 密钥。"))
            }
        } else if model.hasBuiltInKey && !fieldRevealed.value {
            LabeledContent(FL("TMDB 密钥")) {
                HStack {
                    Text(FL("正在使用内置密钥")).foregroundStyle(FlayerPalette.textSecondary)
                    SettingsButton(FL("改用自己的密钥…")) { fieldRevealed.value = true }
                }
            }
        } else {
            SettingsFieldRow(label: FL("TMDB 密钥"), text: $keyText.value, prompt: FL("TMDB v3 API 密钥"), isSecure: true)
            HStack {
                Spacer()
                if model.hasBuiltInKey {
                    SettingsButton(FL("取消")) { keyText.value = ""; fieldRevealed.value = false }
                        .keyboardShortcut(.cancelAction)
                }
                SettingsButton(FL("保存密钥")) {
                    model.save(keyText.value)
                    keyText.value = ""
                    if model.hasSavedKey { fieldRevealed.value = false }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(keyText.value.isEmpty)
            }
            SettingsNote(text: model.hasBuiltInKey ? FL("密钥保存在钥匙串中。取消后继续使用内置密钥。") : FL("密钥保存在钥匙串中。"))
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
