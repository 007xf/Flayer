import Foundation

/// Reports whether the optional "compatibility pack" is present in the resource bundle.
///
/// The pack holds optional resources that are not part of the public edition: 14 of the 34 built-in effects
/// (their Metal sources, mpv GLSL files, manifest and catalog entries) and the legacy
/// `.ini` language tables. The other 20 effects (19 ports of MPC-HC shaders and the
/// Flayer original `bt601To709`) ship in every edition. The distributed application bundle of the full edition contains all of it;
/// the public source export (its rules are part of the full tree only) and the public edition built
/// from it leave the pack out. Every consumer must tolerate the pack being absent, and
/// this is the single place that decides whether it is.
public enum CompatibilityPack {
    /// Effects in the full edition (pack present).
    public static let fullEffectCount = 34
    /// Effects in the public edition (MPC-HC ports and Flayer originals only).
    public static let publicEffectCount = 20
    /// Effects that only the pack provides.
    public static let packEffectCount = fullEffectCount - publicEffectCount

    /// True when the pack's effect resources are part of the bundle, decided by one of
    /// its files, the Metal source of the `adaptiveSharpen` effect.
    public static let shaderPortsInstalled: Bool =
        FlayerResources.bundle.url(forResource: "adaptiveSharpen", withExtension: "metal.txt",
                                   subdirectory: "Resources/Shaders") != nil

    /// Number of built-in Metal effects this bundle must provide.
    public static var expectedEffectCount: Int { shaderPortsInstalled ? fullEffectCount : publicEffectCount }

    /// True when both legacy language tables (`en.ini`, `zh-Hans.ini`) are part of the bundle.
    public static let legacyLanguageTablesInstalled: Bool =
        ["en", "zh-Hans"].allSatisfy { locale in
            FlayerResources.bundle.url(forResource: locale, withExtension: "ini",
                                       subdirectory: "Resources/Language") != nil
        }
}
