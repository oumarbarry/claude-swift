import Foundation

/// Sends HTTP requests. Implement it to test without a network, or to route requests yourself.
public protocol HTTPTransport: Sendable {
    /// Returns once the headers have arrived. The body follows in chunks of any size.
    func send(_ request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>)
}

/// The default transport.
public struct URLSessionTransport: HTTPTransport {
    private let session: URLSession

    public init(configuration: URLSessionConfiguration = .ephemeral) {
        session = URLSession(configuration: configuration)
    }

    public func send(_ request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>) {
        let task = session.dataTask(with: request)
        let (body, chunks) = AsyncThrowingStream.makeStream(of: Data.self)
        // ponytail: chunks are buffered without a limit; suspend the task if huge downloads need it.
        chunks.onTermination = { _ in task.cancel() }
        let response = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { head in
                task.delegate = TaskDelegate(head: head, chunks: chunks, origin: request.url)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
        return (response, body)
    }
}

/// `URLSession` calls a delegate on one serial queue, so its state needs no lock.
private final class TaskDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private var head: CheckedContinuation<HTTPURLResponse, any Error>?
    private let chunks: AsyncThrowingStream<Data, any Error>.Continuation
    private let origin: URL?

    init(
        head: CheckedContinuation<HTTPURLResponse, any Error>,
        chunks: AsyncThrowingStream<Data, any Error>.Continuation, origin: URL?
    ) {
        (self.head, self.chunks, self.origin) = (head, chunks, origin)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        if let response = response as? HTTPURLResponse {
            head?.resume(returning: response)
        } else {
            head?.resume(throwing: URLError(.badServerResponse))
        }
        head = nil
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        chunks.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        head?.resume(throwing: error ?? URLError(.badServerResponse))
        head = nil
        chunks.finish(throwing: error)
    }

    /// `URLSession` would send `x-api-key` along to whichever host a redirect names.
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        let target = request.url
        let sameOrigin = target?.scheme == origin?.scheme && target?.host == origin?.host && target?.port == origin?.port
        completionHandler(sameOrigin ? request : nil)
    }
}
