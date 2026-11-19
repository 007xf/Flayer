import Foundation

/// Native mpv filter strings contain only validated numbers and fixed filter names.
public enum PlaybackFilterBuilder {
    public static func mpvColor(_ rgba: UInt32) -> String {
        let r = Double((rgba >> 24) & 255) / 255, g = Double((rgba >> 16) & 255) / 255
        let b = Double((rgba >> 8) & 255) / 255, a = Double(rgba & 255) / 255
        return "\(r)/\(g)/\(b)/\(a)"
    }
    public static func validate(_ settings: FlayerVideoAdjustments) throws {
        guard [settings.brightness,settings.contrast,settings.saturation,settings.hue,settings.gamma].allSatisfy({ $0.isFinite && (-100...100).contains($0) }),
              [settings.sharpen,settings.denoise].allSatisfy({ $0.isFinite && (0...100).contains($0) }),
              settings.zoom.isFinite, (0.0625...16).contains(settings.zoom),
              [0,90,180,270].contains(settings.rotationDegrees),
              settings.aspectRatio.map({ $0.isFinite && $0 > 0 && $0 < 100 }) ?? true else {
            throw FlayerError(category: .unsupportedFormat, message: FL("画面调节参数超出支持范围"))
        }
    }
    public static func videoFilters(_ settings: FlayerVideoAdjustments) -> String {
        var filters: [String] = []
        if settings.flipHorizontal { filters.append("hflip") }
        if settings.flipVertical { filters.append("vflip") }
        if settings.sharpen > 0 { filters.append("unsharp=5:5:\(settings.sharpen / 50):5:5:0") }
        if settings.denoise > 0 { filters.append("hqdn3d=\(settings.denoise / 20)") }
        return filters.isEmpty ? "" : "lavfi=[" + filters.joined(separator: ",") + "]"
    }
    public static func audioFilters(_ settings: FlayerAudioSettings) throws -> String {
        guard [10,20].contains(settings.equalizerGains.count),
              settings.equalizerGains.allSatisfy({ $0.isFinite && (-24...24).contains($0) }),
              settings.outputDeviceUID.map({ !$0.contains(where: { $0.isNewline || $0 == "\0" }) }) ?? true else {
            throw FlayerError(category: .unsupportedFormat, message: FL("音频参数无效；均衡器需要 10 或 20 个频段"))
        }
        var filters: [String] = []
        if settings.equalizerEnabled {
            let centers = settings.equalizerGains.count == 10 ? [31.25,62.5,125,250,500,1000,2000,4000,8000,16000]
                : (0..<20).map { 20 * pow(1000, Double($0) / 19) }
            for (frequency, gain) in zip(centers, settings.equalizerGains) where gain != 0 {
                filters.append("equalizer=f=\(frequency):t=q:w=1:g=\(gain)")
            }
        }
        if settings.normalize { filters.append("dynaudnorm=f=150:g=15") }
        return filters.isEmpty ? "" : "lavfi=[" + filters.joined(separator: ",") + "]"
    }
}

public enum MPVShaderCatalog {
    /// Only files inside explicit shader roots can be selected by identifiers.
    /// Metal shader sources are never passed to mpv as if they were GLSL.
    public static func resolve(_ identifier: String) throws -> URL {
        try MPVShaderLibrary.resolve(identifier)
    }
}
