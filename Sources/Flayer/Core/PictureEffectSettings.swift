import Foundation

/// The persisted choices of smart picture-effect selection (stored inside `FlayerPreferences`).
public struct PictureEffectSettings: Codable, Equatable, Sendable {
    public var mode: PictureEffectMode = .smart
    public var animeChain: PictureEffectAnimeChain = .c
    public var sharpenLevel: ShaderSharpenLevel = .standard
    /// Cap the effect level while the Mac runs on battery.
    public var limitOnBattery = true
    /// Highest level that played smoothly, per kind of material (see `learnedKey`). Written only once a
    /// step-down for that kind of material has been seen twice (`pendingCeilings`, or two windows in one file).
    public var learnedCeilings: [String: Int] = [:]
    /// A step-down seen once, waiting for a second observation before it is remembered.
    public var pendingCeilings: [String: Int] = [:]
    /// False until the first launch with this feature has looked at the user's stored shader chain.
    public var migrated = false

    public init() {}

    public init(from decoder: Decoder) throws {
        let defaults = PictureEffectSettings()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func v<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T { (try? c.decodeIfPresent(T.self, forKey: key)) ?? fallback }
        mode = v(.mode, defaults.mode); animeChain = v(.animeChain, defaults.animeChain)
        sharpenLevel = v(.sharpenLevel, defaults.sharpenLevel); limitOnBattery = v(.limitOnBattery, defaults.limitOnBattery)
        learnedCeilings = v(.learnedCeilings, defaults.learnedCeilings).filter { (0...3).contains($0.value) }
        migrated = v(.migrated, defaults.migrated)
        pendingCeilings = v(.pendingCeilings, defaults.pendingCeilings).filter { (0...3).contains($0.value) }
    }

    /// The mode a user starts in on the first launch with this feature. A shader chain they set up and left
    /// enabled keeps running (custom). A choice to run no shaders (the stack switched off, or the "off" preset)
    /// stays off. Ids that no longer exist (removed shaders) do not count as a chain. Everyone else gets smart selection.
    public static func initialMode(preShaders: [String], preEnabled: Bool, postShaders: [String], postEnabled: Bool,
                                   presetID: String? = nil, isAvailable: (String) -> Bool = { _ in true }) -> PictureEffectMode {
        let pre = preShaders.filter(isAvailable), post = postShaders.filter(isAvailable)
        if (preEnabled && !pre.isEmpty) || (postEnabled && !post.isEmpty) { return .custom }
        if (!preEnabled && !pre.isEmpty) || (!postEnabled && !post.isEmpty) || presetID == MPVShaderLibrary.offPresetID { return .off }
        return .smart
    }

    // MARK: Learned ceilings

    /// Key of a kind of material: source class (sd / 720 / 1080 / uhd by the longer side), frame-rate class
    /// (std / hfr) and output class by megapixels (2.5 / 4.5 / 9 / big), with "/anime" appended for material
    /// the anime ladder handles (a step-down from the Anime4K chain says nothing about live action). nil when a size is unknown.
    public static func learnedKey(for i: PictureEffectInputs) -> String? {
        let values = [i.sourceWidth, i.sourceHeight, i.outputWidth, i.outputHeight]
        guard values.allSatisfy({ $0.isFinite && $0 > 0 }) else { return nil }
        let longSide = max(i.sourceWidth, i.sourceHeight)
        let source = longSide < 1100 ? "sd" : longSide < 1600 ? "720" : longSide < 3000 ? "1080" : "uhd"
        let megapixels = i.outputWidth * i.outputHeight / 1_000_000
        let output = megapixels <= 2.5 ? "2.5" : megapixels <= 4.5 ? "4.5" : megapixels <= 9 ? "9" : "big"
        let anime = i.mode == .anime || (i.mode != .balanced && i.animeHint != .none)
        return "\(source)/\(PictureEffectPolicy.isHighFrameRate(i.frameRate) ? "hfr" : "std")/\(output)" + (anime ? "/anime" : "")
    }
}
