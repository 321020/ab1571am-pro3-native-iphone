import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Request-scoped and deliberately not a shared session. Both download and support
/// have fixed destinations and bounded responses. A redirect never gets the body.
struct HTTPStream {
    enum Event: Sendable {
        case response(HTTPURLResponse)
        case data(Data)
        case sent(Int64)
    }
    typealias Events = AsyncThrowingStream<Event, Error>
    typealias Open = @MainActor (URLRequest, TimeInterval?, Int) -> HTTPStream
    let events: Events
    let cancel: @Sendable () -> Void

    static func configuration(idle: TimeInterval, total: TimeInterval?) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = idle
        if let total { config.timeoutIntervalForResource = total }
        return config
    }

    static func open(_ request: URLRequest, total: TimeInterval?, limit: Int) -> HTTPStream {
        let config = configuration(idle: request.timeoutInterval, total: total)
        let (events, sink) = Events.makeStream()
        let delegate = Receiver(sink, limit: limit)
        // The default delegate queue is serial. Each receiver owns exactly one task.
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        let task = session.dataTask(with: request)
        task.resume()
        return HTTPStream(events: events) { session.invalidateAndCancel() }
    }
}

private final class Receiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let sink: HTTPStream.Events.Continuation
    private var remaining: Int
    init(_ sink: HTTPStream.Events.Continuation, limit: Int) {
        self.sink = sink
        remaining = limit
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            sink.finish(throwing: URLError(.badServerResponse))
            completionHandler(.cancel)
            return
        }
        sink.yield(.response(http))
        completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard data.count <= remaining else {
            sink.finish(throwing: URLError(.dataLengthExceedsMaximum))
            dataTask.cancel()
            return
        }
        remaining -= data.count
        if !data.isEmpty { sink.yield(.data(data)) }
    }
    func urlSession(
        _ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64, totalBytesExpectedToSend: Int64
    ) {
        sink.yield(.sent(totalBytesSent))
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        sink.finish(throwing: error)
    }
}
