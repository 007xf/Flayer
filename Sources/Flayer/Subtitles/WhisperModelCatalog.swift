import Foundation

enum WhisperModelGroup: String, CaseIterable, Hashable, Sendable {
    case recommended, general, japanese, english, addOn

    var title: String {
        switch self {
        case .recommended: FL("推荐")
        case .general: FL("通用模型")
        case .japanese: FL("日语专用")
        case .english: FL("英语专用")
        case .addOn: FL("附加模型")
        }
    }
}

struct WhisperModelGroupItems: Identifiable, Equatable, Sendable {
    let group: WhisperModelGroup
    let entries: [WhisperModelEntry]
    var id: WhisperModelGroup { group }
}

/// One downloadable file of the Whisper model catalogue: a speech model or the voice-activity-detection (VAD) model.
/// Every value is a constant of the program; nothing about a file (name, size, hash, address) is ever taken from a server.
struct WhisperModelEntry: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable { case speech, vad }
    enum Languages: Equatable, Sendable {
        case multilingual
        case specific([String])
        case independent
    }

    /// Stable id, the file name without its `.bin` extension.
    let id: String
    let kind: Kind
    /// The file name inside the models folder.
    let fileName: String
    /// The filename served by the publisher (which may differ from the local name).
    var remoteFileName: String { url.lastPathComponent }
    let bytes: Int64
    /// Lower-case hexadecimal SHA-256 of the whole file.
    let sha256: String
    let url: URL
    let isRecommended: Bool
    let publisher: String
    let repository: String
    let licenceIdentifier: String
    let group: WhisperModelGroup
    let languages: Languages
    /// Supported whisper-cli DTW preset for this model architecture, when one exists.
    let dtwPreset: String?
    /// The simplified-Chinese source texts of the display name and of the one-line description (looked up through FL).
    private let nameKey: @Sendable () -> String
    private let hintKey: @Sendable () -> String

    init(id: String, kind: Kind, fileName: String, bytes: Int64, sha256: String, url: URL, isRecommended: Bool = false,
         publisher: String = "", repository: String? = nil, licenceIdentifier: String = "",
         group: WhisperModelGroup = .general, languages: Languages = .multilingual, dtwPreset: String? = nil,
         name: @escaping @Sendable () -> String, hint: @escaping @Sendable () -> String) {
        self.id = id; self.kind = kind; self.fileName = fileName; self.bytes = bytes; self.sha256 = sha256; self.url = url
        self.isRecommended = isRecommended
        self.publisher = publisher
        self.repository = repository ?? url.path.split(separator: "/").prefix(2).joined(separator: "/")
        self.licenceIdentifier = licenceIdentifier
        self.group = group
        self.languages = languages
        self.dtwPreset = dtwPreset
        self.nameKey = name
        self.hintKey = hint
    }

    /// The name the interface shows ("small 量化版"), in the language in use.
    var displayName: String { nameKey() }
    /// One line on what the choice means (speed, accuracy, size), in the language in use.
    var hint: String { hintKey() }
    /// The host the file is fetched from, for the consent text.
    var sourceHost: String { url.host ?? "" }
    /// The address the consent text shows: host and repository path, without the file.
    var sourceDescription: String { sourceHost + "/" + repository }

    static func == (lhs: WhisperModelEntry, rhs: WhisperModelEntry) -> Bool {
        lhs.id == rhs.id && lhs.kind == rhs.kind && lhs.fileName == rhs.fileName && lhs.bytes == rhs.bytes && lhs.sha256 == rhs.sha256
            && lhs.url == rhs.url && lhs.isRecommended == rhs.isRecommended
            && lhs.publisher == rhs.publisher && lhs.repository == rhs.repository && lhs.licenceIdentifier == rhs.licenceIdentifier
            && lhs.group == rhs.group && lhs.languages == rhs.languages && lhs.dtwPreset == rhs.dtwPreset
    }
}

/// The fixed list of the models Flayer can download, with their sizes and SHA-256 (the repository's LFS object ids, read from the
/// Hugging Face API; the files were not downloaded to compute them).
enum WhisperModelCatalog {
    private enum Repository: String, CaseIterable {
        case whisper = "ggerganov/whisper.cpp"
        case vad = "ggml-org/whisper-vad"
        case kotoba = "kotoba-tech/kotoba-whisper-v2.0-ggml"
        case kotobaBilingual = "kotoba-tech/kotoba-whisper-bilingual-v1.0-ggml"
        case distilV3 = "distil-whisper/distil-large-v3-ggml"
        case distilV35 = "distil-whisper/distil-large-v3.5-ggml"

        var publisher: String {
            switch self {
            case .whisper: "ggerganov"
            case .vad: "ggml-org"
            case .kotoba, .kotobaBilingual: "Kotoba Technologies"
            case .distilV3, .distilV35: "Hugging Face"
            }
        }
        var licenceIdentifier: String {
            switch self {
            case .kotoba, .kotobaBilingual: "apache-2.0"
            default: "mit"
            }
        }
        var prefix: String { "https://huggingface.co/" + rawValue + "/resolve/main/" }
    }

    static let allowedRepositoryPrefixes = Set(Repository.allCases.map(\.prefix))

    private static func speech(_ file: String, bytes: Int64, sha256: String, dtw: String, recommended: Bool = false,
                               name: @escaping @Sendable () -> String, hint: @escaping @Sendable () -> String) -> WhisperModelEntry {
        entry(file, repository: .whisper, kind: .speech, bytes: bytes, sha256: sha256, group: recommended ? .recommended : .general,
              languages: .multilingual, dtw: dtw, name: name, hint: hint)
    }

    private static func entry(_ file: String, remote: String? = nil, repository: Repository, kind: WhisperModelEntry.Kind,
                              bytes: Int64, sha256: String, group: WhisperModelGroup, languages: WhisperModelEntry.Languages,
                              dtw: String? = nil, name: (@Sendable () -> String)? = nil,
                              hint: @escaping @Sendable () -> String) -> WhisperModelEntry {
        WhisperModelEntry(id: String(file.dropLast(4)), kind: kind, fileName: file, bytes: bytes, sha256: sha256,
                          url: URL(string: repository.prefix + (remote ?? file))!, isRecommended: group == .recommended,
                          publisher: repository.publisher, repository: repository.rawValue, licenceIdentifier: repository.licenceIdentifier,
                          group: group, languages: languages, dtwPreset: dtw, name: name ?? { String(file.dropLast(4)) }, hint: hint)
    }

    private static func official(_ file: String, bytes: Int64, sha256: String, dtw: String) -> WhisperModelEntry {
        entry(file, repository: .whisper, kind: .speech, bytes: bytes, sha256: sha256, group: .general,
              languages: .multilingual, dtw: dtw, hint: { FL("多语言语音识别模型。") })
    }

    static let entries: [WhisperModelEntry] = [
        speech("ggml-small-q5_1.bin", bytes: 190_085_487, sha256: "ae85e4a935d7a567bd102fe55afc16bb595bdb618e11b2fc7591bc08120411bb", dtw: "small", recommended: true,
               name: { FL("small 量化版") }, hint: { FL("速度和准确度均衡，适合大多数视频。") }),
        speech("ggml-large-v3-turbo-q5_0.bin", bytes: 574_041_195, sha256: "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2", dtw: "large.v3.turbo",
               name: { FL("large-v3-turbo 量化版 q5_0") }, hint: { FL("更准确，文件更大，转写更慢。") }),
        speech("ggml-large-v3-turbo-q8_0.bin", bytes: 874_188_075, sha256: "317eb69c11673c9de1e1f0d459b253999804ec71ac4c23c17ecf5fbe24e259a1", dtw: "large.v3.turbo",
               name: { FL("large-v3-turbo 量化版 q8_0") }, hint: { FL("比 q5_0 更接近原始精度，占用更多磁盘空间和内存。") }),
        speech("ggml-large-v3-turbo.bin", bytes: 1_624_555_275, sha256: "1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69", dtw: "large.v3.turbo",
               name: { FL("large-v3-turbo 完整精度") }, hint: { FL("最准确，文件最大。") }),
        speech("ggml-medium-q5_0.bin", bytes: 539_212_467, sha256: "19fea4b380c3a618ec4723c3eef2eb785ffba0d0538cf43f8f235e7b3b34220f", dtw: "medium",
               name: { FL("medium 量化版") }, hint: { FL("准确度介于 small 和 large-v3-turbo 之间。") }),
        speech("ggml-base-q5_1.bin", bytes: 59_707_625, sha256: "422f1ae452ade6f30a004d7e5c6a43195e4433bc370bf23fac9cc591f01a8898", dtw: "base",
               name: { FL("base 量化版") }, hint: { FL("很快，准确度一般。") }),
        speech("ggml-tiny-q5_1.bin", bytes: 32_152_673, sha256: "818710568da3ca15689e31a743197b520007872ff9576237bda97bd1b469c3d7", dtw: "tiny",
               name: { FL("tiny 量化版") }, hint: { FL("最快、最小，准确度最低。") }),
        official("ggml-large-v3-q5_0.bin", bytes: 1_081_140_203, sha256: "d75795ecff3f83b5faa89d1900604ad8c780abd5739fae406de19f23ecd98ad1", dtw: "large.v3"),
        official("ggml-large-v3.bin", bytes: 3_095_033_483, sha256: "64d182b440b98d5203c4f9bd541544d84c605196c4f7b845dfa11fb23594d1e2", dtw: "large.v3"),
        official("ggml-large-v2-q5_0.bin", bytes: 1_080_732_091, sha256: "3a214837221e4530dbc1fe8d734f302af393eb30bd0ed046042ebf4baf70f6f2", dtw: "large.v2"),
        official("ggml-medium-q8_0.bin", bytes: 823_369_779, sha256: "42a1ffcbe4167d224232443396968db4d02d4e8e87e213d3ee2e03095dea6502", dtw: "medium"),
        official("ggml-medium.bin", bytes: 1_533_763_059, sha256: "6c14d5adee5f86394037b4e4e8b59f1673b6cee10e3cf0b11bbdbee79c156208", dtw: "medium"),
        official("ggml-small-q8_0.bin", bytes: 264_464_607, sha256: "49c8fb02b65e6049d5fa6c04f81f53b867b5ec9540406812c643f177317f779f", dtw: "small"),
        official("ggml-small.bin", bytes: 487_601_967, sha256: "1be3a9b2063867b937e64e2ec7483364a79917e157fa98c5d94b5c1fffea987b", dtw: "small"),
        official("ggml-base-q8_0.bin", bytes: 81_768_585, sha256: "c577b9a86e7e048a0b7eada054f4dd79a56bbfa911fbdacf900ac5b567cbb7d9", dtw: "base"),
        official("ggml-tiny-q8_0.bin", bytes: 43_537_433, sha256: "c2085835d3f50733e2ff6e4b41ae8a2b8d8110461e18821b09a15c40c42d1cca", dtw: "tiny"),
        entry("ggml-kotoba-whisper-v2.0-q5_0.bin", repository: .kotoba, kind: .speech,
              bytes: 537_819_875, sha256: "4a3b92192b5d3578ff854a5876213e2e27af0c2d357492c2d14271e82c303658",
              group: .japanese, languages: .specific(["ja"]), hint: { FL("适合日语语音。") }),
        entry("ggml-kotoba-whisper-v2.0.bin", repository: .kotoba, kind: .speech,
              bytes: 1_519_521_155, sha256: "eff70a8a236e731abba774ba71e1f6d0fce53302137208c32207e694e0bf4546",
              group: .japanese, languages: .specific(["ja"]), hint: { FL("适合日语语音。") }),
        entry("ggml-kotoba-whisper-bilingual-v1.0-q5_0.bin", repository: .kotobaBilingual, kind: .speech,
              bytes: 537_819_875, sha256: "65de0341be6b793babdfb17b7744ede6a792e8c9f872084d387608e78b500f69",
              group: .japanese, languages: .specific(["ja", "en"]), hint: { FL("适合日语和英语语音。") }),
        entry("ggml-distil-large-v3.bin", repository: .distilV3, kind: .speech,
              bytes: 1_519_521_155, sha256: "2883a11b90fb10ed592d826edeaee7d2929bf1ab985109fe9e1e7b4d2b69a298",
              group: .english, languages: .specific(["en"]), hint: { FL("适合英语语音。") }),
        entry("ggml-distil-large-v3.5.bin", remote: "ggml-model.bin", repository: .distilV35, kind: .speech,
              bytes: 1_519_521_155, sha256: "ec2498919b498c5f6b00041adb45650124b3cd9f26f545fffa8f5d11c28dcf26",
              group: .english, languages: .specific(["en"]), hint: { FL("适合英语语音。") }),
    ]

    static let firstRunChoices = Array(entries.prefix(8))

    /// The VAD download offered when there is no usable installed or bundled model.
    static let vad = entry(WhisperModelLayout.vadModelName, repository: .vad, kind: .vad,
                           bytes: 885_098, sha256: "29940d98d42b91fbd05ce489f3ecf7c72f0a42f027e4875919a28fb4c04ea2cf",
                           group: .addOn, languages: .independent, name: { FL("语音检测模型") },
                           hint: { FL("语音检测模型能让转写跳过没有人声的片段。") })
    static let vadEntries = [
        vad,
        entry(WhisperModelLayout.newestVADModelName, repository: .vad, kind: .vad,
              bytes: 885_098, sha256: "2aa269b785eeb53a82983a20501ddf7c1d9c48e33ab63a41391ac6c9f7fb6987",
              group: .addOn, languages: .independent, name: { "Silero VAD v6.2.0" },
              hint: { FL("语音检测模型能让转写跳过没有人声的片段。") }),
    ]

    /// The recommended speech model (the default of the picker).
    static var recommended: WhisperModelEntry { entries.first(where: \.isRecommended) ?? entries[0] }

    /// Every file of the catalogue, speech models first, then the VAD models.
    static var allFiles: [WhisperModelEntry] { entries + vadEntries }

    static func groups(for entries: [WhisperModelEntry]) -> [WhisperModelGroupItems] {
        WhisperModelGroup.allCases.compactMap { group in
            let items = entries.filter { $0.group == group }
            return items.isEmpty ? nil : WhisperModelGroupItems(group: group, entries: items)
        }
    }

    /// The catalogue entry whose file has this name (the VAD entry as well), nil for a file the user put there.
    static func entry(forFileName name: String) -> WhisperModelEntry? {
        allFiles.first { $0.fileName == name }
    }

    /// Position of a file name in the catalogue order (speech models, then VAD), nil when it is not in the catalogue.
    static func order(ofFileName name: String) -> Int? {
        allFiles.firstIndex { $0.fileName == name }
    }

    // MARK: Hosts

    /// The hosts a Hugging Face file download may be redirected to: `huggingface.co`, `*.huggingface.co` and `*.hf.co`
    /// (the repository's file redirects go to its CDN under hf.co). Always over https, on the default port, without credentials.
    static func isAllowedDownloadHost(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, let host = url.host?.lowercased(), !host.isEmpty else { return false }
        return host == "huggingface.co" || host.hasSuffix(".huggingface.co") || host.hasSuffix(".hf.co")
    }

    // MARK: Sizes

    /// A size the way the interface writes it ("190.1 MB"), through the application's own byte formatting.
    static func sizeText(_ bytes: Int64) -> String { FlayerFileFacts.size(bytes) }
}
