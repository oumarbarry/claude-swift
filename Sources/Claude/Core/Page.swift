/// One page of a list. ``all`` goes on to the next pages by itself.
///
///     for try await model in try await client.models.list().all { … }
public struct Page<Item: JSONConvertible>: Sendable {
    public let items: [Item]
    /// The other fields of the page, such as `has_more`.
    public let fields: JSONObject
    private let request: APIRequest
    private let client: ClaudeClient

    package init(_ request: APIRequest, _ client: ClaudeClient) async throws {
        var fields: JSONObject = try await client.json(request)
        do {
            items = try JSONMismatch.at("data") { try [Item]?(json: fields["data"] ?? .null) ?? [] }
        } catch {
            throw ClaudeError.decoding(reason: String(describing: error), requestID: nil)
        }
        fields["data"] = nil
        (self.fields, self.request, self.client) = (fields, request, client)
    }

    public var hasNextPage: Bool { nextCursor != nil }

    /// The query parameter and the value that ask for the next page.
    var nextCursor: (name: String, value: String)? {
        if fields["has_more"]?.boolValue == false { return nil }
        func cursor(_ field: String, _ name: String) -> (name: String, value: String)? {
            fields[field]?.stringValue.flatMap { $0.isEmpty ? nil : (name, $0) }
        }
        if let page = cursor("next_page", "page") { return page }
        // A list that started from `before_id` goes on toward earlier items.
        return request.query.contains { $0.name == "before_id" }
            ? cursor("first_id", "before_id") : cursor("last_id", "after_id")
    }

    /// Returns `nil` after the last page.
    public func next() async throws -> Page? {
        guard let cursor = nextCursor else { return nil }
        var request = request
        request.query.removeAll { ["page", "before_id", "after_id"].contains($0.name) }
        request.query.append(cursor)
        return try await Page(request, client)
    }

    /// The items of this page and of all the next ones, which are requested when needed.
    public var all: AllItems { AllItems(first: self) }

    public struct AllItems: AsyncSequence, Sendable {
        public typealias Element = Item
        let first: Page

        public struct AsyncIterator: AsyncIteratorProtocol {
            var page: Page
            var offset = 0
            public mutating func next() async throws -> Item? {
                while offset == page.items.count {
                    guard let following = try await page.next() else { return nil }
                    (page, offset) = (following, 0)
                }
                defer { offset += 1 }
                return page.items[offset]
            }
        }
        public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(page: first) }
    }
}
