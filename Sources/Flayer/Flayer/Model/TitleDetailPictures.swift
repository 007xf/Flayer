import Foundation
import Observation

/// The pictures of a title page (or what is being fetched for it), each in a place of its own. A view that reads one of them is evaluated
/// anew when that one comes. The page around it is not: it puts the rows of a whole season together, which is too much work for each still
/// that arrives while the page is being scrolled.
@MainActor
final class TitleDetailPictures<Key: Hashable, Value> {
    @MainActor @Observable fileprivate final class Place {
        var value: Value? { didSet { held = value } }
        /// The same, for whoever does not want to be told of a later one.
        @ObservationIgnored private(set) var held: Value?
        init(_ value: Value?) { self.value = value; held = value }
    }

    /// A key that was asked for has a place even while nothing is there: whoever asked is told when something comes.
    private var places: [Key: Place] = [:]

    init(_ values: [Key: Value] = [:]) { places = values.mapValues { Place($0) } }

    subscript(key: Key) -> Value? {
        get {
            if let place = places[key] { return place.value }
            let place = Place(nil)
            places[key] = place
            return place.value
        }
        set {
            guard let place = places[key] else {
                if let newValue { places[key] = Place(newValue) }
                return
            }
            // Nothing in the place of nothing is no news.
            if newValue != nil || place.held != nil { place.value = newValue }
        }
    }

    func merge(_ values: [Key: Value]) { for (key, value) in values { self[key] = value } }
    func removeAll() { for key in places.keys { self[key] = nil } }

    /// What is there now. Whoever asks is not told of what comes later.
    var held: [Value] { places.values.compactMap(\.held) }
    var isEmpty: Bool { held.isEmpty }
}
