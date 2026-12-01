import AppKit
import UniformTypeIdentifiers

/// Persistent player preferences (设置窗口). Every field maps onto a real backend API or a
/// frontend behaviour; nothing here is a placebo toggle. Stored as JSON in
/// ~/Library/Application Support/Flayer/preferences.json.
struct FlayerPreferences: Codable, Equatable {
    static let currentVersion = 1
    var version = FlayerPreferences.currentVersion

    // 通用
    var resumePlayback = true
    var reopenLastOnLaunch = false
    var confirmQuitWhilePlaying = false
    var persistHistory = true
    /// 在菜单栏中显示 Flayer: the status item with the now-playing and recent-items menu. On by default.
    var showMenuBarItem = true
    /// Current version of the online poster matching notice (v2 adds network-drive folders and detail pages).
    static let currentOnlinePosterNoticeVersion = 2
    /// 在线海报匹配: titles of played videos, folders browsed in network drives, and drive videos whose detail page is opened
    /// are sent to Bangumi, TVmaze and TMDB to find posters and stills. On by default; the notice is shown until answered at
    /// `currentOnlinePosterNoticeVersion`.
    var onlinePosterMatching = true
    /// Legacy v1 dismissal flag kept for backward-compatible decoding; an old `true` with `onlinePosterNoticeVersion < 2` does not
    /// acknowledge v2.
    var onlinePosterNoticeDismissed = false
    /// Version of the online poster matching notice the user answered (0 = never, or legacy v1 only).
    var onlinePosterNoticeVersion = 0
    var onlinePosterNoticeAcknowledged: Bool { onlinePosterNoticeVersion >= Self.currentOnlinePosterNoticeVersion }
    /// Flayer's own launch/activation update check, independent of the helper checker.
    var appUpdateWeeklyCheck = true
    var appUpdateLastCheck: Date?
    var appUpdateLastAnnouncedVersion: String?
    /// External-link approvals granted on this Mac, always sorted and lowercased.
    fileprivate(set) var rememberedLinkHosts: [String] = []

    // 外观（界面文字大小；字幕和弹幕字号各自设置）
    var interfaceTextSize: FlayerTextSize = .standard

    // 播放
    var autoplay = true
    var seekStepShort = 5.0
    var seekStepLong = 30.0
    var holdArrowScrub = true
    var volumeStep = 0.05
    var rememberVolume = true
    var lastVolume = 1.0

    // 解码与内核
    var defaultEngine = "auto"              // auto / mpv / avfoundation
    var hardwareDecoding = true
    var videoQuality = "high"               // high / balanced / fast (画质预设)
    var hdrNativeDisplay = true
    var mpvEDROutput = false                // experimental; read when mpv starts

    // 画面（打开媒体后应用到 mpv）
    var deinterlace: AdvancedDeinterlaceMode = .off
    var interpolation = AdvancedInterpolationSettings()
    var toneMapping: AdvancedToneMapping = .automatic
    var targetPrimaries: AdvancedTargetPrimaries = .automatic
    var targetTransfer: AdvancedTargetTransfer = .automatic
    var targetPeakNits: Double?
    var iccProfilePath: String?
    var shaderPresetID: String?
    /// Smart picture-effect selection: mode, anime chain, sharpening, battery limit, learned ceilings.
    var pictureEffects = PictureEffectSettings()
    /// Audio effects (sound modes): mode, strengths, custom dimensions, loudness choice, surround and spatial switches.
    var audioEffects = AudioEffectSettings()

    // 音频
    var audio = FlayerAudioSettings()
    var audioProcessing = AdvancedAudioProcessingSettings()

    // 字幕
    var subtitleStyle = FlayerSubtitleStyle()
    var autoReuseTranscripts = true

    // 字幕翻译（引擎、目标语言、DeepLX 地址与 TranslateSheet 共用 AppStorage 键）
    var translationMode: FlayerTranslationMode = .bilingual
    var translationCache = true
    var translatedPosition = "below"
    var translatedScale = 1.0
    var translatedColorRGBA: UInt32?
    var translatedFontName: String?
    var glossary: [SubtitleGlossaryEntry] = []

    // 直播
    var livePolicy = "best"                 // best / 1080 / 720 / 480 / dataSaver
    var livePreferModernCodec = true        // HEVC/AV1 before H.264 at the same tier when hardware-decodable
    var webVideoQuality = "best"            // best / 2160 / 1440 / 1080 / 720 / 480 (网页视频默认清晰度)
    var danmakuEnabled = true
    var danmakuOpacity = 0.85
    var danmakuSpeed = 1.0
    var danmakuArea = 0.5
    var danmakuFontScale = 1.0
    /// Fraction of scrolling lanes in use (lower = sparser).
    var danmakuDensity = 1.0
    var danmakuBlockList = ""
    /// Weekly launch-time check of the parsing helpers' releases; it only reports, never installs.
    var componentUpdateWeeklyCheck = false

    // Browser sign-in. Keep the original keys so the existing choice survives and notice version 1 can be refused.
    var googleBrowserLoginEnabled = false
    /// The version of the notice the user confirmed (0 = never). The option works only when this is current.
    var googleBrowserNoticeVersion = 0
    /// A `YtDlpBrowser` name; empty = the system default browser.
    var googleBrowserName = ""
    var youtubeBrowserReadPaused = false
    var browserAccountLastRead: BrowserAccountsReadRecord?

    // 截图（保存位置与命名由 FlayerSystemCommandService 管理）
    var snapshotCopyToPasteboard = false

    // 轨道语言
    var httpProxy = ""
    var autoSelectSubtitles = true
    var subtitleLanguages = "zh, chi, zho, chs, cht, en, eng"
    var audioLanguages = ""

    // NAS 与媒体服务器（访问令牌只保存在钥匙串中，这里不含任何密码或令牌）
    var smbShares: [FlayerSMBShare] = []
    var mediaServers: [MediaServerAccount] = []
    /// WebDAV servers (PikPak included); each password is in the Keychain only.
    var webDAVServers: [FlayerWebDAVServer] = []
    /// Stable device identifier sent to Jellyfin/Emby; created the first time a server is added.
    var mediaServerDeviceID = ""
    var mediaServerReportProgress = true

    // 网络视频缓存（远程文件的字节缓存；随“记录播放历史”：历史关闭时不写入，清除历史时一并清除）
    var remoteCacheEnabled = true
    /// Cap of the cache folder in bytes (8 GiB by default).
    var remoteCacheCapacity: Int64 = FlayerPreferences.defaultRemoteCacheCapacity
    static let defaultRemoteCacheCapacity: Int64 = 8 * 1024 * 1024 * 1024

    // NAS 与媒体库 browser. Preferences, independent of the history switch: they say nothing about what was watched.
    var driveBrowserLayout: DriveBrowserLayout = .grid
    var driveBrowserSort = DriveBrowserSort()
    var driveBrowserShowsSubtitles = false
    /// 读取视频画面 per remote drive, keyed by `RemoteDriveProvider.id`; a missing key means on.
    var driveFrameReading: [String: Bool] = [:]

    init() {}

    init(from decoder: Decoder) throws {
        // Tolerant decoding: unknown/missing keys fall back to defaults so older files keep working.
        let defaults = FlayerPreferences()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func v<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T { (try? c.decodeIfPresent(T.self, forKey: key)) ?? fallback }
        version = v(.version, defaults.version)
        resumePlayback = v(.resumePlayback, defaults.resumePlayback)
        reopenLastOnLaunch = v(.reopenLastOnLaunch, defaults.reopenLastOnLaunch)
        confirmQuitWhilePlaying = v(.confirmQuitWhilePlaying, defaults.confirmQuitWhilePlaying)
        persistHistory = v(.persistHistory, defaults.persistHistory)
        showMenuBarItem = v(.showMenuBarItem, defaults.showMenuBarItem)
        autoReuseTranscripts = v(.autoReuseTranscripts, defaults.autoReuseTranscripts)
        onlinePosterMatching = v(.onlinePosterMatching, defaults.onlinePosterMatching)
        onlinePosterNoticeDismissed = v(.onlinePosterNoticeDismissed, defaults.onlinePosterNoticeDismissed)
        onlinePosterNoticeVersion = v(.onlinePosterNoticeVersion, defaults.onlinePosterNoticeVersion)
        appUpdateWeeklyCheck = v(.appUpdateWeeklyCheck, defaults.appUpdateWeeklyCheck)
        appUpdateLastCheck = v(.appUpdateLastCheck, defaults.appUpdateLastCheck)
        appUpdateLastAnnouncedVersion = v(.appUpdateLastAnnouncedVersion, defaults.appUpdateLastAnnouncedVersion)
        rememberedLinkHosts = Self.normalizedLinkHosts(v(.rememberedLinkHosts, defaults.rememberedLinkHosts))
        interfaceTextSize = v(.interfaceTextSize, defaults.interfaceTextSize)
        autoplay = v(.autoplay, defaults.autoplay)
        seekStepShort = v(.seekStepShort, defaults.seekStepShort)
        seekStepLong = v(.seekStepLong, defaults.seekStepLong)
        holdArrowScrub = v(.holdArrowScrub, defaults.holdArrowScrub)
        volumeStep = v(.volumeStep, defaults.volumeStep)
        rememberVolume = v(.rememberVolume, defaults.rememberVolume)
        lastVolume = v(.lastVolume, defaults.lastVolume)
        defaultEngine = v(.defaultEngine, defaults.defaultEngine)
        hardwareDecoding = v(.hardwareDecoding, defaults.hardwareDecoding)
        videoQuality = v(.videoQuality, defaults.videoQuality)
        hdrNativeDisplay = v(.hdrNativeDisplay, defaults.hdrNativeDisplay)
        mpvEDROutput = v(.mpvEDROutput, defaults.mpvEDROutput)
        deinterlace = v(.deinterlace, defaults.deinterlace)
        interpolation = v(.interpolation, defaults.interpolation)
        toneMapping = v(.toneMapping, defaults.toneMapping)
        targetPrimaries = v(.targetPrimaries, defaults.targetPrimaries)
        targetTransfer = v(.targetTransfer, defaults.targetTransfer)
        targetPeakNits = v(.targetPeakNits, defaults.targetPeakNits)
        iccProfilePath = v(.iccProfilePath, defaults.iccProfilePath)
        shaderPresetID = v(.shaderPresetID, defaults.shaderPresetID)
        pictureEffects = v(.pictureEffects, defaults.pictureEffects)
        audioEffects = v(.audioEffects, defaults.audioEffects)
        audio = v(.audio, defaults.audio)
        audioProcessing = v(.audioProcessing, defaults.audioProcessing)
        subtitleStyle = v(.subtitleStyle, defaults.subtitleStyle)
        translationMode = v(.translationMode, defaults.translationMode)
        translationCache = v(.translationCache, defaults.translationCache)
        translatedPosition = v(.translatedPosition, defaults.translatedPosition)
        translatedScale = v(.translatedScale, defaults.translatedScale)
        translatedColorRGBA = v(.translatedColorRGBA, defaults.translatedColorRGBA)
        translatedFontName = v(.translatedFontName, defaults.translatedFontName)
        glossary = v(.glossary, defaults.glossary)
        livePolicy = v(.livePolicy, defaults.livePolicy)
        livePreferModernCodec = v(.livePreferModernCodec, defaults.livePreferModernCodec)
        // Before 网页视频默认清晰度 existed the live cap ranked web videos too; a file from then
        // keeps its cap for them, and the new setting decides from the next change on.
        webVideoQuality = v(.webVideoQuality, Self.webVideoQuality(fromLivePolicy: livePolicy))
        danmakuEnabled = v(.danmakuEnabled, defaults.danmakuEnabled)
        danmakuOpacity = v(.danmakuOpacity, defaults.danmakuOpacity)
        danmakuSpeed = v(.danmakuSpeed, defaults.danmakuSpeed)
        danmakuArea = v(.danmakuArea, defaults.danmakuArea)
        danmakuFontScale = v(.danmakuFontScale, defaults.danmakuFontScale)
        danmakuDensity = v(.danmakuDensity, defaults.danmakuDensity)
        danmakuBlockList = v(.danmakuBlockList, defaults.danmakuBlockList)
        componentUpdateWeeklyCheck = v(.componentUpdateWeeklyCheck, defaults.componentUpdateWeeklyCheck)
        googleBrowserLoginEnabled = v(.googleBrowserLoginEnabled, defaults.googleBrowserLoginEnabled)
        googleBrowserNoticeVersion = v(.googleBrowserNoticeVersion, defaults.googleBrowserNoticeVersion)
        googleBrowserName = v(.googleBrowserName, defaults.googleBrowserName)
        youtubeBrowserReadPaused = v(.youtubeBrowserReadPaused, defaults.youtubeBrowserReadPaused)
        browserAccountLastRead = v(.browserAccountLastRead, defaults.browserAccountLastRead)
        snapshotCopyToPasteboard = v(.snapshotCopyToPasteboard, defaults.snapshotCopyToPasteboard)
        httpProxy = v(.httpProxy, defaults.httpProxy)
        autoSelectSubtitles = v(.autoSelectSubtitles, defaults.autoSelectSubtitles)
        subtitleLanguages = v(.subtitleLanguages, defaults.subtitleLanguages)
        audioLanguages = v(.audioLanguages, defaults.audioLanguages)
        smbShares = v(.smbShares, defaults.smbShares)
        // Decode entries independently and preserve valid stored URLs, including legacy HTTP addresses.
        mediaServers = (((try? c.decodeIfPresent([LossyDecodable<MediaServerAccount>].self, forKey: .mediaServers)) ?? nil)?
            .compactMap(\.value) ?? []).filter(\.hasValidStoredBaseURL)
        webDAVServers = FlayerWebDAVServer.sanitized(((try? c.decodeIfPresent([LossyDecodable<FlayerWebDAVServer>].self, forKey: .webDAVServers)) ?? nil)?
            .compactMap(\.value) ?? [])
        mediaServerDeviceID = v(.mediaServerDeviceID, defaults.mediaServerDeviceID)
        mediaServerReportProgress = v(.mediaServerReportProgress, defaults.mediaServerReportProgress)
        remoteCacheEnabled = v(.remoteCacheEnabled, defaults.remoteCacheEnabled)
        remoteCacheCapacity = max(0, v(.remoteCacheCapacity, defaults.remoteCacheCapacity))
        driveBrowserLayout = v(.driveBrowserLayout, defaults.driveBrowserLayout)
        driveBrowserSort = v(.driveBrowserSort, defaults.driveBrowserSort)
        driveBrowserShowsSubtitles = v(.driveBrowserShowsSubtitles, defaults.driveBrowserShowsSubtitles)
        driveFrameReading = v(.driveFrameReading, defaults.driveFrameReading)
        version = FlayerPreferences.currentVersion
    }

    /// 读取视频画面 of one remote drive (on unless switched off).
    func readsDriveFrames(driveID: String) -> Bool { driveFrameReading[driveID] ?? true }

    mutating func setReadsDriveFrames(_ enabled: Bool, driveID: String) { driveFrameReading[driveID] = enabled }

    fileprivate static func normalizedLinkHosts(_ hosts: [String]) -> [String] {
        Set(hosts.filter { !$0.isEmpty }.map { $0.lowercased() }).sorted()
    }

    var engine: FlayerEngineKind? {
        switch defaultEngine {
        case "mpv": return .mpv
        case "avfoundation": return .avfoundation
        default: return nil
        }
    }

    var browserAccountsSetting: GoogleBrowserLoginSetting {
        GoogleBrowserLoginSetting(enabled: googleBrowserLoginEnabled, confirmedNoticeVersion: googleBrowserNoticeVersion,
                                  chosen: YtDlpBrowser(rawValue: googleBrowserName))
    }

    /// The browser choice the YouTube resolver sees. The import's results and cookie-name signal never reach it.
    var googleBrowserLogin: GoogleBrowserLoginSetting {
        var setting = browserAccountsSetting
        setting.enabled = setting.enabled && !youtubeBrowserReadPaused
        return setting
    }

    static var localBrowserAccountKeys: [String] {
        [CodingKeys.googleBrowserLoginEnabled, .googleBrowserNoticeVersion, .googleBrowserName,
         .youtubeBrowserReadPaused, .browserAccountLastRead].map(\.stringValue)
    }

    var qualityPreset: MPVVideoQualityPreset { MPVVideoQualityPreset(rawValue: videoQuality) ?? .high }

    var liveQualityPolicy: FlayerLiveQualityPolicy {
        switch livePolicy {
        case "dataSaver": return .dataSaver
        case let value: return Int(value).map { .maximumHeight($0) } ?? .best
        }
    }

    /// 网页视频默认清晰度 matching a 直播默认画质 value: the same cap, 480p for 省流量.
    static func webVideoQuality(fromLivePolicy policy: String) -> String {
        if policy == "dataSaver" { return "480" }
        return Int(policy).map { $0 > 0 ? String($0) : "best" } ?? "best"
    }

    /// 网页视频默认清晰度: a maximum height, or the highest offered.
    var webVideoQualityChoice: WebVideoQualityChoice {
        WebVideoQualityCatalog.defaultChoice(maximumHeight: Int(webVideoQuality).flatMap { $0 > 0 ? $0 : nil })
    }

    var colorSettings: AdvancedColorSettings {
        var color = AdvancedColorSettings()
        color.iccProfile = iccProfilePath.map { URL(fileURLWithPath: $0) }
        color.toneMapping = toneMapping
        color.targetPrimaries = targetPrimaries
        color.targetTransfer = targetTransfer
        color.targetPeakNits = targetPeakNits
        return color
    }

    var translationLayout: SubtitleTranslationOptions {
        SubtitleTranslationOptions(translatedPosition: translatedPosition == "above" ? .above : .below,
                                   translatedScale: translatedScale, translatedColorRGBA: translatedColorRGBA,
                                   translatedFontName: translatedFontName.flatMap { $0.isEmpty ? nil : $0 })
    }

    static func languageList(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0 == "，" || $0 == " " }).map { $0.lowercased() }.filter { !$0.isEmpty }  // l10n-ignore
    }
}

/// Decodes one element of an array without failing the whole array.
struct LossyDecodable<Value: Decodable>: Decodable {
    let value: Value?
    init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
}

/// Owns the preferences file and pushes values into the coordinator.
@MainActor
@Observable
final class FlayerPreferencesStore {
    @TaskLocal static var scopedStore: FlayerPreferencesStore? = nil
    private static let applicationStore = FlayerPreferencesStore(fileURL: FlayerPreferencesStore.fileURL, publishesApplicationPreferences: true)
    /// The store of the `--render-ui` process while it renders; `shared` answers it outside the task-local scope too.
    private static var processWideStore: FlayerPreferencesStore?
    static var shared: FlayerPreferencesStore { scopedStore ?? processWideStore ?? applicationStore }
    private var isApplicationStore: Bool { publishesApplicationPreferences && Self.scopedStore == nil && Self.processWideStore == nil }

    /// Makes `store` the shared store of the whole process while `body` runs (the command-line renderer only).
    static func withProcessWideStore<T>(_ store: FlayerPreferencesStore, _ body: () throws -> T) rethrows -> T {
        processWideStore = store
        defer { processWideStore = nil }
        return try body()
    }
    static func setProcessWideStore(_ store: FlayerPreferencesStore?) { processWideStore = store }

    typealias MediaServerSessionEnding = @Sendable (MediaServerAccount, String, String) async -> Void
    nonisolated private static let defaultEndMediaServerSession: MediaServerSessionEnding = { account, token, deviceID in
        await MediaServerClient(account: account, deviceID: deviceID).endSession(token: token)
    }

    var value: FlayerPreferences {
        willSet {
            if value.persistHistory && !newValue.persistHistory { FlayerThumbnailCache.finishPendingDiskAccess() }
        }
        didSet { if value != oldValue { save(); changed(from: oldValue) } }
    }
    /// Last error from applying a media-time setting (shown in the settings window).
    private(set) var lastApplyError: String?
    @ObservationIgnored private weak var session: FlayerSession?
    @ObservationIgnored private var mediaTask: Task<Void, Never>?
    @ObservationIgnored private var driveFrameCleanupTasks: [Task<Void, Never>] = []
    /// The file this store reads and writes: `fileURL` for the app, a temporary file in tests.
    @ObservationIgnored private let storageURL: URL
    @ObservationIgnored private let publishesApplicationPreferences: Bool
    @ObservationIgnored private let mediaServerTokens: any MediaServerTokenStoring
    @ObservationIgnored private let endMediaServerSession: MediaServerSessionEnding
    /// Coordinator reset when per-drive frame switches or saved drives change in Settings (live:F5).
    /// Nil defaults to `RemoteDrivePictureCoordinator.shared` when `isApplicationStore` is true.
    @ObservationIgnored var drivePictureCoordinator: RemoteDrivePictureCoordinator?

    /// The stored value of "online poster matching", read straight from the file so the process-wide switch is right
    /// from its first use, before any store exists. Missing or unreadable means the default (on).
    nonisolated static func storedOnlinePosterMatching(at url: URL = fileURL) -> Bool {
        guard let data = try? Data(contentsOf: url), let decoded = try? JSONDecoder().decode(FlayerPreferences.self, from: data) else { return true }
        return decoded.onlinePosterMatching
    }

    nonisolated static var fileURL: URL {
        if let root = FlayerUITestEnvironment.rootURL { return root.appendingPathComponent("01 设置.json") }  // l10n-ignore
        return FlayerStorageLocations.applicationSupport.appendingPathComponent("preferences.json")
    }

    /// The app uses `shared`; tests make a store on a temporary file.
    init(fileURL: URL, mediaServerTokens: any MediaServerTokenStoring = MediaServerKeychainStore(),
         endMediaServerSession: @escaping MediaServerSessionEnding = FlayerPreferencesStore.defaultEndMediaServerSession,
         publishesApplicationPreferences: Bool = false) {
        storageURL = fileURL
        self.publishesApplicationPreferences = publishesApplicationPreferences
        self.mediaServerTokens = mediaServerTokens
        self.endMediaServerSession = endMediaServerSession
        if let data = try? Data(contentsOf: fileURL), let decoded = try? JSONDecoder().decode(FlayerPreferences.self, from: data) {
            value = decoded
        } else {
            value = FlayerPreferences()
        }
    }

    private func save() {
        if isApplicationStore { OnlineArtworkSwitch.shared.isOn = value.onlinePosterMatching }
        do {
            try FileManager.default.createDirectory(at: storageURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoded(value).write(to: storageURL, options: .atomic)
        } catch {
            lastApplyError = FL("无法保存设置：\(error.localizedDescription)")
        }
    }

    private func encoded(_ preferences: FlayerPreferences) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(preferences)
    }

    func rememberLinkHost(_ host: String) {
        value.rememberedLinkHosts = FlayerPreferences.normalizedLinkHosts(value.rememberedLinkHosts + [host])
    }

    func clearRememberedLinkHosts() {
        value.rememberedLinkHosts = []
    }

    // MARK: Applying

    /// Launch-time application of everything that does not need loaded media.
    func attach(to session: FlayerSession) {
        migrateLegacyLoudness(session.controller)
        self.session = session
        session.attachedPreferences = self
        let c = session.controller
        let p = value
        publishWebDAVServers(includingQuarkFS: true)
        if isApplicationStore { OnlineArtworkSwitch.shared.isOn = p.onlinePosterMatching }
        c.configuration.defaultEngine = p.engine
        c.configuration.hardwareDecoding = p.hardwareDecoding
        c.configuration.videoQuality = p.qualityPreset
        c.configuration.hdrNativeDisplay = p.hdrNativeDisplay
        c.configuration.mpvEDROutput = p.mpvEDROutput
        c.configuration.persistHistory = p.persistHistory
        c.configuration.autoReuseTranscripts = p.autoReuseTranscripts
        c.configuration.automaticallyResumeNetworkPlayback = p.resumePlayback
        c.configuration.liveRanking.preferModernCodec = p.livePreferModernCodec
        c.configuration.googleBrowserLogin = p.googleBrowserLogin
        applyRemoteCache(to: c, attaching: true)
        Self.applyWebVideoQuality(p, old: nil, to: c)
        applyTrackLanguages(to: c)
        applyProxy(to: c)
        c.setAudioSettings(p.audio)
        session.ui.audio = p.audio
        c.setSubtitleStyle(p.subtitleStyle)
        if p.rememberVolume { c.setVolume(min(max(p.lastVolume, 0), 2), announce: false) }
        applyTranslation(to: c)
        session.ui.danmakuEnabled = p.danmakuEnabled
        session.ui.danmakuOpacity = p.danmakuOpacity
        session.ui.danmakuSpeed = p.danmakuSpeed
        session.ui.danmakuArea = p.danmakuArea
        session.ui.danmakuFontScale = p.danmakuFontScale
        session.ui.danmakuDensity = p.danmakuDensity
        session.ui.danmakuFilter = FlayerDanmakuFilter(p.danmakuBlockList)
        // Shader stacks are persisted by the video command service and reapplied on every open;
        // re-applying the remembered preset here would overwrite a chain edited since.
        attachPictureEffects(to: c)
        attachAudioEffects(to: c)
        let driveFramesDirs = c.library.artworkDirectories
        enqueueDriveFrameCleanup { DriveFrameCache(directories: driveFramesDirs).purgeExpiredOnceAtLaunch() }
    }

    /// The legacy 音量标准化 toggle becomes the loudness choice of the audio effects once, before the stored audio settings are written:
    /// a stored `true` is 轻 from now on and the legacy flag is cleared, so the base graph never carries a second normaliser.
    private func migrateLegacyLoudness(_ c: PlaybackCoordinator) {
        let result = AudioEffectSettings.migrateLegacyNormalize(legacyNormalize: value.audio.normalize, settings: value.audioEffects)
        if result.settings != value.audioEffects { value.audioEffects = result.settings }
        if result.clearLegacyNormalize { value.audio.normalize = false }
        c.legacyNormalizerSuppressed = value.audioEffects.loudnessMigrated
    }

    /// Hands the audio-effect settings to the controller and lets it watch the output device.
    private func attachAudioEffects(to c: PlaybackCoordinator) {
        guard let media = c.commandRuntime?.mediaService else { return }
        media.audioEffects.onSettingsChange = { [weak self] settings in
            guard let self, self.value.audioEffects != settings else { return }
            self.value.audioEffects = settings
        }
        c.setSystemSpatialAudio(value.audioEffects.allowSystemSpatial)
        media.audioEffects.apply(settings: value.audioEffects)
        media.audioEffects.start()
    }

    /// Hands the picture-effect settings to the controller. The first launch with this feature decides the
    /// mode from the stored chain: a chain the user left enabled keeps running (custom), nothing else is overridden.
    private func attachPictureEffects(to c: PlaybackCoordinator) {
        guard let video = c.commandRuntime?.videoService else { return }
        if !value.pictureEffects.migrated {
            let chain = video.preferences
            value.pictureEffects.mode = PictureEffectSettings.initialMode(
                preShaders: chain.preShaders, preEnabled: chain.preShadersEnabled, postShaders: chain.postShaders, postEnabled: chain.postShadersEnabled,
                presetID: value.shaderPresetID, isAvailable: { MPVShaderLibrary.isAvailable($0) })
            value.pictureEffects.migrated = true
            // Shaders that were removed from the bundle would only be skipped with a notice naming an internal id.
            let pre = chain.preShaders.filter { MPVShaderLibrary.isAvailable($0) }, post = chain.postShaders.filter { MPVShaderLibrary.isAvailable($0) }
            if pre != chain.preShaders || post != chain.postShaders { video.update { $0.preShaders = pre; $0.postShaders = post } }
        }
        video.pictureEffects.onSettingsChange = { [weak self] settings in
            guard let self, self.value.pictureEffects != settings else { return }
            self.value.pictureEffects = settings
        }
        video.pictureEffects.apply(settings: value.pictureEffects)
    }

    /// The app's drive groups: the QuarkFS bridge once, the saved servers whenever they change. Only the
    /// shared store registers, so stores made by tests never reach the real registry.
    private func publishWebDAVServers(includingQuarkFS: Bool = false) {
        guard isApplicationStore, !FlayerUITestEnvironment.requested else { return }
        if includingQuarkFS { RemoteDriveRegistry.live.setProviders([QuarkFSBridge().provider()], for: .quarkFS) }
        RemoteDriveRegistry.live.setProviders(WebDAVDriveProvider.providers(servers: value.webDAVServers), for: .webDAV)
    }

    /// Media-time settings (deinterlace, interpolation, colour, audio DSP) need an active engine;
    /// the session calls this whenever new media becomes ready. The backend keeps them across files afterwards.
    func applyMediaSettings() {
        guard let session else { return }
        let media = session.controller.advancedMedia
        let p = value
        mediaTask?.cancel()
        mediaTask = Task { @MainActor [weak self] in
            var failures: [String] = []
            func attempt(_ label: String, _ body: () async throws -> Void) async {
                do { try await body() } catch is CancellationError {} catch {
                    failures.append(FL("\(label)：\((error as? FlayerError)?.message ?? error.localizedDescription)"))
                }
            }
            let caps = media.capabilities
            if caps.deinterlace.supported, media.deinterlace != p.deinterlace {
                await attempt(FL("反交错")) { try await media.applyDeinterlace(p.deinterlace) }
            }
            if caps.interpolation.supported, media.interpolation != p.interpolation {
                await attempt(FL("插帧")) { try await media.applyInterpolation(p.interpolation) }
            }
            if caps.color.supported, media.color != p.colorSettings {
                await attempt(FL("色彩")) { try await media.applyColor(p.colorSettings) }
            }
            if caps.audioProcessing.supported, !p.audio.passthrough, media.audio != p.audioProcessing {
                await attempt(FL("音频处理")) { try await media.applyAudio(p.audioProcessing) }
            }
            guard !Task.isCancelled else { return }
            self?.lastApplyError = failures.isEmpty ? nil : failures.joined(separator: FL("；"))
        }
    }

    /// 网页视频默认清晰度 at launch (`old` nil), and when it changes, which also forgets a quality
    /// picked earlier in this run.
    static func applyWebVideoQuality(_ p: FlayerPreferences, old: FlayerPreferences?, to c: PlaybackCoordinator) {
        guard let old else { c.configuration.webVideoQuality = p.webVideoQualityChoice; return }
        if p.webVideoQuality != old.webVideoQuality { c.setWebVideoQualityDefault(p.webVideoQualityChoice) }
    }

    /// The application's own store hands the process-wide byte cache to the player; stores made by tests and
    /// the renderer leave the player without one (every source then plays directly).
    private func applyRemoteCache(to c: PlaybackCoordinator, attaching: Bool) {
        if attaching, isApplicationStore, c.remoteCache == nil { c.remoteCache = .shared }
        c.configureRemoteCache(enabled: value.remoteCacheEnabled, capacity: value.remoteCacheCapacity)
        c.remoteCacheHistoryDidChange(value.persistHistory)
    }

    private func applyProxy(to c: PlaybackCoordinator) {
        let proxy = value.httpProxy.trimmingCharacters(in: .whitespaces)
        c.configuration.httpProxy = URL(string: proxy)?.scheme.map { ["http", "https", "socks5"].contains($0.lowercased()) } == true ? proxy : nil
        if isApplicationStore { WebDAVClient.proxyURL = c.configuration.httpProxy.flatMap { URL(string: $0) } }
    }

    private func applyTrackLanguages(to c: PlaybackCoordinator) {
        c.configuration.autoSelectSubtitles = value.autoSelectSubtitles
        c.configuration.preferredSubtitleLanguages = FlayerPreferences.languageList(value.subtitleLanguages)
        c.configuration.preferredAudioLanguages = FlayerPreferences.languageList(value.audioLanguages)
    }

    private func applyTranslation(to c: PlaybackCoordinator) {
        c.translationService.configuration.persistentCacheEnabled = value.translationCache
        c.translationService.configuration.layout = value.translationLayout
        c.translationService.configuration.glossary = value.glossary
    }

    private func changed(from old: FlayerPreferences) {
        let p = value
        // live:F5: toggling a per-drive frame switch or removing a drive in Settings resets that drive's
        // slow-drive backoff series even when no drive browser window or session is currently open.
        if let coordinator = drivePictureCoordinator ?? (isApplicationStore ? .shared : nil) {
            if p.driveFrameReading != old.driveFrameReading {
                let changedDriveIDs = Set(p.driveFrameReading.keys).union(old.driveFrameReading.keys).filter { id in
                    (p.driveFrameReading[id] ?? true) != (old.driveFrameReading[id] ?? true)
                }
                for id in changedDriveIDs {
                    coordinator.resetDriveAndNotify(id)
                }
            }
            if p.webDAVServers != old.webDAVServers {
                let kept = Set(p.webDAVServers.map(\.driveID))
                for server in old.webDAVServers where !kept.contains(server.driveID) {
                    coordinator.resetDriveAndNotify(server.driveID)
                }
            }
        }
        guard let session else { return }
        let c = session.controller
        if p.webDAVServers != old.webDAVServers {
            let kept = Set(p.webDAVServers.map(\.driveID))
            let removedIDs = old.webDAVServers.filter { !kept.contains($0.driveID) }.map(\.driveID)
            if !removedIDs.isEmpty {
                let dirs = c.library.artworkDirectories
                enqueueDriveFrameCleanup {
                    for id in removedIDs { DriveFrameCache.removeSource(.remote(driveID: id), in: dirs) }
                }
            }
            publishWebDAVServers()
        }
        if p.smbShares != old.smbShares {
            let kept = Set(p.smbShares.map(\.id))
            let removedIDs = old.smbShares.filter { !kept.contains($0.id) }.map(\.id)
            if !removedIDs.isEmpty {
                let dirs = c.library.artworkDirectories
                enqueueDriveFrameCleanup {
                    for id in removedIDs { DriveFrameCache.removeSource(.share(id), in: dirs) }
                }
            }
        }
        if p.driveFrameReading != old.driveFrameReading {
            let disabledIDs = p.driveFrameReading.compactMap { driveID, enabled -> String? in
                (!enabled && (old.driveFrameReading[driveID] ?? true)) ? driveID : nil
            }
            if !disabledIDs.isEmpty {
                let dirs = c.library.artworkDirectories
                enqueueDriveFrameCleanup {
                    for id in disabledIDs { DriveFrameCache.removeSource(.remote(driveID: id), in: dirs) }
                }
            }
        }
        if p.engine != old.engine { c.configuration.defaultEngine = p.engine }
        if p.hardwareDecoding != old.hardwareDecoding { c.configuration.hardwareDecoding = p.hardwareDecoding }
        if p.qualityPreset != old.qualityPreset { c.setVideoQuality(p.qualityPreset) }
        if p.pictureEffects != old.pictureEffects { c.commandRuntime?.videoService?.pictureEffects.apply(settings: p.pictureEffects) }
        if p.audioEffects != old.audioEffects { c.commandRuntime?.mediaService?.audioEffects.apply(settings: p.audioEffects) }
        if p.audioEffects.allowSystemSpatial != old.audioEffects.allowSystemSpatial { c.setSystemSpatialAudio(p.audioEffects.allowSystemSpatial) }
        if p.hdrNativeDisplay != old.hdrNativeDisplay { c.configuration.hdrNativeDisplay = p.hdrNativeDisplay; c.refreshHDRPresentation() }
        if p.mpvEDROutput != old.mpvEDROutput { c.configuration.mpvEDROutput = p.mpvEDROutput }
        if p.persistHistory != old.persistHistory {
            c.configuration.persistHistory = p.persistHistory
            c.remoteCacheHistoryDidChange(p.persistHistory)
            if !p.persistHistory {
                let dirs = c.library.artworkDirectories
                enqueueDriveFrameCleanup { DriveFrameCache.discardPendingFlush(in: dirs) }
            }
        }
        if p.persistHistory != old.persistHistory
            || p.onlinePosterMatching != old.onlinePosterMatching
            || p.onlinePosterNoticeVersion != old.onlinePosterNoticeVersion
            || p.driveFrameReading != old.driveFrameReading {
            session.syncDrivePicturePolicy(preferences: p)
        }
        if p.remoteCacheEnabled != old.remoteCacheEnabled || p.remoteCacheCapacity != old.remoteCacheCapacity {
            c.configureRemoteCache(enabled: p.remoteCacheEnabled, capacity: p.remoteCacheCapacity)
        }
        if p.autoReuseTranscripts != old.autoReuseTranscripts { c.configuration.autoReuseTranscripts = p.autoReuseTranscripts }
        if p.resumePlayback != old.resumePlayback { c.configuration.automaticallyResumeNetworkPlayback = p.resumePlayback }
        if p.livePreferModernCodec != old.livePreferModernCodec { c.configuration.liveRanking.preferModernCodec = p.livePreferModernCodec }
        if p.googleBrowserLogin != old.googleBrowserLogin { c.configuration.googleBrowserLogin = p.googleBrowserLogin }
        Self.applyWebVideoQuality(p, old: old, to: c)
        if p.httpProxy != old.httpProxy { applyProxy(to: c) }
        if p.autoSelectSubtitles != old.autoSelectSubtitles || p.subtitleLanguages != old.subtitleLanguages || p.audioLanguages != old.audioLanguages {
            applyTrackLanguages(to: c)
        }
        if p.audio != old.audio {
            c.setAudioSettings(p.audio); session.ui.audio = p.audio
            c.commandRuntime?.mediaService?.audioEffects.audioSettingsDidChange()
        }
        if p.subtitleStyle != old.subtitleStyle { c.setSubtitleStyle(p.subtitleStyle) }
        if p.translationCache != old.translationCache || p.translationLayoutKey != old.translationLayoutKey || p.glossary != old.glossary {
            applyTranslation(to: c)
        }
        if p.danmakuEnabled != old.danmakuEnabled { session.ui.danmakuEnabled = p.danmakuEnabled }
        if p.danmakuOpacity != old.danmakuOpacity { session.ui.danmakuOpacity = p.danmakuOpacity }
        if p.danmakuSpeed != old.danmakuSpeed { session.ui.danmakuSpeed = p.danmakuSpeed }
        if p.danmakuArea != old.danmakuArea { session.ui.danmakuArea = p.danmakuArea }
        if p.danmakuFontScale != old.danmakuFontScale { session.ui.danmakuFontScale = p.danmakuFontScale }
        if p.danmakuDensity != old.danmakuDensity { session.ui.danmakuDensity = p.danmakuDensity }
        if p.danmakuBlockList != old.danmakuBlockList { session.ui.danmakuFilter = FlayerDanmakuFilter(p.danmakuBlockList) }
        let mediaChanged = p.deinterlace != old.deinterlace || p.interpolation != old.interpolation
            || p.colorSettings != old.colorSettings || p.audioProcessing != old.audioProcessing
        if mediaChanged, session.hasMedia { applyMediaSettings() }
    }

    /// Captures values the player changed outside the settings window (volume, inspector audio/subtitle edits).
    func captureRuntimeState() {
        guard let session else { return }
        var p = value
        if p.rememberVolume { p.lastVolume = session.model.volume }
        p.audio = session.controller.currentAudioSettings
        p.subtitleStyle = session.model.subtitleStyle
        value = p
    }

    // MARK: Import / export / reset

    func export(to url: URL) throws {
        // The stack can change from the inspector, menus or the chain editor; export what is in use
        // (a custom chain has no preset id and exports as none).
        if let video = session?.controller.commandRuntime?.videoService?.preferences {
            let stack = video.preShadersEnabled ? video.preShaders : []
            value.shaderPresetID = stack.isEmpty ? nil : MPVShaderLibrary.presets.first { $0.shaderIDs == stack }?.id
        }
        var exported = value
        exported.rememberedLinkHosts = []
        exported.appUpdateLastCheck = nil
        exported.appUpdateLastAnnouncedVersion = nil
        let data = try encoded(exported)
        guard var portable = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CocoaError(.coderInvalidValue)
        }
        for key in FlayerPreferences.localBrowserAccountKeys { portable.removeValue(forKey: key) }
        try JSONSerialization.data(withJSONObject: portable, options: [.prettyPrinted, .sortedKeys]).write(to: url, options: .atomic)
    }

    func importFile(_ url: URL) throws {
        let data = try Data(contentsOf: url)
        var imported = try JSONDecoder().decode(FlayerPreferences.self, from: data)
        imported.mediaServers = MediaServerAccount.sanitizedForImport(imported.mediaServers)
        // Browser consent, choice and import history belong to this installation.
        imported.googleBrowserLoginEnabled = value.googleBrowserLoginEnabled
        imported.googleBrowserNoticeVersion = value.googleBrowserNoticeVersion
        imported.googleBrowserName = value.googleBrowserName
        imported.youtubeBrowserReadPaused = value.youtubeBrowserReadPaused
        imported.browserAccountLastRead = value.browserAccountLastRead
        imported.httpProxy = value.httpProxy
        // External-link approvals and update-check bookkeeping are local to this installation.
        imported.rememberedLinkHosts = value.rememberedLinkHosts
        imported.appUpdateLastCheck = value.appUpdateLastCheck
        imported.appUpdateLastAnnouncedVersion = value.appUpdateLastAnnouncedVersion
        replace(with: imported)
    }

    func reset() {
        var fresh = FlayerPreferences()
        fresh.appUpdateLastCheck = value.appUpdateLastCheck
        fresh.appUpdateLastAnnouncedVersion = value.appUpdateLastAnnouncedVersion
        fresh.pictureEffects.migrated = true        // defaults are authoritative: smart selection
        replace(with: fresh)
    }

    private func replace(with preferences: FlayerPreferences) {
        let old = value
        var preferences = preferences
        if !preferences.pictureEffects.migrated {
            // A file from before smart selection: its remembered preset is the pre-scaling chain the user had set up
            // (applying the file replaces that chain with the preset, or clears it). The post-scaling chain is left
            // alone by an import, so one that is enabled keeps running and keeps the mode custom.
            let post = session?.controller.commandRuntime?.videoService?.preferences
            let keepsPostChain = post.map { $0.postShadersEnabled && !$0.postShaders.isEmpty } ?? false
            // A preset id that no longer exists (a removed shader's preset) says nothing: it must not leave a dead custom chain.
            let preset = preferences.shaderPresetID.flatMap { id in MPVShaderLibrary.presets.first { $0.id == id } }
            if preset.map({ $0.id != MPVShaderLibrary.offPresetID }) ?? false || keepsPostChain {
                preferences.pictureEffects.mode = .custom
            } else {
                preferences.pictureEffects.mode = preset != nil ? .off : .smart
            }
            preferences.pictureEffects.migrated = true
        }
        var credentialDeletionFailed = false
        if FlayerUITestEnvironment.requested && self === Self.shared {
            // The isolated UI skips Keychain writes, so it can only publish bindings it already had.
            preferences.mediaServers = preferences.mediaServers.filter { account in
                old.mediaServers.contains { $0.sharesCredentialBinding(with: account) }
            }
        } else {
            let media = Self.reconcileMediaServerTokens(old: old.mediaServers, new: preferences.mediaServers, tokens: mediaServerTokens,
                                                        deviceID: old.mediaServerDeviceID, endSession: endMediaServerSession)
            preferences.mediaServers = media.servers
            credentialDeletionFailed = media.failures > 0
        }
        if !FlayerUITestEnvironment.requested {
            let webDAV = FlayerWebDAVServer.reconcile(old: old.webDAVServers, new: preferences.webDAVServers)
            preferences.webDAVServers = webDAV.servers
            credentialDeletionFailed = credentialDeletionFailed || webDAV.failures > 0
        }
        value = preferences
        if credentialDeletionFailed { lastApplyError = FL("无法从钥匙串删除登录凭据") }
        applyShaderPreset()
    }

    /// Clear credentials before publishing imported accounts. Only an existing binding to the same
    /// origin and user survives. End superseded sessions at their original addresses after deletion.
    static func reconcileMediaServerTokens(old: [MediaServerAccount], new: [MediaServerAccount],
                                           tokens: any MediaServerTokenStoring, deviceID: String,
                                           endSession: @escaping MediaServerSessionEnding = FlayerPreferencesStore.defaultEndMediaServerSession)
        -> (servers: [MediaServerAccount], failures: Int, ending: Task<Void, Never>?) {
        let previous = Dictionary(grouping: old, by: \.keychainAccount)
        let replacements = Dictionary(grouping: new, by: \.keychainAccount)
        var result = new
        var failures = 0
        var ended: [(MediaServerAccount, String)] = []
        var seen = Set<String>()
        for account in old + new where seen.insert(account.keychainAccount).inserted {
            let key = account.keychainAccount
            let oldAccounts = previous[key] ?? []
            let newAccounts = replacements[key] ?? []
            let original: MediaServerAccount? = oldAccounts.first.flatMap { first in
                guard oldAccounts.allSatisfy({ $0.hasValidStoredBaseURL && $0.sharesCredentialBinding(with: first) }) else { return nil }
                return first
            }
            if let original, !newAccounts.isEmpty,
               newAccounts.allSatisfy({ $0.sharesCredentialBinding(with: original) }) { continue }

            let token = original.flatMap { _ in try? tokens.token(for: key) }
            do {
                try tokens.setToken(nil, for: key)
                if let original, let token { ended.append((original, token)) }
            } catch {
                failures += 1
                result.removeAll { $0.keychainAccount == key || $0.id == original?.id }
                if let original { result.append(original) }
            }
        }
        guard !ended.isEmpty else { return (result, failures, nil) }
        let ending = Task {
            for (account, token) in ended {
                await endSession(account, token, deviceID)
            }
        }
        return (result, failures, ending)
    }

    /// Import and reset replace the whole setup, the pre-resize shader stack included. (Ordinary
    /// changes don't touch the stack: the video command service keeps it, see `attach`.)
    private func applyShaderPreset() {
        guard let video = session?.controller.commandRuntime?.videoService else { return }
        let preset = value.shaderPresetID.flatMap { id in MPVShaderLibrary.presets.first { $0.id == id } }
        Task { @MainActor in try? await video.setPreResizePreset(preset, userInitiated: false) }
    }

    func clearApplyError() { lastApplyError = nil }

    private func enqueueDriveFrameCleanup(_ work: @escaping @Sendable () -> Void) {
        let task = Task.detached(priority: .utility) { work() }
        driveFrameCleanupTasks.append(task)
        if driveFrameCleanupTasks.count > 16 {
            driveFrameCleanupTasks.removeFirst(driveFrameCleanupTasks.count - 16)
        }
    }

    // Testing hook: awaits pending off-main `drive-frames` removal tasks deterministically without sleeps.
    func drainDriveFrameCleanupForTesting() async {
        let tasks = driveFrameCleanupTasks
        driveFrameCleanupTasks.removeAll()
        for task in tasks { await task.value }
    }
}

private extension FlayerPreferences {
    var translationLayoutKey: String {
        "\(translatedPosition)|\(translatedScale)|\(translatedColorRGBA ?? 0)|\(translatedFontName ?? "")"
    }
}

/// Default-application registration for common media types (设为默认播放器).
enum FlayerDefaultPlayer {
    static let types: [UTType] = [.movie, .video, .mpeg4Movie, .quickTimeMovie, .avi, .mpeg2Video, .audio, .mp3, .mpeg4Audio, .wav, .aiff]
        + ["org.matroska.mkv", "org.webmproject.webm", "public.flac", "org.xiph.ogg-audio", "public.mpeg-2-transport-stream"]
            .compactMap { UTType($0) }

    static func isDefault() -> Bool {
        guard let mine = Bundle.main.bundleURL.standardizedFileURL as URL?, let video = NSWorkspace.shared.urlForApplication(toOpen: .movie) else { return false }
        return video.standardizedFileURL == mine
    }

    static func register() async -> [String] {
        var failures: [String] = []
        for type in types {
            do { try await NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpen: type) } catch {
                failures.append(type.localizedDescription ?? type.identifier)
            }
        }
        return failures
    }
}
