import Foundation
import CoreFoundation

public indirect enum MPVPropertyValue: Sendable, Equatable {
    case null, flag(Bool), number(Double), string(String)
    case array([MPVPropertyValue]), object([String: MPVPropertyValue])
    init(_ value: Any) {
        if let number = value as? NSNumber {
            self = CFGetTypeID(number) == CFBooleanGetTypeID() ? .flag(number.boolValue) : .number(number.doubleValue)
        } else if let text = value as? String { self = .string(text) }
        else if let array = value as? [Any] { self = .array(array.map(Self.init)) }
        else if let object = value as? [String: Any] { self = .object(object.mapValues(Self.init)) }
        else { self = .null }
    }
    public var double: Double? { if case .number(let value) = self { return value }; return nil }
    public var bool: Bool? { if case .flag(let value) = self { return value }; return nil }
    public var text: String? { if case .string(let value) = self { return value }; return nil }
    public var items: [MPVPropertyValue] { if case .array(let value) = self { return value }; return [] }
    public subscript(_ key: String) -> MPVPropertyValue { if case .object(let value) = self { return value[key] ?? .null }; return .null }
}

public enum MPVBackendEvent: Sendable {
    case snapshot(MPVPlaybackSnapshot)
    case propertyChanged(String, MPVPropertyValue)
}
