import Foundation

/// One downloadable file of the Whisper model catalogue: a speech model or the voice-activity-detection (VAD) model.
/// Every value is a constant of the program; nothing about a file (name, size, hash, address) is ever taken from a server.
struct WhisperModelEntry: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable { case speech, vad }

    /// Stable id, the file name without its `.bin` extension.
    let id: String
    let kind: Kind
    /// The file name inside the models folder.
    let fileName: String
    let bytes: Int64
    /// Lower-case hexadecimal SHA-256 of the whole file.
    let sha256: String
    let url: URL
    let isRecommended: Bool
    /// The simplified-Chinese source texts of the display name and of the one-line description (looked up through FL).
    private let nameKey: @Sendable () -> String
    private let hintKey: @Sendable () -> String

    init(id: String, kind: Kind, fileName: String, bytes: Int64, sha256: String, url: URL, isRecommended: Bool = false,
         name: @escaping @Sendable () -> String, hint: @escaping @Sendable () -> String) {
        self.id = id; self.kind = kind; self.fileName = fileName; self.bytes = bytes; self.sha256 = sha256; self.url = url
        self.isRecommended = isRecommended; self.nameKey = name; self.hintKey = hint
    }

    /// The name the interface shows ("small 量化版"), in the language in use.
    var displayName: String { nameKey() }
    /// One line on what the choice means (speed, accuracy, size), in the language in use.
    var hint: String { hintKey() }
    /// The host the file is fetched from, for the consent text.
    var sourceHost: String { url.host ?? "" }
    /// The address the consent text shows: host and repository path, without the file.
    var sourceDescription: String {
        let parts = url.path.split(separator: "/").prefix(2)
        return sourceHost + "/" + parts.joined(separator: "/")
    }

    static func == (lhs: WhisperModelEntry, rhs: WhisperModelEntry) -> Bool {
        lhs.id == rhs.id && lhs.kind == rhs.kind && lhs.fileName == rhs.fileName && lhs.bytes == rhs.bytes && lhs.sha256 == rhs.sha256
            && lhs.url == rhs.url && lhs.isRecommended == rhs.isRecommended
    }
}

/// The fixed list of the models Flayer can download, with their sizes and SHA-256 (the repository's LFS object ids, read from the
/// Hugging Face API; the files were not downloaded to compute them). The order is the order of every list and picker: the
/// recommended `small` first, then `large-v3-turbo` in its three forms, `medium`, `base`, `tiny`.
enum WhisperModelCatalog {
    static let modelRepository = "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/"
    static let vadRepository = "https://huggingface.co/ggml-org/whisper-vad/resolve/main/"

    private static func speech(_ file: String, bytes: Int64, sha256: String, recommended: Bool = false,
                               name: @escaping @Sendable () -> String, hint: @escaping @Sendable () -> String) -> WhisperModelEntry {
        WhisperModelEntry(id: String(file.dropLast(4)), kind: .speech, fileName: file, bytes: bytes, sha256: sha256,
                          url: URL(string: modelRepository + file)!, isRecommended: recommended, name: name, hint: hint)
    }

    static let entries: [WhisperModelEntry] = [
        speech("ggml-small-q5_1.bin", bytes: 190_085_487, sha256: "ae85e4a935d7a567bd102fe55afc16bb595bdb618e11b2fc7591bc08120411bb", recommended: true,
               name: { FL("small 量化版") }, hint: { FL("速度和准确度均衡，适合大多数视频。") }),
        speech("ggml-large-v3-turbo-q5_0.bin", bytes: 574_041_195, sha256: "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2",
               name: { FL("large-v3-turbo 量化版 q5_0") }, hint: { FL("更准确，文件更大，转写更慢。") }),
        speech("ggml-large-v3-turbo-q8_0.bin", bytes: 874_188_075, sha256: "317eb69c11673c9de1e1f0d459b253999804ec71ac4c23c17ecf5fbe24e259a1",
               name: { FL("large-v3-turbo 量化版 q8_0") }, hint: { FL("比 q5_0 更接近原始精度，占用更多磁盘空间和内存。") }),
        speech("ggml-large-v3-turbo.bin", bytes: 1_624_555_275, sha256: "1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69",
               name: { FL("large-v3-turbo 完整精度") }, hint: { FL("最准确，文件最大。") }),
        speech("ggml-medium-q5_0.bin", bytes: 539_212_467, sha256: "19fea4b380c3a618ec4723c3eef2eb785ffba0d0538cf43f8f235e7b3b34220f",
               name: { FL("medium 量化版") }, hint: { FL("准确度介于 small 和 large-v3-turbo 之间。") }),
        speech("ggml-base-q5_1.bin", bytes: 59_707_625, sha256: "422f1ae452ade6f30a004d7e5c6a43195e4433bc370bf23fac9cc591f01a8898",
               name: { FL("base 量化版") }, hint: { FL("很快，准确度一般。") }),
        speech("ggml-tiny-q5_1.bin", bytes: 32_152_673, sha256: "818710568da3ca15689e31a743197b520007872ff9576237bda97bd1b469c3d7",
               name: { FL("tiny 量化版") }, hint: { FL("最快、最小，准确度最低。") }),
    ]

    /// The voice-activity-detection model whisper-cli takes with `--vad --vad-model`.
    static let vad = WhisperModelEntry(
        id: "ggml-silero-v5.1.2", kind: .vad, fileName: WhisperModelLayout.vadModelName, bytes: 885_098,
        sha256: "29940d98d42b91fbd05ce489f3ecf7c72f0a42f027e4875919a28fb4c04ea2cf",
        url: URL(string: vadRepository + WhisperModelLayout.vadModelName)!,
        name: { FL("语音检测模型") }, hint: { FL("语音检测模型能让转写跳过没有人声的片段。") })

    /// The recommended speech model (the default of the picker).
    static var recommended: WhisperModelEntry { entries.first(where: \.isRecommended) ?? entries[0] }

    /// Every file of the catalogue, speech models first, then the VAD model.
    static var allFiles: [WhisperModelEntry] { entries + [vad] }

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
