import Foundation

/// Parameters that know which HTTP request they make.
public protocol APIParams: Sendable {
    func makeRequest() throws -> APIRequest
}

/// A request before the client adds its base URL and credential.
public struct APIRequest: Sendable {
    package enum Body: Sendable {
        case none
        case json(JSONValue)
        case form(JSONObject, files: [(name: String, upload: Upload)])
    }

    public let method: String
    public internal(set) var path: String
    package var query: [(name: String, value: String)] = []
    package var headers: [String: String] = [:]
    package var body = Body.none
    /// Whether sending it twice could do something twice.
    package var isRepeatable = true

    package init(_ method: String, _ path: String) {
        self.method = method
        self.path = path
    }

    /// Escapes a value for use in the path, and rejects one that would lead to another endpoint.
    package static func segment(_ name: String, _ value: String) throws -> String {
        let routed = value.prefix { $0 != ";" }
        guard !["", ".", ".."].contains(routed),
            let escaped = value.addingPercentEncoding(withAllowedCharacters: pathCharacters)
        else { throw ClaudeError.invalidRequest("\(name) cannot be \"\(value)\"") }
        return escaped
    }

    private static let pathCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~!$&'()*+,;=:@")

    package mutating func addQuery(_ name: String, _ value: (some JSONConvertible)?) {
        if let value { addQuery(name, json: value.toJSON()) }
    }

    /// Lists are `name[]=1&name[]=2`, and fields of objects are `name[field]=1`.
    private mutating func addQuery(_ name: String, json: JSONValue) {
        switch json {
        case .null: break
        case .array(let items): for item in items { addQuery("\(name)[]", json: item) }
        case .object(let fields): for (key, value) in fields { addQuery("\(name)[\(key)]", json: value) }
        case .string(let text): query.append((name, text))
        default: query.append((name, json.description))
        }
    }

    package mutating func setHeader(_ name: String, _ value: String?) {
        if let value { headers[name] = value }
    }

    package mutating func addBetas(_ betas: [some RawRepresentable<String>]?, _ defaults: String...) {
        var all = headers["anthropic-beta"].map { [$0] } ?? []
        for beta in (betas ?? []).map(\.rawValue) + defaults where !all.contains(beta) { all.append(beta) }
        if !all.isEmpty { headers["anthropic-beta"] = all.joined(separator: ",") }
    }

    /// Asks for server-sent events, through the field of the body that has this name.
    package mutating func enableStream(field: String = "stream") {
        guard case .json(.object(var fields)) = body else { return }
        fields[field] = true
        body = .json(.object(fields))
    }
}

/// A file to send.
public struct Upload: Sendable {
    public var data: Data
    public var filename: String
    public var contentType: String

    public init(_ data: Data, filename: String, contentType: String = "application/octet-stream") {
        (self.data, self.filename, self.contentType) = (data, filename, contentType)
    }

    // ponytail: the whole file is in memory; stream the body from disk if uploads get large.
    public init(contentsOf url: URL, contentType: String = "application/octet-stream") throws {
        self.init(try Data(contentsOf: url), filename: url.lastPathComponent, contentType: contentType)
    }
}

enum Multipart {
    static func encode(_ fields: JSONObject, files: [(name: String, upload: Upload)], boundary: String) -> Data {
        var out = Data()
        func part(_ disposition: String, type: String? = nil, _ content: Data) {
            out.append(Data("--\(boundary)\r\nContent-Disposition: form-data; \(disposition)\r\n".utf8))
            if let type { out.append(Data("Content-Type: \(oneLine(type))\r\n".utf8)) }
            out.append(Data("\r\n".utf8) + content + Data("\r\n".utf8))
        }
        func add(_ name: String, _ value: JSONValue) {
            switch value {
            case .null: break
            case .array(let items): for item in items { add("\(name)[]", item) }
            case .object(let fields): for (key, value) in fields { add("\(name)[\(key)]", value) }
            default: part("name=\"\(quoted(name))\"", Data((value.stringValue ?? value.description).utf8))
            }
        }
        for (name, value) in fields { add(name, value) }
        for (name, file) in files {
            part(
                "name=\"\(quoted(name))\"; filename=\"\(quoted(file.filename))\"", type: file.contentType, file.data)
        }
        out.append(Data("--\(boundary)--\r\n".utf8))
        return out
    }

    private static func quoted(_ text: String) -> String {
        text.replacingOccurrences(of: "\"", with: "%22")
            .replacingOccurrences(of: "\r", with: "%0D").replacingOccurrences(of: "\n", with: "%0A")
    }
    private static func oneLine(_ text: String) -> String { text.components(separatedBy: .newlines).joined() }
}
