import Foundation

/// The name of a slot and the type of what it holds. The name reads `<task>.<name>`, for example `cinema.page`.
struct FlayerSessionSlotKey<Value>: Hashable {
    let name: String
    init(_ name: String) { self.name = name }
}

/// Typed storage on the session for state that belongs to one feature (the cinema page, the offline list, the snapshot fields of the
/// player), so that the session class itself does not grow a stored property for each. Only reference types go in (an `@Observable`
/// class where a view has to watch the value) or values that only a snapshot reads: the slot itself is not observable.
@MainActor
final class FlayerSessionSlots {
    private var values: [String: (type: ObjectIdentifier, value: Any)] = [:]

    func value<Value>(for key: FlayerSessionSlotKey<Value>) -> Value? {
        guard let entry = values[key.name] else { return nil }
        guard entry.type == ObjectIdentifier(Value.self) else {
            assertionFailure("slot \(key.name) holds another type than \(Value.self)")
            return nil
        }
        return entry.value as? Value
    }

    /// `nil` removes the slot.
    func set<Value>(_ value: Value?, for key: FlayerSessionSlotKey<Value>) {
        guard let value else { values[key.name] = nil; return }
        if let entry = values[key.name], entry.type != ObjectIdentifier(Value.self) {
            assertionFailure("slot \(key.name) holds another type than \(Value.self)")
        }
        values[key.name] = (ObjectIdentifier(Value.self), value)
    }

    /// The value of the slot, made once on the first read.
    func value<Value>(for key: FlayerSessionSlotKey<Value>, orInsert make: () -> Value) -> Value {
        if let existing = value(for: key) { return existing }
        let created = make()
        set(created, for: key)
        return created
    }

    func removeAll() { values.removeAll() }
}
