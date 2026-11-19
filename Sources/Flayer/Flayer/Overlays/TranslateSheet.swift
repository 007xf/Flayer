import SwiftUI
import Translation

private final class TranslateFormState: ObservableObject {
    @Published var engine: FlayerTranslationEngine = .apple
    @Published var mode: FlayerTranslationMode = .bilingual
    @Published var sourceLanguage = "en"
    @Published var targetLanguage = "zh-Hans"
    @Published var trackRaw: String?
    @Published var fileURL: URL?
    @Published var endpoint = ""
    @Published var token = DeepLXTokenInput()
    @Published var appleStatus: FlayerAppleLanguageStatus?
    @Published var testing = false
    @Published var message: String?
}

/// Subtitle translation workflow: source, engine, languages, mode, progress.
struct TranslateSheet: View {
    let session: FlayerSession
    @StateObject private var form = TranslateFormState()
    @AppStorage("flayer.translate.deeplxEndpoint") private var savedEndpoint = ""
    @AppStorage("flayer.translate.target") private var savedTarget = "zh-Hans"
    @AppStorage("flayer.translate.engine") private var savedEngine = "apple"
    @Environment(\.flayerTextScale) private var textScale
    @Environment(\.flayerChromeBounds) private var chromeBounds

    /// Snapshot only: the engine the next sheet opens with, instead of the stored one. Read once.
    static let snapshotEngine = SnapshotEngineOverride()
    private let languages: [(String, String)] = [
        ("auto", FL("自动检测")), ("en", FL("英语")), ("ja", FL("日语")), ("ko", FL("韩语")), ("zh-Hans", "简体中文"),  // l10n-ignore
        ("zh-Hant", "繁体中文"), ("fr", FL("法语")), ("de", FL("德语")), ("es", FL("西班牙语")), ("ru", FL("俄语")),  // l10n-ignore
        ("pt", FL("葡萄牙语")), ("it", FL("意大利语")), ("th", FL("泰语")), ("vi", FL("越南语")),
    ]

    var body: some View {
        let model = session.model
        let tracks = model.tracks.filter { $0.id.kind == .subtitle && $0.codec.map { !["hdmv_pgs_subtitle", "dvd_subtitle", "pgs", "vobsub"].contains($0.lowercased()) } ?? true }
        GeometryReader { proxy in
            let isMini = session.ui.isMiniMode
            let offeredWidth = proxy.size.width > 0 ? proxy.size.width : nil
            let sheetWidth = TranslateSheetLayout.preferredWidth(windowWidth: offeredWidth, textScale: textScale, isMiniMode: isMini)
            let activeJob = model.translationJobs.last.flatMap { isActive($0) || isRecent($0) ? $0 : nil }
            let inspectorWidth = session.ui.inspectorVisible ? FlayerMetrics.inspectorWidth(scale: textScale) : 0
            let bounds = TranslateSheetLayout.verticalBounds(windowWidth: offeredWidth ?? sheetWidth,
                                                             windowHeight: proxy.size.height,
                                                             hasMedia: session.hasMedia,
                                                             isMiniMode: isMini,
                                                             inspectorWidth: inspectorWidth,
                                                             chromeBounds: chromeBounds)
            let scrollMode = TranslateSheetLayout.scrollMode(bounds: bounds, sheetWidth: sheetWidth,
                                                             hasActiveJob: activeJob != nil,
                                                             windowHeight: proxy.size.height,
                                                             textScale: textScale)
            TranslateSheetStageLayout(hasMedia: session.hasMedia, isMiniMode: isMini,
                                      inspectorWidth: inspectorWidth, chromeBounds: chromeBounds) {
                switch scrollMode {
                case .wholeSheet:
                    wholeScrollableSheet(width: sheetWidth, activeJob: activeJob, tracks: tracks)
                case .jobAndForm:
                    FlayerSheet(title: FL("翻译字幕"), symbol: "character.bubble", width: sheetWidth, onClose: { session.ui.overlay = .none }) {
                        TranslateCappedScroll {
                            VStack(alignment: .leading, spacing: FlayerSpace.lg) {
                                if let job = activeJob {
                                    JobView(job: job, session: session)
                                }
                                formAndMessage(tracks: tracks)
                            }
                        }
                        actionButtons(tracks: tracks)
                    }
                case .formOnly:
                    FlayerSheet(title: FL("翻译字幕"), symbol: "character.bubble", width: sheetWidth, onClose: { session.ui.overlay = .none }) {
                        if let job = activeJob {
                            JobView(job: job, session: session)
                        }
                        TranslateCappedScroll {
                            formAndMessage(tracks: tracks)
                        }
                        actionButtons(tracks: tracks)
                    }
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .onAppear { load(tracks) }
        .onChange(of: form.sourceLanguage) { refreshAppleStatus() }
        .onChange(of: form.targetLanguage) { refreshAppleStatus() }
        .onChange(of: form.engine) {
            if form.engine == .apple && form.sourceLanguage == "auto" { form.sourceLanguage = "en" }
            refreshAppleStatus()
        }
    }

    @ViewBuilder
    private func formAndMessage(tracks: [FlayerTrack]) -> some View {
        VStack(alignment: .leading, spacing: FlayerSpace.lg) {
            // One label column for the rows, as wide as the widest label of the language in use (G1), then the controls.
            FlayerForm(spacing: FlayerSpace.md, rowPadding: 0, minimumColumn: FlayerMetrics.formLabelWidth * max(textScale, 1)) {
                row(FL("源字幕")) {
                    Menu {
                        ForEach(tracks) { track in
                            Button(trackTitle(track)) { form.trackRaw = track.id.raw; form.fileURL = nil }
                        }
                        Divider()
                        Button(FL("选择字幕文件…")) { chooseFile() }
                    } label: {
                        FlayerPopupLabel(text: sourceLabel(tracks))
                    }
                    .menuStyle(.button).menuIndicator(.hidden)
                    .buttonStyle(FlayerPressStyle(focusShape: .rounded(FlayerRadius.control))).focusEffectDisabled()
                    .fixedSize()
                }
                row(FL("翻译引擎")) {
                    FlayerFittingSegmented(label: FL("翻译引擎"), selection: $form.engine, items: [
                        FlayerSegmentItem(value: FlayerTranslationEngine.apple, title: FL("Apple 翻译"), symbol: "apple.logo"),
                        FlayerSegmentItem(value: FlayerTranslationEngine.deepLX, title: "DeepLX", symbol: "server.rack"),
                        FlayerSegmentItem(value: FlayerTranslationEngine.openAICompatible, title: FL("OpenAI 兼容接口"), symbol: "sparkles"),
                    ])
                }
                if form.engine == .openAICompatible {
                    // The service itself is set up in 设置 › 字幕翻译; the sheet shows which one a job would use, and where the text goes.
                    row("") {
                      VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                        if let summary = OpenAICompatiblePreferences.summary() {
                            Text(summary).flayerFont(.cardTitle).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1).truncationMode(.middle)
                        } else {
                            FlayerBalancedTitle(text: FL("还没有填写接口地址和模型名，请先在设置中填写。"), style: .cardCaption, leading: true)
                                .foregroundStyle(FlayerPalette.warning)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        FlayerBalancedTitle(text: FL("翻译时，字幕文本会发送到你填写的接口。API Key 保存在钥匙串里，不会写入配置文件或日志。"),
                                            style: .cardCaption, leading: true)
                            .foregroundStyle(FlayerPalette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        FlayerPillButton(title: FL("打开设置"), style: .secondary, size: .compact) { session.onShowSettings?(.translation) }
                            .fixedSize()
                      }
                    }
                }
                if form.engine == .deepLX {
                    // The fields stand in the control column, under the engine choice.
                    row("") {
                      VStack(alignment: .leading, spacing: FlayerSpace.sm) {
                        FlayerTextField(placeholder: FL("DeepLX 地址，例如 https://your-host/translate"), text: endpointField, symbol: "network")
                        FlayerTextField(placeholder: FL("访问 Token（可选，保存在钥匙串）"), text: $form.token.deepLXTokenText(for: form.endpoint), symbol: "key", secure: true)
                        HStack {
                            FlayerPillButton(title: form.testing ? FL("测试中…") : FL("测试连接"), style: .secondary, size: .compact,
                                             isEnabled: !form.endpoint.isEmpty && !form.testing) { testDeepLX() }
                                .fixedSize()
                            FlayerBalancedTitle(text: FL("仅连接你填写的服务，不内置公共服务器。"), style: .cardCaption, leading: true)
                                .foregroundStyle(FlayerPalette.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                      }
                    }
                }
                row(FL("语言")) {
                    HStack(spacing: FlayerSpace.sm) {
                        languageMenu($form.sourceLanguage, allowAuto: form.engine != .apple)
                        Image(systemName: "arrow.right").foregroundStyle(FlayerPalette.textTertiary)
                        languageMenu($form.targetLanguage, allowAuto: false)
                    }
                }
                if form.engine == .apple, let status = form.appleStatus {
                    FlayerStatusNotice(symbol: status == .installed ? "checkmark.circle.fill" : status == .downloadable ? "arrow.down.circle" : "exclamationmark.triangle.fill",
                                       tint: status == .installed ? FlayerPalette.success : status == .downloadable ? FlayerPalette.info : FlayerPalette.warning,
                                       text: statusText(status))
                }
                row(FL("输出")) {
                    FlayerFittingSegmented(label: FL("输出"), selection: $form.mode, items: [
                        FlayerSegmentItem(value: FlayerTranslationMode.bilingual, title: FL("双语（原文+译文）")),
                        FlayerSegmentItem(value: FlayerTranslationMode.translatedOnly, title: FL("仅译文")),
                    ])
                }
                FlayerBalancedTitle(text: FL("译文保留原字幕的时间轴与样式，生成新文件，不会覆盖原字幕。完成后自动加载。"),
                                    style: .cardCaption, leading: true)
                    .foregroundStyle(FlayerPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let message = form.message ?? session.ui.appleTranslationMessage {
                FlayerStatusNotice(symbol: "exclamationmark.triangle.fill", tint: FlayerPalette.warning, text: message)
            }
        }
    }

    // MARK: - Pieces

    private func wholeScrollableSheet(width: CGFloat, activeJob: FlayerTranslationJob?, tracks: [FlayerTrack]) -> some View {
        TranslateCappedScroll {
            VStack(alignment: .leading, spacing: FlayerSpace.md) {
                HStack(spacing: FlayerSpace.sm) {
                    Image(systemName: "character.bubble")
                        .flayerFont(size: FlayerMetrics.sheetTitleGlyph, weight: .semibold)
                        .foregroundStyle(FlayerPalette.accent)
                    Text(FL("翻译字幕"))
                        .flayerFont(.sectionTitle)
                        .foregroundStyle(FlayerPalette.textPrimary)
                    Spacer()
                    FlayerIconButton(symbol: "xmark", label: FL("关闭", context: "close"),
                                     size: FlayerMetrics.inspectorHeaderButton) { session.ui.overlay = .none }
                }
                if let job = activeJob {
                    JobView(job: job, session: session)
                }
                formAndMessage(tracks: tracks)
                actionButtons(tracks: tracks)
            }
            .padding(FlayerSpace.lg)
            .frame(width: width, alignment: .leading)
        }
        .frame(width: width)
        .flayerGlass(.chrome, cornerRadius: FlayerRadius.panel, reading: true)
        .flayerShadow(.panel)
    }

    @ViewBuilder
    private func actionButtons(tracks: [FlayerTrack]) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: FlayerSpace.sm) {
                Spacer(minLength: 0)
                FlayerPillButton(title: FL("取消"), style: .secondary) { session.ui.overlay = .none }
                    .fixedSize(horizontal: true, vertical: false)
                FlayerPillButton(title: FL("开始翻译"), symbol: "sparkles", style: .prominent,
                                 isEnabled: canStart(tracks)) { start(tracks) }
                    .fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .trailing, spacing: FlayerSpace.sm) {
                FlayerPillButton(title: FL("开始翻译"), symbol: "sparkles", style: .prominent,
                                 isEnabled: canStart(tracks)) { start(tracks) }
                    .fixedSize(horizontal: true, vertical: false)
                FlayerPillButton(title: FL("取消"), style: .secondary) { session.ui.overlay = .none }
                    .fixedSize(horizontal: true, vertical: false)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .background(GeometryReader { proxy in
            Color.clear.preference(key: TranslateSheetButtonsFrameKey.self,
                                   value: proxy.frame(in: .named(FlayerChromeSpace.name)))
        })
    }

    private func row<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        // The control keeps the width of its content (the Chinese design); the layout gives it the rest of the row only as room.
        FlayerFormLabelRow(label: title, style: .cardCaption, controlSpacing: FlayerSpace.md) { content(); Spacer(minLength: 0) }
    }

    private func languageMenu(_ selection: Binding<String>, allowAuto: Bool) -> some View {
        FlayerChoiceMenu(label: FL("语言"), selection: selection,
                         items: languages.filter { allowAuto || $0.0 != "auto" }.map { ($0.0, $0.1) })
    }

    private func sourceLabel(_ tracks: [FlayerTrack]) -> String {
        if let file = form.fileURL { return file.lastPathComponent }
        if let raw = form.trackRaw, let track = tracks.first(where: { $0.id.raw == raw }) { return trackTitle(track) }
        return tracks.isEmpty ? FL("选择字幕文件…") : FL("选择字幕轨")
    }

    private func statusText(_ status: FlayerAppleLanguageStatus) -> String {
        switch status {
        case .installed: return FL("语言模型已安装，可离线翻译")
        case .downloadable: return FL("需要下载语言模型，开始时系统会请求下载")
        case .unsupported: return FL("Apple 翻译不支持这个语言组合，请改用 DeepLX")
        }
    }

    private func isActive(_ job: FlayerTranslationJob) -> Bool {
        if case .running = job.state { return true }
        if case .preparing = job.state { return true }
        return false
    }

    private func isRecent(_ job: FlayerTranslationJob) -> Bool {
        if case .finished = job.state { return true }
        if case .failed = job.state { return true }
        return false
    }

    // MARK: - Actions

    private func load(_ tracks: [FlayerTrack]) {
        form.endpoint = savedEndpoint
        refreshToken()
        form.targetLanguage = savedTarget
        form.engine = Self.snapshotEngine.take() ?? FlayerTranslationEngine(rawValue: savedEngine) ?? .apple
        // 设置 › 字幕翻译 › 输出方式 is the default for every new translation.
        form.mode = FlayerPreferencesStore.shared.value.translationMode
        form.trackRaw = session.model.selectedTracks[.subtitle]?.raw ?? tracks.first?.id.raw
        if let lang = tracks.first(where: { $0.id.raw == form.trackRaw })?.language, lang.count >= 2 {
            form.sourceLanguage = normalizedLanguage(lang)
        }
        refreshAppleStatus()
    }

    private func normalizedLanguage(_ code: String) -> String {
        let map = ["eng": "en", "jpn": "ja", "kor": "ko", "chi": "zh-Hans", "zho": "zh-Hans", "fre": "fr", "fra": "fr",
                   "ger": "de", "deu": "de", "spa": "es", "rus": "ru"]
        return map[code.lowercased()] ?? code
    }

    private func refreshAppleStatus() {
        guard form.engine == .apple else { form.appleStatus = nil; return }
        let source = form.sourceLanguage, target = form.targetLanguage
        Task { @MainActor in
            form.appleStatus = await session.controller.translationService.appleLanguageStatus(source: source, target: target)
        }
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = ["srt", "ass", "ssa", "vtt"].compactMap { .init(filenameExtension: $0) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        form.fileURL = url
        form.trackRaw = nil
    }

    private var endpointField: Binding<String> {
        Binding(get: { form.endpoint }, set: { address in
            guard form.endpoint != address else { return }
            form.endpoint = address
            form.message = nil
            form.token.updateAddress(address, service: session.controller.translationService)
        })
    }

    private func refreshToken() {
        form.token = DeepLXTokenInput(address: form.endpoint, service: session.controller.translationService)
    }

    private func saveDraftToken(account: String) throws {
        guard let draft = form.token.typedToken(for: form.endpoint) else { return }
        try session.controller.translationService.saveDeepLXToken(draft, account: account)
        refreshToken()
    }

    private func testDeepLX() {
        let address = form.endpoint
        guard let url = DeepLXConfiguration.validatedEndpoint(address), let account = DeepLXConfiguration.tokenAccount(for: url) else {
            form.message = FL("地址格式不正确")
            return
        }
        do { try saveDraftToken(account: account) }
        catch {
            form.message = FL("保存失败：\(FlayerTranslationController.flayerError(error).message)")
            return
        }
        form.testing = true
        form.message = nil
        Task { @MainActor in
            defer { form.testing = false }
            do {
                let service = session.controller.translationService
                try await service.testDeepLX(endpoint: url, tokenAccount: account)
                guard form.endpoint == address else { return }
                savedEndpoint = address
                form.message = nil
                session.ui.showOSD(FL("DeepLX 连接正常"), symbol: "checkmark.circle")
            } catch {
                guard form.endpoint == address else { return }
                form.message = FL("连接失败：\(FlayerTranslationController.flayerError(error).message)")
            }
        }
    }

    private func canStart(_ tracks: [FlayerTrack]) -> Bool {
        guard form.fileURL != nil || form.trackRaw != nil else { return false }
        if session.ui.appleTranslation != nil { return false }
        if form.engine == .deepLX { return !form.endpoint.isEmpty }
        if form.engine == .openAICompatible { return OpenAICompatiblePreferences.summary() != nil }
        return form.appleStatus != .unsupported && form.sourceLanguage != "auto"
    }

    private func start(_ tracks: [FlayerTrack]) {
        let service = session.controller.translationService
        savedTarget = form.targetLanguage
        savedEngine = form.engine.rawValue
        if form.engine == .deepLX {
            guard let url = DeepLXConfiguration.validatedEndpoint(form.endpoint), let account = DeepLXConfiguration.tokenAccount(for: url) else {
                form.message = FL("地址格式不正确")
                return
            }
            do { try saveDraftToken(account: account) }
            catch {
                form.message = FL("保存失败：\(FlayerTranslationController.flayerError(error).message)")
                return
            }
            service.configuration.deepLXEndpoint = url
            service.configuration.deepLXTokenAccount = account
            savedEndpoint = form.endpoint
            begin()
        } else if form.engine == .openAICompatible {
            // The address and model come from the preferences, the key from the Keychain, when the job starts.
            begin()
        } else if form.appleStatus == .installed, #available(macOS 26.0, *) {
            begin()
        } else if #available(macOS 15.0, *) {
            // The UI session (and any model download prompt) comes from .translationTask, which the overlay host runs.
            session.ui.appleTranslationMessage = nil
            session.ui.appleTranslation = AppleTranslationRequest(source: form.sourceLanguage, target: form.targetLanguage,
                                                                  trackRaw: form.fileURL == nil ? form.trackRaw : nil,
                                                                  fileURL: form.fileURL, mode: form.mode)
        } else {
            form.message = FL("Apple 翻译需要 macOS 15 或更高版本")
        }
    }

    private func begin() {
        let service = session.controller.translationService
        do {
            if let file = form.fileURL {
                _ = try service.startTranslation(source: file, sourceLanguage: form.sourceLanguage, targetLanguage: form.targetLanguage,
                                                 engine: form.engine, mode: form.mode)
            } else if let raw = form.trackRaw {
                _ = try service.startTranslation(track: FlayerTrackID(kind: .subtitle, raw: raw), sourceLanguage: form.sourceLanguage,
                                                 targetLanguage: form.targetLanguage, engine: form.engine, mode: form.mode)
            }
            form.message = nil
            session.ui.overlay = .none
            session.ui.showOSD(FL("开始翻译字幕，完成后会自动加载"), symbol: "character.bubble")
        } catch {
            form.message = FlayerTranslationController.flayerError(error).message
        }
    }
}

struct JobView: View {
    let job: FlayerTranslationJob
    let session: FlayerSession

    /// The count and, when cues were skipped, the note about them: side by side when both fit on one line, otherwise the note under the
    /// count without its leading dot (a dot at the start of a line of its own is an orphan).
    @ViewBuilder private var progressLines: some View {
        let count = FL("已翻译 \(job.completedSegments)/\(job.totalSegments)")
        // Cues whose translation failed keep their text; the job says which ones. A count of "effect subtitles" would be wrong for them.
        let failures = job.warnings.filter(SubtitleTranslationService.isFailedCuesWarning)
        let skipped = job.skippedCues > 0 && failures.isEmpty ? FL("· 跳过 \(job.skippedCues) 条特效字幕（保留原文）") : nil
        ViewThatFits(in: .horizontal) {
            HStack {
                Text(count).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                if let skipped { Text(skipped).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.warning) }
            }
            .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: FlayerSpace.xxs) {
                Text(count).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.textSecondary)
                if let skipped {
                    Text(Self.withoutLeadingDot(skipped)).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        ForEach(Array(failures.enumerated()), id: \.offset) { _, warning in
            Text(warning).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.warning).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The note without the dot and space that join it to the count on one line.
    static func withoutLeadingDot(_ text: String) -> String {
        var rest = Substring(text)
        while let first = rest.first, first == "·" || first.isWhitespace { rest = rest.dropFirst() }
        return String(rest)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: FlayerSpace.sm) {
            HStack {
                Text(job.sourceName).flayerFont(.cardTitle).foregroundStyle(FlayerPalette.textPrimary).lineLimit(1).truncationMode(.middle)
                    .help(job.sourceName)
                Spacer()
                switch job.state {
                case .running, .preparing:
                    FlayerPillButton(title: FL("取消"), style: .secondary, size: .compact) { session.controller.translationService.cancelTranslation(job.id) }
                case .finished:
                    FlayerBadge(text: FL("完成"), tone: .success)
                case .failed:
                    FlayerBadge(text: FL("失败"), tone: .live)
                case .cancelled:
                    FlayerBadge(text: FL("已取消"))
                }
            }
            ProgressView(value: Double(job.completedSegments), total: Double(max(job.totalSegments, 1)))
                .tint(FlayerPalette.accent)
            progressLines
            if case .failed(let error) = job.state {
                Text(error.message).flayerFont(.cardCaption).foregroundStyle(FlayerPalette.warning).fixedSize(horizontal: false, vertical: true)
                // A job writes its file only when it ends well: after a failure the subtitles are as they were.
                FlayerBalancedTitle(text: FL("没有保存译文，原字幕保持不变。"), style: .cardCaption, leading: true)
                    .foregroundStyle(FlayerPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(FlayerSpace.lg)
        .background(RoundedRectangle(cornerRadius: FlayerRadius.md, style: .continuous).fill(FlayerPalette.quietFill))
    }
}

/// Laid-out frame of the translate sheet's footer action buttons in `FlayerChromeSpace` (observed by layout tests).
struct TranslateSheetButtonsFrameKey: PreferenceKey {
    static let defaultValue: CGRect? = nil
    static func reduce(value: inout CGRect?, nextValue: () -> CGRect?) {
        if let next = nextValue() { value = next }
    }
}

/// Pure width, height-cap and vertical-placement rules of `TranslateSheet` (T-M2, T1).
enum TranslateSheetLayout {
    static let wideWidth: CGFloat = FlayerMetrics.paletteWidth
    static let compactJobScrollThreshold: CGFloat = 380
    static let minimumPinnedScrollHeight: CGFloat = 44

    enum ScrollMode: Equatable {
        case formOnly
        case jobAndForm
        case wholeSheet
    }

    struct VerticalBounds: Equatable {
        var topLimit: CGFloat
        var bottomLimit: CGFloat
        var maxHeight: CGFloat
    }

    /// Standard sheet width in Simplified Chinese and short-text languages; widens to `wideWidth` when the language's output
    /// segments, footer (more than two lines) or failed-job note (more than one line) outgrow the base sheet width (D3 / T-M2).
    static func preferredWidth(windowWidth: CGFloat? = nil, textScale: CGFloat = 1, isMiniMode: Bool = false) -> CGFloat {
        let base = FlayerMetrics.widened(FlayerMetrics.sheetWidth, scale: textScale)
        let wanted: CGFloat
        if FlayerL10n.current == .zhHans {
            wanted = base
        } else {
            let wide = FlayerMetrics.widened(wideWidth, scale: textScale)
            let labelFont = FlayerFit.nsFont(.cardCaption, scale: textScale)
            let labels = [FL("源字幕"), FL("翻译引擎"), FL("语言"), FL("输出")]
            let widestLabel = labels.map { FlayerFit.textWidth($0, font: labelFont) }.max() ?? 0
            let floorLabel = labels.map { FlayerFit.widestUnbreakable(in: $0, font: labelFont) }.max() ?? 0
            let innerBase = base - FlayerSpace.xl * 2
            let column = FlayerFormLayout.labelColumn(widest: widestLabel, floor: floorLabel, total: innerBase,
                                                      minimum: FlayerMetrics.formLabelWidth * max(textScale, 1), share: 0.4)
            let outputBar = FlayerFit.segmentedNaturalWidth(titles: [FL("双语（原文+译文）"), FL("仅译文")], style: .caption, scale: textScale) + FlayerSpace.md
            let outputFits = column + FlayerSpace.md + outputBar <= innerBase
            let footer = FL("译文保留原字幕的时间轴与样式，生成新文件，不会覆盖原字幕。完成后自动加载。")
            let footerFits = FlayerFit.titleBreak(footer, font: labelFont, width: innerBase).lines <= 2
            let statusNote = FL("没有保存译文，原字幕保持不变。")
            let statusFits = FlayerFit.titleBreak(statusNote, font: labelFont, width: innerBase - FlayerSpace.lg * 2).lines <= 1
            wanted = (outputFits && footerFits && statusFits) ? base : wide
        }
        if let windowWidth, windowWidth.isFinite, windowWidth > 0 {
            let inset = isMiniMode ? FlayerSpace.sm : FlayerSpace.chromeInset
            return min(wanted, max(windowWidth - inset * 2, 0))
        }
        return wanted
    }

    /// Space between the laid-out top chrome bottom edge and the laid-out transport bar top edge, with `FlayerSpace.lg` of clearance
    /// on each side and no minimum floor that could push the sheet over the chrome or off screen (T-M2, T1).
    static func verticalBounds(windowWidth: CGFloat, windowHeight: CGFloat, hasMedia: Bool,
                               isMiniMode: Bool = false, inspectorWidth: CGFloat = 0,
                               chromeBounds: FlayerChromeBounds = .init()) -> VerticalBounds {
        guard windowHeight.isFinite, windowHeight > 0 else {
            return VerticalBounds(topLimit: 0, bottomLimit: 0, maxHeight: 0)
        }
        if !hasMedia || isMiniMode {
            let margin = min(isMiniMode ? FlayerSpace.sm : FlayerSpace.lg, windowHeight * 0.25)
            let bottomLimit = max(windowHeight - margin, margin)
            return VerticalBounds(topLimit: margin, bottomLimit: bottomLimit, maxHeight: max(bottomLimit - margin, 0))
        }
        let topChrome = chromeBounds.topChromeMaxY ?? (FlayerMetrics.topBarTopInset + FlayerMetrics.topBarPillHeight)
        let transportTop: CGFloat
        if let measuredTransportMinY = chromeBounds.transportMinY {
            transportTop = measuredTransportMinY
        } else {
            let leftWidth = windowWidth - (inspectorWidth > 0 ? inspectorWidth + FlayerSpace.chromeInset : 0)
            let barAvailable = leftWidth - FlayerSpace.chromeInset * 2
            let tier = TransportBarView.Tier(width: barAvailable)
            let transportBar = tier == .compact
                ? (FlayerMetrics.transportScrubberHeight + FlayerSpace.gap + FlayerMetrics.iconButtonLarge + FlayerSpace.control * 2)
                : (FlayerMetrics.transportRowHeight + FlayerSpace.sm * 2)
            transportTop = windowHeight - transportBar - FlayerSpace.chromeInset
        }
        let topLimit = topChrome + FlayerSpace.lg
        let bottomLimit = transportTop - FlayerSpace.lg
        // Whole-window fallback: unreachable while FlayerMetrics.minimumWindow is 640 x 400 (a test pins that).
        if bottomLimit <= topLimit + FlayerMetrics.capsuleHeight {
            let margin = min(FlayerSpace.sm, windowHeight * 0.25)
            let fallbackBottom = max(windowHeight - margin, margin)
            return VerticalBounds(topLimit: margin, bottomLimit: fallbackBottom, maxHeight: max(fallbackBottom - margin, 0))
        }
        return VerticalBounds(topLimit: topLimit, bottomLimit: bottomLimit, maxHeight: max(bottomLimit - topLimit, 0))
    }

    /// Chooses whether only the form scrolls, job + form scroll together between fixed header and buttons, or the whole sheet
    /// scrolls when the fixed header and buttons cannot fit with a usable scroll viewport (T1).
    static func scrollMode(bounds: VerticalBounds, sheetWidth: CGFloat, hasActiveJob: Bool,
                           windowHeight: CGFloat, textScale: CGFloat = 1) -> ScrollMode {
        guard windowHeight.isFinite, windowHeight > 0 else { return .formOnly }
        let headerFont = FlayerFit.nsFont(.sectionTitle, scale: textScale)
        let headerLine = ceil(headerFont.ascender - headerFont.descender + headerFont.leading)
        let headerHeight = max(headerLine, FlayerMetrics.inspectorHeaderButton)
        let buttonFont = FlayerFit.nsFont(.cardTitle, scale: textScale)
        let buttonLine = ceil(buttonFont.ascender - buttonFont.descender + buttonFont.leading)
        let oneButtonHeight = max(FlayerMetrics.capsuleHeight, buttonLine + FlayerMetrics.capsuleVerticalPadding * 2)
        let cancelWidth = FlayerFit.textWidth(FL("取消"), font: buttonFont) + FlayerMetrics.capsulePadding * 2
        let startWidth = FlayerFit.textWidth(FL("开始翻译"), font: buttonFont)
            + FlayerMetrics.capsuleGlyph + FlayerMetrics.capsuleGap + FlayerMetrics.capsulePadding * 2
        let innerWidth = max(sheetWidth - FlayerSpace.xl * 2, 0)
        let buttonsHeight = (cancelWidth + FlayerSpace.sm + startWidth <= innerWidth)
            ? oneButtonHeight
            : (oneButtonHeight * 2 + FlayerSpace.sm)
        let fixedHeight = FlayerSpace.xl * 2 + headerHeight + FlayerSpace.lg * 2 + buttonsHeight
        if bounds.maxHeight < fixedHeight + minimumPinnedScrollHeight {
            return .wholeSheet
        }
        if hasActiveJob && bounds.maxHeight < compactJobScrollThreshold {
            return .jobAndForm
        }
        return .formOnly
    }

    /// Centred in the window while that keeps `bounds` clear; shifted into `[topLimit, bottomLimit - sheetHeight]` otherwise.
    static func sheetTop(sheetHeight: CGFloat, windowHeight: CGFloat, bounds: VerticalBounds) -> CGFloat {
        let ideal = (windowHeight - sheetHeight) / 2
        let maxTop = max(bounds.topLimit, bounds.bottomLimit - sheetHeight)
        return min(max(ideal, bounds.topLimit), maxTop)
    }
}

/// Natural-height form container that turns into a clipped vertical scroll region when the sheet reaches its height cap.
private struct TranslateCappedScroll<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        TranslateCappedScrollLayout {
            FlayerScrollView {
                content()
            }
        }
        .clipped()
    }
}

private struct TranslateCappedScrollLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let ideal = subview.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        guard let proposedHeight = proposal.height, proposedHeight.isFinite else {
            return ideal
        }
        return CGSize(width: ideal.width, height: min(ideal.height, max(proposedHeight, 0)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let subview = subviews.first else { return }
        subview.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
    }
}

/// Caps the sheet's height to the band between the top chrome and the transport bar and keeps it clear of both.
private struct TranslateSheetStageLayout: Layout {
    let hasMedia: Bool
    var isMiniMode: Bool = false
    var inspectorWidth: CGFloat = 0
    var chromeBounds: FlayerChromeBounds = .init()

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        guard let height = proposal.height, height.isFinite, height > 0 else {
            return subview.sizeThatFits(proposal)
        }
        let width = proposal.width ?? FlayerMetrics.sheetWidth
        let bounds = TranslateSheetLayout.verticalBounds(windowWidth: width, windowHeight: height, hasMedia: hasMedia,
                                                         isMiniMode: isMiniMode, inspectorWidth: inspectorWidth,
                                                         chromeBounds: chromeBounds)
        let sheetSize = subview.sizeThatFits(ProposedViewSize(width: proposal.width, height: bounds.maxHeight))
        return CGSize(width: sheetSize.width, height: height)
    }

    func placeSubviews(in rect: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let subview = subviews.first else { return }
        guard let proposedHeight = proposal.height, proposedHeight.isFinite, proposedHeight > 0,
              rect.height.isFinite, rect.height > 0 else {
            let size = subview.sizeThatFits(proposal)
            subview.place(at: rect.origin, anchor: .topLeading, proposal: ProposedViewSize(size))
            return
        }
        let windowWidth = proposal.width ?? rect.width
        let bounds = TranslateSheetLayout.verticalBounds(windowWidth: windowWidth, windowHeight: rect.height, hasMedia: hasMedia,
                                                         isMiniMode: isMiniMode, inspectorWidth: inspectorWidth,
                                                         chromeBounds: chromeBounds)
        let sheetSize = subview.sizeThatFits(ProposedViewSize(width: proposal.width, height: bounds.maxHeight))
        let top = TranslateSheetLayout.sheetTop(sheetHeight: sheetSize.height, windowHeight: rect.height, bounds: bounds)
        subview.place(at: CGPoint(x: rect.midX, y: rect.minY + top), anchor: .top,
                      proposal: ProposedViewSize(width: sheetSize.width, height: sheetSize.height))
    }
}

/// Snapshot hook of the translate sheet: a value that is read exactly once.
@MainActor
final class SnapshotEngineOverride {
    private var engine: FlayerTranslationEngine?
    func set(_ value: FlayerTranslationEngine?) { engine = value }
    func take() -> FlayerTranslationEngine? { defer { engine = nil }; return engine }
}
