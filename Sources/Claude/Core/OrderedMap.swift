/// A string-keyed dictionary that keeps its keys in insertion order.
///
/// Order matters to the API: prompt caching compares requests byte by byte, and the model writes the
/// fields of a structured output in the order of the schema. Foundation's JSON coders lose that order.
public struct OrderedMap<Value> {
    public private(set) var keys: [String] = []
    public private(set) var values: [Value] = []
    /// Built only for large maps, where a linear search would cost more.
    private var index: [String: Int]?
    private static var indexThreshold: Int { 16 }

    public init() {}

    public var count: Int { keys.count }
    public var isEmpty: Bool { keys.isEmpty }

    func position(of key: String) -> Int? {
        if let index { return index[key] }
        return keys.firstIndex(of: key)
    }

    public subscript(key: String) -> Value? {
        get { position(of: key).map { values[$0] } }
        set {
            switch (position(of: key), newValue) {
            case (let found?, let value?):
                values[found] = value
            case (let found?, nil):
                keys.remove(at: found)
                values.remove(at: found)
                index = nil
                buildIndexIfLarge()
            case (nil, let value?):
                keys.append(key)
                values.append(value)
                if index != nil { index![key] = keys.count - 1 } else { buildIndexIfLarge() }
            case (nil, nil):
                break
            }
        }
    }

    private mutating func buildIndexIfLarge() {
        guard keys.count > Self.indexThreshold else { return }
        index = Dictionary(uniqueKeysWithValues: zip(keys, keys.indices))
    }
}

extension OrderedMap: Sendable where Value: Sendable {}

extension OrderedMap: RandomAccessCollection {
    public var startIndex: Int { 0 }
    public var endIndex: Int { keys.count }
    public subscript(position: Int) -> (key: String, value: Value) { (keys[position], values[position]) }
}

extension OrderedMap: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (String, Value)...) {
        for (key, value) in elements { self[key] = value }
    }
}

/// As in JSON, two maps are equal if they have the same entries in any order.
extension OrderedMap: Equatable where Value: Equatable {
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.count == rhs.count && lhs.allSatisfy { rhs[$0.key] == $0.value }
    }
}

extension OrderedMap: Hashable where Value: Hashable {
    public func hash(into hasher: inout Hasher) {
        var combined = 0
        for (key, value) in self {
            var entry = Hasher()
            entry.combine(key)
            entry.combine(value)
            combined ^= entry.finalize()
        }
        hasher.combine(combined)
    }
}
