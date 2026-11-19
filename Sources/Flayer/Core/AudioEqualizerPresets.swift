import Foundation

/// Presets of the classic 10-band equalizer.
public enum AudioEqualizerPresets {
    public static let names = ["flat", "rock", "pop", "classical", "jazz", "vocal", "custom"]

    public static func bands(for preset: String) -> [Float] {
        switch preset.lowercased() {
        case "rock": return [5, 4, 3, 1, -1, -1, 1, 3, 4, 5]
        case "pop": return [-1, 2, 3, 3, 1, 0, -1, -1, 2, 3]
        case "classical": return [4, 3, 2, 0, -1, -2, -1, 2, 3, 4]
        case "jazz": return [3, 2, 1, 2, -1, -1, 0, 1, 2, 3]
        case "vocal": return [-2, -1, 0, 2, 4, 4, 2, 0, -1, -2]
        case "flat": return Array(repeating: 0, count: 10)
        default: return []
        }
    }
}
