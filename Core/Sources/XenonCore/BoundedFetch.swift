import Foundation

extension URLSessionConfiguration {
    /// For a request that must not carry or keep anything about the user: no cookies, sign-ins or cached answers.
    public static func xenonEphemeral(timeout: TimeInterval = 60) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral.withoutStoredData()
        configuration.timeoutIntervalForRequest = timeout
        return configuration
    }

    /// Turns off cookies, sign-ins and cached answers here, for a configuration that cannot be ephemeral.
    public func withoutStoredData() -> Self {
        httpCookieStorage = nil
        httpShouldSetCookies = false
        httpCookieAcceptPolicy = .never
        urlCredentialStorage = nil
        urlCache = nil
        return self
    }
}

extension URLSession {
    /// The answer to `request`, given up on as soon as it is known to be larger than `maxBytes`.
    ///
    /// `accepting` judges the answer's headers before any of its body is read. `receiving` is told the size of each
    /// part as it arrives, and stops the download by throwing.
    public func boundedData(
        for request: URLRequest, maxBytes: Int, requireSuccess: Bool = true, followRedirects: Bool = true,
        accepting: @escaping @Sendable (URLResponse) -> Bool = { _ in true },
        receiving: (Int) async throws -> Void = { _ in }
    ) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        let (parts, arrivals) = AsyncThrowingStream<Data, any Error>.makeStream()
        let task = dataTask(with: request)
        task.delegate = BoundedReceiver(room: maxBytes, followRedirects: followRedirects, arrivals: arrivals) { response in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            return (!requireSuccess || (200..<300).contains(status)) && accepting(response)
        }
        defer { task.cancel() }
        task.resume()
        var data = Data()
        for try await part in parts {
            try await receiving(part.count)
            data.append(part)
        }
        // Cancelling this task ends the stream without an error.
        try Task.checkCancellation()
        guard let response = task.response else { throw URLError(.badServerResponse) }
        return (data, response)
    }

    /// Where `url` redirects, without going there. Nil when it answers with anything else.
    public func redirect(from url: URL) async -> URL? {
        let answer = try? await boundedData(for: URLRequest(url: url), maxBytes: 64 * 1024, requireSuccess: false,
                                            followRedirects: false) { response in
            (300..<400).contains((response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        return (answer?.1 as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location")
            .flatMap { URL(string: $0, relativeTo: url)?.absoluteURL }
    }
}

/// Hands over whole parts of a body, never more than there is room for. `URLSession.bytes` suspends once a byte.
/// Unchecked because the session calls its delegates one at a time, and nothing else reads `room`.
private final class BoundedReceiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private var room: Int
    private let followRedirects: Bool
    private let arrivals: AsyncThrowingStream<Data, any Error>.Continuation
    private let accepting: @Sendable (URLResponse) -> Bool

    init(room: Int, followRedirects: Bool, arrivals: AsyncThrowingStream<Data, any Error>.Continuation,
         accepting: @escaping @Sendable (URLResponse) -> Bool) {
        self.room = room
        self.followRedirects = followRedirects
        self.arrivals = arrivals
        self.accepting = accepting
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(followRedirects ? request : nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let refusal: URLError.Code? = !accepting(response) ? .badServerResponse
            : response.expectedContentLength > Int64(room) ? .dataLengthExceedsMaximum : nil
        if let refusal { arrivals.finish(throwing: URLError(refusal)) }
        completionHandler(refusal == nil ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard room >= 0 else { return }
        // What fits was delivered, so the caller still hears of it before the refusal.
        arrivals.yield(data.prefix(room))
        room -= data.count
        guard room < 0 else { return }
        arrivals.finish(throwing: URLError(.dataLengthExceedsMaximum))
        dataTask.cancel()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        arrivals.finish(throwing: error)
    }
}
