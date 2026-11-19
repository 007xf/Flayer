import Foundation

/// SwiftPM's generated accessor knows the checkout path, but not the standard
/// Contents/Resources location used by a movable macOS app.
public enum FlayerResources {
    public static let bundle: Bundle = {
        let name = "Flayer_Flayer.bundle"
        if let root = Bundle.main.resourceURL, let bundle = Bundle(url: root.appendingPathComponent(name)) { return bundle }
        if let bundle = Bundle(url: Bundle.main.bundleURL.appendingPathComponent(name)) { return bundle }
        return Bundle.module
    }()
}
