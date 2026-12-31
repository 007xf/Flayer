import AppKit
import ObjectiveC

/// Something small that was made from a picture, kept on the picture itself: it is there for as long as the picture is, and goes with it.
/// An `NSCache` with the picture as its key keeps the picture too, and one that fills a window is 10 to 25 MB.
final class PictureNote<Value>: @unchecked Sendable {
    private final class Box { let value: Value; init(_ value: Value) { self.value = value } }

    /// The address of this note is its key, so a note lives as long as the application.
    private var key: UnsafeRawPointer { UnsafeRawPointer(Unmanaged.passUnretained(self).toOpaque()) }

    /// Can be read and written on any thread.
    subscript(_ picture: NSImage) -> Value? {
        get { (objc_getAssociatedObject(picture, key) as? Box)?.value }
        set { objc_setAssociatedObject(picture, key, newValue.map(Box.init), .OBJC_ASSOCIATION_RETAIN) }
    }
}
