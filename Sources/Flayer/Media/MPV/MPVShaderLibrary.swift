import Foundation
import CryptoKit

/// A `#define` a shader file exposes for adjustment. Resolving the shader with other values writes a
/// copy with only these lines rewritten; the bundled file stays untouched.
public struct MPVShaderTunable: Decodable, Equatable, Sendable {
    public let define: String
    /// The value in the bundled file.
    public let defaultValue: Double
    public let minimum: Double
    public let maximum: Double
    /// Chinese label (the catalog keeps source-language text; the interface translates it).
    public let label: String
    /// True for defines that hold an integer (`LIMIT_SOFT`): written without a decimal point.
    public let integer: Bool

    enum CodingKeys: String, CodingKey { case define, defaultValue = "default", minimum = "min", maximum = "max", label, integer }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        define = try c.decode(String.self, forKey: .define)
        defaultValue = try c.decode(Double.self, forKey: .defaultValue)
        minimum = try c.decode(Double.self, forKey: .minimum)
        maximum = try c.decode(Double.self, forKey: .maximum)
        label = try c.decode(String.self, forKey: .label)
        integer = try c.decodeIfPresent(Bool.self, forKey: .integer) ?? false
    }
}

/// The strength levels of the sharpening family. Each maps to `STRENGTH` and `LIMIT_MARGIN`; `LIMIT_SOFT`
/// stays at the file default. `original` switches the limiter off and is the unmodified MPC-HC result.
public enum ShaderSharpenLevel: String, CaseIterable, Codable, Sendable {
    case subtle, standard, strong, original

    public var strength: Double {
        switch self { case .subtle: return 0.1; case .standard: return 0.25; case .strong: return 0.5; case .original: return 1.0 }
    }
    public var limitMargin: Double {
        switch self { case .subtle: return 0.01; case .standard: return 0.03; case .strong: return 0.05; case .original: return -1 }
    }
    public var tunables: [String: Double] { ["STRENGTH": strength, "LIMIT_MARGIN": limitMargin] }
    public var title: String {
        switch self { case .subtle: return FL("轻微"); case .standard: return FL("标准"); case .strong: return FL("强"); case .original: return FL("原版") }
    }
    /// The level whose values the given tunables hold, if any.
    public static func matching(_ values: [String: Double]) -> ShaderSharpenLevel? {
        allCases.first { $0.tunables.allSatisfy { values[$0.key] == $0.value } }
    }
}

public struct MPVShaderDescriptor: Decodable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let resource: String
    public let kind: String
    public let license: String
    public let sha256: String
    /// SHA-256 of the file the port was derived from, when the catalog records it.
    public let sourceSHA256: String?
    /// Upstream commit of the original, for ports of third-party shaders.
    public let upstreamCommit: String?
    public let sourceURL: String?
    /// The bundled licence text file for the shader, or a note that the file's own header is the licence.
    public let licenseText: String?
    public let commit: String?
    /// Remarks the user should see next to the shader (cost, suitable material).
    public let limitations: [String]
    /// Technical remarks about the file; not shown in the interface.
    public let notes: [String]?
    /// What was changed from the upstream file, for patched copies.
    public let patches: [String]?
    public let unsupportedReason: String?
    /// Defines the user can adjust; the resolved file is a cache copy when a value differs from the default.
    public let tunables: [MPVShaderTunable]?
    /// True for the shaders that exist in both layers (a Metal source and a GLSL file): `local-metal-port`
    /// (compatibility pack), `mpc-hc-port` and `flayer-original`; all are listed in the "经典效果" (classic effects) group.
    /// `mpc-hc-derived` files are GLSL-only variants and are listed with the upscalers.
    public var isLocalPort: Bool { kind == "local-metal-port" || kind == "mpc-hc-port" || kind == "flayer-original" }
}

/// A shader the chain editor can add.
public struct MPVShaderChoice: Identifiable, Equatable, Sendable {
    public enum Group: String, CaseIterable, Sendable {
        // Raw values are source strings; `title` is what the interface shows.
        case quality = "放大与画质"  // l10n-ignore
        case classic = "经典效果"  // l10n-ignore
        case user = "我的着色器"  // l10n-ignore
        public var title: String { FlayerL10n.display(rawValue) }
    }
    public let id: String
    public let name: String
    public let group: Group
    /// Why the shader cannot run here; such shaders are listed but cannot be added.
    public let unavailableReason: String?
    /// Cost or suitability remark from the catalog, already in the interface language.
    public let note: String?
    /// True when the chain editor offers a sharpening level for this shader.
    public let hasLevels: Bool
    public init(id: String, name: String, group: Group, unavailableReason: String?, note: String? = nil, hasLevels: Bool = false) {
        self.id = id; self.name = name; self.group = group; self.unavailableReason = unavailableReason; self.note = note
        self.hasLevels = hasLevels
    }
}

/// User-shader files are real GLSL kernels. Bundled originals retain their source
/// and license text; local MSL ports are explicitly distinguished from upstream code.
public enum MPVShaderLibrary {
    private struct Catalog: Decodable { let ports: [MPVShaderDescriptor] }
    public static var bundledRoot: URL? {
        FlayerResources.bundle.url(forResource: "Resources", withExtension: nil)?.appendingPathComponent("MPVShaders", isDirectory: true)
    }
    /// Both catalogs, decoded once: the bundled files do not change while the app runs.
    public static var entries: [MPVShaderDescriptor] { catalogEntries }
    private static let catalogEntries: [MPVShaderDescriptor] = {
        guard let root = bundledRoot else { return [] }
        return ["01 着色器目录.json", "02 开源着色器来源.json"].flatMap { name -> [MPVShaderDescriptor] in  // l10n-ignore
            guard let data = try? Data(contentsOf: root.appendingPathComponent(name)),
                  let catalog = try? JSONDecoder().decode(Catalog.self, from: data) else { return [] }
            return catalog.ports
        }
    }()
    private static let entriesByID: [String: MPVShaderDescriptor] =
        Dictionary(catalogEntries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    /// The preset that clears the pre-resize chain.
    public static let offPresetID = "flayer.shaders.off"
    /// True when `id` names a bundled shader of this edition or a `.glsl` file in the user's shader folder.
    public static func isAvailable(_ id: String, userRoot: URL? = nil) -> Bool {
        if entriesByID[id] != nil { return true }
        guard isValidIdentifier(id) else { return false }
        return FileManager.default.fileExists(atPath: (userRoot ?? self.userRoot).appendingPathComponent(id + ".glsl").path)
    }
    /// Identifier of a bundled shader that is always resolvable, for diagnostics.
    public static var probeIdentifier: String { "invert" }
    public static var presets: [FlayerShaderPreset] {
        let all = allPresets
        guard !CompatibilityPack.shaderPortsInstalled else { return all }
        // Without the compatibility pack, presets that name a missing local port are not offered.
        let available = Set(entries.map(\.id))
        return all.filter { $0.shaderIDs.allSatisfy(available.contains) }
    }
    /// The three Anime4K chains are the official Fast-tier chains of the Mac/Linux templates: highlight
    /// clamp first, the AutoDownscalePre stages after the first upscaler, the S upscaler last. The presets
    /// add chroma prediction (`cflLite`) to each of them; picture-effect selection adds it on its own terms.
    public static func animeChainIDs(_ chain: PictureEffectAnimeChain) -> [String] {
        let tail = ["anime4kAutoDownscalePreX2", "anime4kAutoDownscalePreX4", "anime4kUpscaleS"]
        switch chain {
        case .c: return ["anime4kClamp", "anime4kUpscaleDenoiseM"] + tail
        case .a: return ["anime4kClamp", "anime4kRestoreM", "anime4kUpscaleM"] + tail
        case .b: return ["anime4kClamp", "anime4kRestoreSoftM", "anime4kUpscaleM"] + tail
        }
    }

    private static var allPresets: [FlayerShaderPreset] {
        [.init(id: offPresetID, name: FL("关闭着色器"), shaderIDs: []),
         .init(id: "flayer.shaders.fsrcnnx", name: FL("FSRCNNX 高画质放大"), shaderIDs: ["fsrcnnx8"]),
         .init(id: "flayer.shaders.ravu", name: FL("RAVU 轻量放大"), shaderIDs: ["ravuLiteR3"]),
         .init(id: "flayer.shaders.ssimUp", name: FL("SSimSuperRes 放大细化"), shaderIDs: ["ssimSuperRes"]),
         .init(id: "flayer.shaders.animeC", name: FL("动画 · 降噪放大（模式 C）"), shaderIDs: animeChainIDs(.c) + ["cflLite"]),
         .init(id: "flayer.shaders.animeA", name: FL("动画 · 修复锐化（模式 A）"), shaderIDs: animeChainIDs(.a) + ["cflLite"]),
         .init(id: "flayer.shaders.animeB", name: FL("动画 · 柔和修复（模式 B）"), shaderIDs: animeChainIDs(.b) + ["cflLite"]),
         .init(id: "flayer.shaders.sharpen", name: FL("锐化（防过冲）"), shaderIDs: ["sharpenComplex"]),
         .init(id: "flayer.shaders.sharpenOutput", name: FL("缩放后锐化（防过冲）"), shaderIDs: ["sharpenComplexOutput"]),
         .init(id: "flayer.shaders.denoiseLight", name: FL("降噪（轻）"), shaderIDs: ["nlmeansLightLQ"]),
         .init(id: "flayer.shaders.denoiseStrong", name: FL("降噪（强）"), shaderIDs: ["nlmeansLQ"]),
         .init(id: "flayer.shaders.ssimDown", name: FL("SSimDownscaler 感知缩小"), shaderIDs: ["ssimDownscaler"])]
    }

    /// `~/Library/Application Support/Flayer/Shaders`: `.glsl` files here are selectable by file name.
    public static var userRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Flayer/Shaders", isDirectory: true)
    }

    static func isValidIdentifier(_ identifier: String) -> Bool {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        return !identifier.isEmpty && identifier.utf8.count <= 128 && identifier.unicodeScalars.allSatisfy(safe.contains)
    }

    /// Bundled choices, read once: the catalog files do not change while the app runs.
    public static let bundledChoices: [MPVShaderChoice] = entries.map { entry in
        MPVShaderChoice(id: entry.id, name: classicNames[entry.id] ?? FlayerL10n.display(entry.name),
                        group: entry.isLocalPort ? .classic : .quality, unavailableReason: entry.unsupportedReason,
                        note: entry.limitations.isEmpty ? nil : entry.limitations.map(FlayerL10n.display).joined(separator: " "),
                        hasLevels: supportsSharpenLevels(entry.id))
    }

    /// Everything the chain editor offers: bundled shaders, then the user folder's `.glsl` files
    /// (named by file; files whose names are not valid identifiers or shadow a bundled shader are skipped).
    public static func choices(userRoot: URL? = nil) -> [MPVShaderChoice] {
        let bundled = bundledChoices
        let taken = Set(bundled.map(\.id))
        let files = (try? FileManager.default.contentsOfDirectory(at: userRoot ?? self.userRoot, includingPropertiesForKeys: nil)) ?? []
        let user = files.filter { $0.pathExtension == "glsl" }
            .map { $0.deletingPathExtension().lastPathComponent }
            .filter { isValidIdentifier($0) && !taken.contains($0) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { MPVShaderChoice(id: $0, name: $0, group: .user, unavailableReason: nil) }
        return bundled + user
    }

    public static func displayName(_ identifier: String) -> String {
        bundledChoices.first { $0.id == identifier }?.name ?? identifier
    }

    /// Chinese names for the classic shader ports (the catalog keeps the original English names).
    static let classicNames: [String: String] = [
        "adaptiveSharpenCAS": FL("自适应锐化（CAS 对比度）"), "adaptiveSharpen": FL("自适应锐化（3×3 + 25 点）"),
        "bt601To709": FL("BT.601 转 BT.709 矩阵"), "contour": FL("轮廓（边缘检测）"), "deinterlaceBlend": FL("去隔行（混合）"),
        "denoise": FL("降噪"), "displayLessThan16": FL("显示低于 16 的黑电平"), "edgeSharpenJimRo": FL("边缘锐化 v1.1（jim.ro）"),
        "edgeSharpen": FL("边缘锐化 v1.1"), "emboss": FL("浮雕"), "grayscale": FL("灰度"), "flipH": FL("水平翻转（区域）"),
        "invert": FL("反色"), "lcdAngle": FL("LCD 视角校正"), "letterbox": FL("遮幅"), "levels": FL("色阶（16-235 映射）"),
        "levels2": FL("色阶（仅标清）"), "maskBox": FL("遮挡框"), "nightVision": FL("夜视"), "procamp": FL("ProcAmp 画面调节"),
        "remap16_235": FL("重映射 16-235"), "sharpen": FL("锐化（3×3）"), "sharpenComplex": FL("复合锐化（jim.ro）"),
        "sharpenComplex2": FL("复合锐化 2"), "sharpenFlou": FL("柔化锐化（jim.ro）"), "sharpen3x3": FL("锐化 3×3"),
        "sharpen5x5": FL("锐化 5×5"), "sphere": FL("球面（光线追踪）"), "spotlight": FL("聚光灯"), "undot": FL("去孤立噪点"),
        "unsharpMask": FL("反锐化掩模（USM）"), "flipV": FL("垂直翻转（区域）"), "wave": FL("波浪"), "yv12ChromaUpsampling": FL("YV12 色度上采样修正"),
    ]

    /// Shaders whose strength follows a `ShaderSharpenLevel`: they declare both `STRENGTH` and `LIMIT_MARGIN`.
    public static func supportsSharpenLevels(_ identifier: String) -> Bool {
        let defines = Set(entriesByID[identifier]?.tunables?.map(\.define) ?? [])
        return defines.contains("STRENGTH") && defines.contains("LIMIT_MARGIN")
    }

    /// The tunable values to apply for a shader: the standard sharpen level for the sharpening family,
    /// then whatever the user stored. Other shaders have none unless the user set some.
    public static func effectiveTunables(_ identifier: String, stored: [String: Double]?) -> [String: Double] {
        var values = supportsSharpenLevels(identifier) ? ShaderSharpenLevel.standard.tunables : [:]
        for (key, value) in stored ?? [:] { values[key] = value }
        return values
    }

    /// `~/Library/Caches/Flayer/Shaders`: tunable copies of bundled shaders.
    public static var cacheRoot: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Flayer/Shaders", isDirectory: true)
    }

    /// Resolves a shader to a file mpv can load. For a bundled shader the file's SHA-256 is verified first;
    /// when `tunables` holds a value that differs from the file's default, a copy with only those `#define`
    /// lines rewritten is written under `cacheRoot` (`<id>-<hash of values>.glsl`) and returned instead.
    public static func resolve(_ identifier: String, userRoot: URL? = nil, tunables: [String: Double] = [:], cacheRoot: URL? = nil) throws -> URL {
        guard isValidIdentifier(identifier) else {
            throw FlayerError(category: .unsupportedFormat, message: FL("着色器标识无效"))
        }
        if let descriptor = entriesByID[identifier], let root = bundledRoot {
            if let reason = descriptor.unsupportedReason { throw FlayerError(category: .unsupportedFormat, message: reason) }
            let file = try containedFile(descriptor.resource, in: root)
            let data = try Data(contentsOf: file)
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard String(data: data, encoding: .utf8)?.contains("//!COMPUTE") == false else { throw FlayerError(category: .unsupportedFormat, message: FL("macOS OpenGL 不支持 compute 着色器，请使用 fragment 版本")) }
            guard digest == descriptor.sha256 else { throw FlayerError(category: .internalError, message: FL("内置着色器完整性检查失败")) }
            let changed = try changedTunables(tunables, descriptor: descriptor)
            guard !changed.isEmpty else { return file }
            return try tunedCopy(of: data, digest: digest, descriptor: descriptor, values: changed, cacheRoot: cacheRoot ?? self.cacheRoot)
        }
        guard tunables.isEmpty else {
            throw FlayerError(category: .unsupportedFormat, message: FL("这个着色器没有可调参数"))
        }
        let file = try containedFile(identifier + ".glsl", in: userRoot ?? self.userRoot)
        let size = (try file.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0
        guard size > 0, size <= 16 * 1024 * 1024,
              let source = try? String(contentsOf: file, encoding: .utf8), source.contains("//!HOOK"), !source.contains("//!COMPUTE") else {
            throw FlayerError(category: .unsupportedFormat, message: FL("文件不是支持的 mpv GLSL 用户着色器"))
        }
        return file
    }

    /// Checks every value against the declared tunables and returns those that differ from the file default.
    private static func changedTunables(_ values: [String: Double], descriptor: MPVShaderDescriptor) throws -> [(MPVShaderTunable, Double)] {
        let declared = Dictionary((descriptor.tunables ?? []).map { ($0.define, $0) }, uniquingKeysWith: { first, _ in first })
        var changed: [(MPVShaderTunable, Double)] = []
        for define in values.keys.sorted() {
            let value = values[define]!
            guard let tunable = declared[define] else {
                throw FlayerError(category: .unsupportedFormat, message: FL("着色器没有名为 \(define) 的可调参数"))
            }
            guard value.isFinite, value >= tunable.minimum, value <= tunable.maximum else {
                throw FlayerError(category: .unsupportedFormat, message: FL("参数 \(define) 超出范围"))
            }
            if value != tunable.defaultValue { changed.append((tunable, value)) }
        }
        return changed
    }

    /// Numbers are written the same way in every locale: `Double.description` never uses a decimal comma.
    static func defineLiteral(_ value: Double, integer: Bool) -> String {
        integer ? String(Int(value.rounded())) : value.description
    }

    private static func tunedCopy(of data: Data, digest: String, descriptor: MPVShaderDescriptor,
                                  values: [(MPVShaderTunable, Double)], cacheRoot: URL) throws -> URL {
        guard var source = String(data: data, encoding: .utf8) else {
            throw FlayerError(category: .internalError, message: FL("内置着色器完整性检查失败"))
        }
        var key = digest
        for (tunable, value) in values {
            let literal = defineLiteral(value, integer: tunable.integer)
            key += "|\(tunable.define)=\(literal)"
            let pattern = "(?m)^(#define[ \\t]+" + NSRegularExpression.escapedPattern(for: tunable.define) + ")[ \\t]+[^\\r\\n]*$"
            let expression = try NSRegularExpression(pattern: pattern)
            let range = NSRange(source.startIndex..., in: source)
            guard expression.firstMatch(in: source, range: range) != nil else {
                throw FlayerError(category: .internalError, message: FL("着色器中找不到参数 \(tunable.define)"))
            }
            source = expression.stringByReplacingMatches(in: source, range: range,
                                                          withTemplate: "$1 " + literal)
        }
        let hash = SHA256.hash(data: Data(key.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        let name = "\(descriptor.id)-\(hash).glsl"
        try FileManager.default.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
        let file = try containedCacheFile(name, in: cacheRoot)
        let content = Data(source.utf8)
        if (try? Data(contentsOf: file)) != content {
            try content.write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        }
        try MPVBackend.validateShaderFile(at: file)
        return file
    }

    /// The cache file must stay inside the cache root: a symbolic link in its place is not followed out.
    private static func containedCacheFile(_ name: String, in root: URL) throws -> URL {
        guard name == (name as NSString).lastPathComponent, !name.contains("..") else {
            throw FlayerError(category: .unsupportedFormat, message: FL("着色器文件路径无效"))
        }
        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL
        let file = canonicalRoot.appendingPathComponent(name)
        guard file.standardizedFileURL.path.hasPrefix(canonicalRoot.path + "/"),
              file.resolvingSymlinksInPath().standardizedFileURL.path == file.standardizedFileURL.path else {
            throw FlayerError(category: .fileNotFound, message: FL("着色器尚未安装或文件无法访问"))
        }
        return file
    }

    private static func containedFile(_ name: String, in root: URL) throws -> URL {
        guard name == (name as NSString).lastPathComponent, !name.contains("..") else {
            throw FlayerError(category: .unsupportedFormat, message: FL("着色器文件路径无效"))
        }
        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL
        let file = canonicalRoot.appendingPathComponent(name).resolvingSymlinksInPath().standardizedFileURL
        guard file.path.hasPrefix(canonicalRoot.path + "/"), FileManager.default.isReadableFile(atPath: file.path) else {
            throw FlayerError(category: .fileNotFound, message: FL("着色器尚未安装或文件无法访问"), recoveries: [.openSettings(.video)])
        }
        return file
    }
}
