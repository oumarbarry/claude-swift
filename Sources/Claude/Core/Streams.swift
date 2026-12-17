import Foundation

/// The body of a response, in chunks.
public struct ByteStream: AsyncSequence, Sendable {
    public typealias Element = Data
    let response: HTTPURLResponse
    let chunks: AsyncThrowingStream<Data, any Error>

    public var requestID: String? { response.value(forHTTPHeaderField: "request-id") }
    public var contentType: String? { response.value(forHTTPHeaderField: "content-type") }

    public struct AsyncIterator: AsyncIteratorProtocol {
        var base: AsyncThrowingStream<Data, any Error>.AsyncIterator
        public mutating func next() async throws -> Data? {
            do {
                if let chunk = try await base.next() { return chunk }
            } catch let error as URLError {
                if error.code == .cancelled { throw CancellationError() }
                throw ClaudeError.connection(error)
            }
            // A cancelled task ends the stream early, which must not look like a complete body.
            try Task.checkCancellation()
            return nil
        }
    }

    public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(base: chunks.makeAsyncIterator()) }

    /// Reads the rest of the body.
    public func data() async throws -> Data {
        var all = Data()
        for try await chunk in self { all.append(chunk) }
        return all
    }

    /// Reads the rest of the body into a file, which is created or replaced.
    public func write(to url: URL) async throws {
        try Data().write(to: url)
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        for try await chunk in self { try file.write(contentsOf: chunk) }
    }
}

/// Splits bytes into lines. A line may end with LF, CR or CRLF.
struct LineSplitter {
    private var pending: [UInt8] = []
    private var lastWasCR = false

    mutating func add(_ data: Data) -> [String] {
        var lines: [String] = []
        for byte in data {
            if byte == 0x0A && lastWasCR {
                lastWasCR = false
                continue
            }
            lastWasCR = byte == 0x0D
            if byte == 0x0A || byte == 0x0D {
                lines.append(String(decoding: pending, as: UTF8.self))
                pending.removeAll(keepingCapacity: true)
            } else {
                pending.append(byte)
            }
        }
        return lines
    }

    mutating func finish() -> String? {
        defer { pending = [] }
        return pending.isEmpty ? nil : String(decoding: pending, as: UTF8.self)
    }
}

struct ServerSentEvent: Equatable {
    var name = ""
    var data = ""
}

/// Turns lines into server-sent events.
struct EventParser {
    private var name = ""
    private var data: [String] = []
    private var isFirstLine = true

    /// Returns an event if this line completes one.
    mutating func add(_ line: String) -> ServerSentEvent? {
        var line = line[...]
        if isFirstLine, line.unicodeScalars.first == "\u{FEFF}" { line = Substring(line.unicodeScalars.dropFirst()) }
        isFirstLine = false
        if line.isEmpty {
            defer { (name, data) = ("", []) }
            return data.isEmpty ? nil : ServerSentEvent(name: name, data: data.joined(separator: "\n"))
        }
        let field = line.prefix { $0 != ":" }
        var value = line.dropFirst(field.count + 1)
        if value.first == " " { value = value.dropFirst() }
        switch field {
        case "event": name = String(value)
        case "data": data.append(String(value))
        default: break
        }
        return nil
    }
}

/// The items of a streamed response, as they arrive. Read it once. Cancelling the task that reads it
/// closes the connection.
public struct EventStream<Element: JSONConvertible>: AsyncSequence, Sendable {
    fileprivate enum Format { case events, lines }
    private let bytes: ByteStream
    private let format: Format

    init(events: ByteStream) { (bytes, format) = (events, .events) }
    init(lines: ByteStream) { (bytes, format) = (lines, .lines) }

    public var requestID: String? { bytes.requestID }

    public struct AsyncIterator: AsyncIteratorProtocol {
        fileprivate var base: ByteStream.AsyncIterator
        fileprivate let format: Format
        fileprivate let requestID: String?
        private var splitter = LineSplitter()
        private var parser = EventParser()
        private var lines: ArraySlice<String> = []
        private var isDone = false

        fileprivate init(base: ByteStream.AsyncIterator, format: Format, requestID: String?) {
            (self.base, self.format, self.requestID) = (base, format, requestID)
        }

        public mutating func next() async throws -> Element? {
            while true {
                while let line = lines.popFirst() {
                    if let item = try item(from: line) { return item }
                }
                if isDone { return nil }
                if let chunk = try await base.next() {
                    lines = splitter.add(chunk)[...]
                } else {
                    isDone = true
                    lines = splitter.finish().map { [$0] } ?? []
                }
            }
        }

        private mutating func item(from line: String) throws -> Element? {
            let text: String
            switch format {
            case .lines:
                if line.allSatisfy(\.isWhitespace) { return nil }
                text = line
            case .events:
                guard let event = parser.add(line), event.name != "ping" else { return nil }
                text = event.data
                if event.name == "error" {
                    let body = try? JSONValue(parsing: text)
                    throw ClaudeError.api(APIError(status: nil, body: body, text: text, requestID: requestID))
                }
            }
            do { return try Element(json: JSONValue(parsing: text)) } catch {
                throw ClaudeError.decoding(reason: String(describing: error), requestID: requestID)
            }
        }
    }

    public func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(base: bytes.makeAsyncIterator(), format: format, requestID: requestID)
    }
}
