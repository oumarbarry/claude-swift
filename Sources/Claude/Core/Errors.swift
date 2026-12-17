import Foundation

/// Everything a call can throw, apart from `CancellationError`.
public enum ClaudeError: Error, Sendable {
    /// The API answered with an error, as a response or in the middle of a stream.
    case api(APIError)
    /// No answer arrived: no network, a timeout, a lost connection…
    case connection(URLError)
    /// The answer does not have the expected shape.
    case decoding(reason: String, requestID: String?)
    /// The request was not sent, because it cannot work.
    case invalidRequest(String)
}

public struct APIError: Error, Sendable, CustomStringConvertible {
    /// The HTTP status, or `nil` for an error inside a stream.
    public let status: Int?
    /// Such as `rate_limit_error`. See ``Kind``.
    public let kind: Kind
    public let message: String
    /// Quote it to Anthropic's support.
    public let requestID: String?
    /// How long the API asks to wait before another attempt.
    public let retryAfter: TimeInterval?
    public let body: JSONValue?

    public struct Kind: OpenEnum {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public static var invalidRequest: Self { "invalid_request_error" }
        public static var authentication: Self { "authentication_error" }
        public static var billing: Self { "billing_error" }
        public static var permission: Self { "permission_error" }
        public static var notFound: Self { "not_found_error" }
        public static var requestTooLarge: Self { "request_too_large" }
        public static var rateLimit: Self { "rate_limit_error" }
        public static var timeout: Self { "timeout_error" }
        public static var overloaded: Self { "overloaded_error" }
        public static var api: Self { "api_error" }
    }

    init(status: Int?, body: JSONValue?, text: String = "", requestID: String?, retryAfter: TimeInterval? = nil) {
        self.status = status
        self.body = body
        kind = Kind(rawValue: body?["error"]?["type"]?.stringValue ?? "unknown")
        message = body?["error"]?["message"]?.stringValue ?? String(text.prefix(500))
        self.requestID = requestID ?? body?["request_id"]?.stringValue
        self.retryAfter = retryAfter
    }

    public var description: String {
        let parts = [status.map { "HTTP \($0)" }, kind.rawValue, message, requestID.map { "(\($0))" }]
        return parts.compactMap { $0 }.joined(separator: " ")
    }
}

extension ClaudeError: LocalizedError, CustomStringConvertible {
    public var description: String {
        switch self {
        case .api(let error): error.description
        case .connection(let error): "connection failed: \(error.localizedDescription)"
        case .decoding(let reason, let id): "unexpected response: \(reason)" + (id.map { " (\($0))" } ?? "")
        case .invalidRequest(let reason): reason
        }
    }
    public var errorDescription: String? { description }
}
