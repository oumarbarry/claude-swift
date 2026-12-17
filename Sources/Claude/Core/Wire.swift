import Foundation

/// A value with a JSON form.
public protocol JSONConvertible: Sendable {
    init(json: JSONValue) throws
    func toJSON() -> JSONValue
}

/// A type of the API. Fields that this version of the package doesn't know are kept in
/// `unknownFields`, so a value that was received can be sent back without loss.
public protocol APIType: JSONConvertible, Codable, Hashable, CustomStringConvertible {}

extension APIType {
    public init(from decoder: any Decoder) throws { try self.init(json: JSONValue(from: decoder)) }
    public func encode(to encoder: any Encoder) throws { try toJSON().encode(to: encoder) }
    // Comparing the JSON keeps thousands of synthesized methods out of the binary.
    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.toJSON() == rhs.toJSON() }
    public func hash(into hasher: inout Hasher) { hasher.combine(toJSON()) }
    /// The JSON, without the values of fields that hold secrets.
    public var description: String { toJSON().redacted.description }
}

extension JSONValue {
    var redacted: JSONValue {
        switch self {
        case .array(let items): return .array(items.map(\.redacted))
        case .object(let fields):
            var out = JSONObject()
            for (key, value) in fields {
                out[key] = secretFieldNames.contains(key) && value.stringValue != nil ? "[redacted]" : value.redacted
            }
            return .object(out)
        default: return self
        }
    }
}

/// A string that the API may extend with new values at any time, so it is never a closed `enum`.
/// It works in a `switch` that has a `default`.
public protocol OpenEnum: APIType, RawRepresentable, ExpressibleByStringLiteral where RawValue == String {
    init(rawValue: String)
}

extension OpenEnum {
    public init(stringLiteral value: String) { self.init(rawValue: value) }
    public init(json: JSONValue) throws { self.init(rawValue: try String(json: json)) }
    public func toJSON() -> JSONValue { .string(rawValue) }
    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.rawValue == rhs.rawValue }
    public func hash(into hasher: inout Hasher) { hasher.combine(rawValue) }
    public var description: String { rawValue }
}

/// JSON that does not fit the type it was read as.
public struct JSONMismatch: Error, Sendable, CustomStringConvertible {
    public internal(set) var path: [String] = []
    public let reason: String
    package init(_ reason: String) { self.reason = reason }
    public var description: String { path.isEmpty ? reason : "\(path.joined(separator: ".")): \(reason)" }

    static func at<T>(_ key: String, _ body: () throws -> T) throws -> T {
        do { return try body() } catch var error as JSONMismatch {
            error.path.insert(key, at: 0)
            throw error
        }
    }
}

// MARK: - Fields that may be null

extension Optional where Wrapped: ExpressibleByNilLiteral {
    /// Sends `null`, which clears the field. A plain `nil` leaves the field out of the request.
    public static var null: Self { .some(nil) }
}

// MARK: - Structs

/// Reads the fields of an object and keeps the ones nobody asked for.
package struct FieldReader {
    private let fields: JSONObject
    private var used: [Bool]

    package init(_ json: JSONValue) throws {
        guard case .object(let fields) = json else { throw JSONMismatch("expected an object, found \(json.typeName)") }
        self.fields = fields
        used = Array(repeating: false, count: fields.count)
    }

    /// Takes a field. A null stays in `rest`, unless `null` is true, so that it is written back.
    private mutating func take(_ key: String, null: Bool = false) -> JSONValue? {
        guard let position = fields.position(of: key) else { return nil }
        let value = fields.values[position]
        if value.isNull && !null { return nil }
        used[position] = true
        return value
    }

    /// A field with only one possible value, such as `type`.
    package mutating func constant(_ key: String, _ expected: String, optional: Bool = false) throws {
        guard let found = take(key) else {
            if optional { return }
            throw JSONMismatch("missing field \(key)")
        }
        guard found.stringValue == expected else {
            throw JSONMismatch("expected \(key) to be \(expected), found \(found)")
        }
    }

    package mutating func required<T: JSONConvertible>(_ key: String) throws -> T {
        guard let value = take(key, null: true) else { throw JSONMismatch("missing field \(key)") }
        return try JSONMismatch.at(key) { try T(json: value) }
    }

    package mutating func withDefault<T: JSONConvertible>(_ key: String, _ fallback: JSONValue) throws -> T {
        let value = take(key) ?? fallback
        return try JSONMismatch.at(key) { try T(json: value) }
    }

    package mutating func optional<T: JSONConvertible>(_ key: String) throws -> T? {
        try take(key).map { value in try JSONMismatch.at(key) { try T(json: value) } }
    }

    /// `nil` if the field is missing, `.null` if it is null.
    package mutating func nullable<T: JSONConvertible>(_ key: String) throws -> T?? {
        guard let value = take(key, null: true) else { return nil }
        return .some(value.isNull ? nil : try JSONMismatch.at(key) { try T(json: value) })
    }

    package var rest: JSONObject {
        var rest = JSONObject()
        for (position, field) in fields.enumerated() where !used[position] { rest[field.key] = field.value }
        return rest
    }
}

package struct FieldWriter {
    private var fields = JSONObject()

    package init() {}
    package mutating func constant(_ key: String, _ value: String) { fields[key] = .string(value) }
    package mutating func set(_ key: String, _ value: some JSONConvertible) { fields[key] = value.toJSON() }
    package mutating func setIfPresent(_ key: String, _ value: (some JSONConvertible)?) {
        if let value { fields[key] = value.toJSON() }
    }
    package mutating func setNullable(_ key: String, _ value: (some JSONConvertible)??) {
        if let value { fields[key] = value?.toJSON() ?? .null }
    }
    /// A field that the API always sends, as null if it has no value.
    package mutating func setOrNull(_ key: String, _ value: (some JSONConvertible)?) {
        fields[key] = value?.toJSON() ?? .null
    }
    package func finish(_ rest: JSONObject) -> JSONValue {
        var fields = fields
        for (key, value) in rest where fields.position(of: key) == nil { fields[key] = value }
        return .object(fields)
    }
}

// MARK: - Basic types

extension JSONValue: JSONConvertible {
    public init(json: JSONValue) { self = json }
    public func toJSON() -> JSONValue { self }
}

extension String: JSONConvertible {
    public init(json: JSONValue) throws {
        guard let value = json.stringValue else { throw JSONMismatch("expected a string, found \(json.typeName)") }
        self = value
    }
    public func toJSON() -> JSONValue { .string(self) }
}

extension Bool: JSONConvertible {
    public init(json: JSONValue) throws {
        guard let value = json.boolValue else { throw JSONMismatch("expected a boolean, found \(json.typeName)") }
        self = value
    }
    public func toJSON() -> JSONValue { .bool(self) }
}

extension Int: JSONConvertible {
    public init(json: JSONValue) throws {
        guard let value = json.intValue else { throw JSONMismatch("expected an integer, found \(json.typeName)") }
        self = value
    }
    public func toJSON() -> JSONValue { .number(JSONNumber(self)) }
}

extension Double: JSONConvertible {
    public init(json: JSONValue) throws {
        guard let value = json.doubleValue else { throw JSONMismatch("expected a number, found \(json.typeName)") }
        self = value
    }
    public func toJSON() -> JSONValue { JSONNumber(self).map(JSONValue.number) ?? .null }
}

extension Array: JSONConvertible where Element: JSONConvertible {
    public init(json: JSONValue) throws {
        guard let items = json.arrayValue else { throw JSONMismatch("expected an array, found \(json.typeName)") }
        self = try items.enumerated().map { offset, item in
            try JSONMismatch.at(String(offset)) { try Element(json: item) }
        }
    }
    public func toJSON() -> JSONValue { .array(map { $0.toJSON() }) }
}

extension OrderedMap: JSONConvertible where Value: JSONConvertible {
    public init(json: JSONValue) throws {
        guard let fields = json.objectValue else { throw JSONMismatch("expected an object, found \(json.typeName)") }
        self.init()
        for (key, value) in fields { self[key] = try JSONMismatch.at(key) { try Value(json: value) } }
    }
    public func toJSON() -> JSONValue {
        var fields = JSONObject()
        for (key, value) in self { fields[key] = value.toJSON() }
        return .object(fields)
    }
}

/// For maps whose values may be null.
extension Optional: JSONConvertible where Wrapped: JSONConvertible {
    public init(json: JSONValue) throws { self = json.isNull ? nil : try Wrapped(json: json) }
    public func toJSON() -> JSONValue { self?.toJSON() ?? .null }
}

/// A moment in time, with the exact text that the API sent.
public struct Timestamp: APIType, ExpressibleByStringLiteral {
    /// RFC 3339, such as `2026-12-17T09:30:00Z`.
    public let text: String
    public init(stringLiteral value: String) { text = value }
    public init(_ date: Date) { text = date.formatted(.iso8601.time(includingFractionalSeconds: true)) }
    public init(json: JSONValue) throws { text = try String(json: json) }
    public func toJSON() -> JSONValue { .string(text) }
    public var description: String { text }
    /// `nil` if the text is not a valid time.
    public var date: Date? {
        (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text))
            ?? (try? Date.ISO8601FormatStyle().parse(text))
    }
}

/// A calendar date without a time, such as `2026-12-17`.
public struct CalendarDate: APIType, ExpressibleByStringLiteral {
    public let text: String
    public init(stringLiteral value: String) { text = value }
    public init(json: JSONValue) throws { text = try String(json: json) }
    public func toJSON() -> JSONValue { .string(text) }
    public var description: String { text }
}
