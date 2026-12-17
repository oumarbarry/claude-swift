import Foundation
import Testing

@testable import Claude

/// Reads and writes sample values of the official API description. See Tools/check_spec.py.
@Suite struct SpecTests {
    static let file = URL(fileURLWithPath: #filePath)
        .appendingPathComponent("../../../.build/spec-samples.jsonl").standardizedFileURL

    /// The samples are large, so they are not in the repository.
    @Test(.enabled(if: FileManager.default.fileExists(atPath: file.path), "run Tools/check_spec.py first")) func everyTypeKnowsEveryField() throws {
        let types = Dictionary(specTypes, uniquingKeysWith: { first, _ in first })
        var problems: [String: Int] = [:]
        var count = 0
        for line in try String(contentsOf: Self.file, encoding: .utf8).split(separator: "\n") {
            let sample = try JSONValue(parsing: String(line))
            let label = sample["label"]!.stringValue!
            let json = sample["value"]!
            count += 1
            if json.isNull { continue }  // The field is `T??`, and its type never sees the null.
            do {
                let value = try types[label]!.init(json: json)
                // Defaults may fill in fields that the sample leaves out.
                if let lost = Self.lost(json, value.toJSON()) { problems["\(label): lost \(lost)", default: 0] += 1 }
                Self.unknown(in: value, path: "") { problems["\(type(of: value))\($0)", default: 0] += 1 }
            } catch { problems["\(label): \(error)", default: 0] += 1 }
        }
        #expect(count > 1000)
        #expect(problems.isEmpty, "\(problems.count) problems\n\(problems.keys.sorted().joined(separator: "\n"))")
    }

    /// The first path whose value is missing or different in `after`.
    static func lost(_ before: JSONValue, _ after: JSONValue) -> String? {
        switch (before, after) {
        case (.object(let a), .object(let b)):
            for (key, value) in a where !value.isNull {
                guard let other = b[key] else { return key }
                if let path = lost(value, other) { return "\(key).\(path)" }
            }
            return nil
        case (.array(let a), .array(let b)) where a.count == b.count:
            return zip(a, b).lazy.compactMap { lost($0, $1) }.first
        default: return before == after ? nil : "value \(before)"
        }
    }

    static func unknown(in value: Any, path: String, report: (String) -> Void) {
        if value is JSONValue { return }
        let mirror = Mirror(reflecting: value)
        for child in mirror.children {
            let name = child.label ?? ""
            if name == "unknownFields" {
                // A null field is kept there on purpose, so that it is written back.
                for (key, value) in child.value as? JSONObject ?? [:] where !value.isNull { report("\(path): unknown field \(key)") }
            } else if mirror.displayStyle == .enum, name == "unknown" {
                report("\(path): no case for \(child.value)")
            } else {
                unknown(in: child.value, path: name.hasPrefix("[") || name == "some" ? path : "\(path).\(name)", report: report)
            }
        }
    }
}
