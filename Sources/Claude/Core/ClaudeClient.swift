import Foundation

/// The entry point: `client.messages`, `client.models`, `client.beta.files`…
///
/// It is a cheap value. Make one and share it.
public struct ClaudeClient: Sendable {
    /// How requests prove who sends them.
    public enum Credential: Sendable {
        /// Sent as `x-api-key`. Anyone can extract a key from an app that ships with it.
        case apiKey(String)
        /// Sent as `Authorization: Bearer …`.
        case bearerToken(String)
        /// Asked before each attempt, for tokens that expire or keys in the Keychain.
        case provider(@Sendable () async throws -> Credential)
        /// For a server of yours that adds the credential itself.
        case none
    }

    public static let apiVersion = "2026-10-21"
    public static let packageVersion = "0.1.0"
    public static let defaultBaseURL = URL(string: "https://api.anthropic.com")!

    public var credential: Credential
    public var baseURL: URL
    /// The longest silence to accept from the server, in seconds.
    public var timeout: TimeInterval = 600
    /// How often to try again after a lost connection or an answer that says to.
    public var maxRetries = 2
    /// Added to every request. They replace headers of the same name.
    public var headers: [String: String] = [:]
    public var transport: any HTTPTransport = URLSessionTransport()

    public init(_ credential: Credential, baseURL: URL = defaultBaseURL) {
        self.credential = credential
        self.baseURL = baseURL
    }

    /// Reads `ANTHROPIC_API_KEY` or `ANTHROPIC_AUTH_TOKEN`, and `ANTHROPIC_BASE_URL`.
    public init(environment: [String: String] = ProcessInfo.processInfo.environment) throws {
        func value(_ name: String) -> String? { environment[name].flatMap { $0.isEmpty ? nil : $0 } }
        guard
            let credential = value("ANTHROPIC_API_KEY").map(Credential.apiKey)
                ?? value("ANTHROPIC_AUTH_TOKEN").map(Credential.bearerToken)
        else { throw ClaudeError.invalidRequest("set ANTHROPIC_API_KEY, or pass a credential to ClaudeClient") }
        var baseURL = Self.defaultBaseURL
        if let text = value("ANTHROPIC_BASE_URL") {
            guard let url = URL(string: text), url.host != nil else {
                throw ClaudeError.invalidRequest("ANTHROPIC_BASE_URL is not a URL")
            }
            baseURL = url
        }
        self.init(credential, baseURL: baseURL)
    }

    // MARK: Sending

    /// Sends any request, for an endpoint that this package doesn't have yet.
    public func send(_ method: String, _ path: String, body: JSONValue? = nil) async throws -> JSONValue {
        var request = APIRequest(method, path)
        if let body { request.body = .json(body) }
        return try await json(request)
    }

    package func json<T: JSONConvertible>(_ request: APIRequest) async throws -> T {
        // The same limit as in the official SDKs. Networks tend to drop a connection that is silent for long.
        if case .json(let body) = request.body, let tokens = body["max_tokens"]?.intValue, tokens > 21_333 {
            throw ClaudeError.invalidRequest("replies of more than 21,333 tokens need messages.stream(…)")
        }
        let response = try await perform(request)
        let data = try await response.data()
        do {
            // Some endpoints answer 204 without a body.
            return try T(json: data.isEmpty ? [:] : JSONValue(parsing: data))
        } catch {
            throw ClaudeError.decoding(reason: String(describing: error), requestID: response.requestID)
        }
    }

    package func events<T: JSONConvertible>(_ request: APIRequest) async throws -> EventStream<T> {
        var request = request
        request.headers["accept"] = "text/event-stream"
        return EventStream(events: try await perform(request))
    }

    package func lines<T: JSONConvertible>(_ request: APIRequest) async throws -> EventStream<T> {
        EventStream(lines: try await perform(request))
    }

    package func bytes(_ request: APIRequest) async throws -> ByteStream { try await perform(request) }

    private func perform(_ request: APIRequest) async throws -> ByteStream {
        var retries = 0
        let (url, body, contentType) = try encode(request)
        while true {
            try Task.checkCancellation()
            let error: ClaudeError
            let mayRetry: Bool
            do {
                let (response, chunks) = try await transport.send(
                    urlRequest(request, url: url, body: body, contentType: contentType))
                let stream = ByteStream(response: response, chunks: chunks)
                if (200..<300).contains(response.statusCode) { return stream }
                let data = try await stream.data()
                let failure = APIError(
                    status: response.statusCode, body: try? JSONValue(parsing: data),
                    text: String(decoding: data, as: UTF8.self), requestID: stream.requestID,
                    retryAfter: Self.retryAfter(response))
                error = .api(failure)
                mayRetry = Self.shouldRetry(response) && (request.isRepeatable || response.statusCode == 429)
            } catch let failure as URLError where failure.code == .cancelled {
                throw CancellationError()
            } catch let failure as URLError {
                error = .connection(failure)
                let neverSent: Set<URLError.Code> = [
                    .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .notConnectedToInternet,
                ]
                mayRetry = request.isRepeatable || neverSent.contains(failure.code)
            }
            guard mayRetry, retries < maxRetries else { throw error }
            try await Task.sleep(nanoseconds: UInt64(Self.delay(after: error, retries: retries) * 1e9))
            retries += 1
        }
    }

    private func encode(_ request: APIRequest) throws -> (URL, Data?, String?) {
        guard var parts = URLComponents(url: baseURL, resolvingAgainstBaseURL: true) else {
            throw ClaudeError.invalidRequest("the base URL is not valid")
        }
        // `path` may hold a query, such as `?beta=true`.
        let split = request.path.split(separator: "?", maxSplits: 1)
        while parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath.removeLast() }
        parts.percentEncodedPath += split[0]
        var pairs = split.count > 1 ? [String(split[1])] : []
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        for (name, value) in request.query {
            let escape = { (text: String) in text.addingPercentEncoding(withAllowedCharacters: allowed) ?? "" }
            pairs.append("\(escape(name))=\(escape(value))")
        }
        parts.percentEncodedQuery = pairs.isEmpty ? nil : pairs.joined(separator: "&")
        guard let url = parts.url else { throw ClaudeError.invalidRequest("the path \(request.path) is not valid") }

        switch request.body {
        case .none: return (url, nil, nil)
        case .json(let json): return (url, json.data, "application/json")
        case .form(let fields, let files):
            let boundary = "claude-swift-\(UUID().uuidString)"
            return (
                url, Multipart.encode(fields, files: files, boundary: boundary),
                "multipart/form-data; boundary=\(boundary)"
            )
        }
    }

    private func urlRequest(
        _ request: APIRequest, url: URL, body: Data?, contentType: String?
    ) async throws -> URLRequest {
        var out = URLRequest(url: url, timeoutInterval: timeout)
        out.httpMethod = request.method
        out.httpBody = body
        out.setValue(contentType, forHTTPHeaderField: "content-type")
        out.setValue("application/json", forHTTPHeaderField: "accept")
        out.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")
        out.setValue("claude-swift/\(Self.packageVersion)", forHTTPHeaderField: "user-agent")
        var credential = credential
        while case .provider(let provide) = credential { credential = try await provide() }
        switch credential {
        case .apiKey(let key): out.setValue(key, forHTTPHeaderField: "x-api-key")
        case .bearerToken(let token): out.setValue("Bearer \(token)", forHTTPHeaderField: "authorization")
        case .provider, .none: break
        }
        for (name, value) in request.headers { out.setValue(value, forHTTPHeaderField: name) }
        for (name, value) in headers {
            // Betas of the client and of the request add up.
            if name.lowercased() == "anthropic-beta", let given = out.value(forHTTPHeaderField: name) {
                out.setValue("\(given),\(value)", forHTTPHeaderField: name)
            } else {
                out.setValue(value, forHTTPHeaderField: name)
            }
        }
        return out
    }

    // MARK: Retries

    static func shouldRetry(_ response: HTTPURLResponse) -> Bool {
        switch response.value(forHTTPHeaderField: "x-should-retry") {
        case "true": true
        case "false": false
        default: [408, 409, 429].contains(response.statusCode) || response.statusCode >= 500
        }
    }

    static func retryAfter(_ response: HTTPURLResponse, now: Date = Date()) -> TimeInterval? {
        func positive(_ seconds: TimeInterval) -> TimeInterval? { seconds > 0 && seconds.isFinite ? seconds : nil }
        if let ms = response.value(forHTTPHeaderField: "retry-after-ms").flatMap(Double.init) { return positive(ms / 1000) }
        guard let text = response.value(forHTTPHeaderField: "retry-after") else { return nil }
        if let seconds = Double(text) { return positive(seconds) }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return format.date(from: text).flatMap { positive($0.timeIntervalSince(now)) }
    }

    /// What the server asks for, up to a minute, or 0.5 s, 1 s, 2 s… up to 8 s, minus up to a quarter.
    static func delay(after error: ClaudeError, retries: Int) -> TimeInterval {
        if case .api(let error) = error, let asked = error.retryAfter, asked <= 60 { return asked }
        return min(0.5 * pow(2, Double(retries)), 8) * Double.random(in: 0.75...1)
    }
}
