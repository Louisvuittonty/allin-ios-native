import Foundation

struct UpstreamHeaders {
    let status: Int
    let contentType: String
}

/// A bounded pull mailbox. The URLSession task stays suspended while the consumer sends a chunk.
/// Already queued delegate callbacks are bounded too; overflow aborts instead of growing memory.
final class GatewayTransport: NSObject, URLSessionDataDelegate {
    static let maximumBufferedBytes = 256 * 1024
    private let lock = NSLock()
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var headerWaiter: CheckedContinuation<UpstreamHeaders, Error>?
    private var bodyWaiter: CheckedContinuation<Data?, Error>?
    private var chunks: [Data] = []
    private var buffered = 0
    private var ended = false
    private var failure: Error?
    private var suspended = false
    private var started = false

    func open(_ request: URLRequest) async throws -> UpstreamHeaders {
        try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                guard !started, !ended else {
                    lock.unlock(); continuation.resume(throwing: CancellationError()); return
                }
                started = true; headerWaiter = continuation
                let config = URLSessionConfiguration.ephemeral
                config.urlCache = nil; config.requestCachePolicy = .reloadIgnoringLocalCacheData
                config.httpCookieStorage = nil; config.httpShouldSetCookies = false
                config.urlCredentialStorage = nil
                config.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
                                                   "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0]
                config.httpMaximumConnectionsPerHost = 1
                config.httpShouldUsePipelining = false
                config.timeoutIntervalForRequest = request.timeoutInterval
                config.timeoutIntervalForResource = request.timeoutInterval
                let queue = OperationQueue(); queue.name = "allin.gateway.upstream"; queue.maxConcurrentOperationCount = 1
                let urlSession = URLSession(configuration: config, delegate: self, delegateQueue: queue)
                // A one-shot body stream cannot be silently recreated for an authentication
                // retry or connection retry after an unknown POST outcome.
                var oneShot = request
                if let body = request.httpBody {
                    oneShot.httpBody = nil
                    oneShot.httpBodyStream = InputStream(data: body)
                    oneShot.setValue(String(body.count), forHTTPHeaderField: "Content-Length")
                }
                let dataTask = urlSession.dataTask(with: oneShot)
                session = urlSession; task = dataTask
                lock.unlock(); dataTask.resume()
            }
        }, onCancel: { self.cancel() })
    }

    /// Only one consumer may call next; requesting the next chunk acknowledges the previous one.
    func next() async throws -> Data? {
        try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if !chunks.isEmpty {
                    let chunk = chunks.removeFirst(); buffered -= chunk.count
                    lock.unlock(); continuation.resume(returning: chunk); return
                }
                if ended {
                    let error = failure; lock.unlock()
                    if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: nil) }
                    return
                }
                guard bodyWaiter == nil else {
                    lock.unlock(); continuation.resume(throwing: GatewayFailure(502, "concurrent upstream reads")); return
                }
                bodyWaiter = continuation
                let resume = suspended ? task : nil; suspended = false
                lock.unlock(); resume?.resume()
            }
        }, onCancel: { self.cancel() })
    }

    func cancel() { terminate(CancellationError(), cancelTask: true) }

    func urlSession(_ session: URLSession, task: URLSessionTask, needNewBodyStream completionHandler: @escaping (InputStream?) -> Void) {
        completionHandler(nil) // Never replay an inference upload.
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
        } else { completionHandler(.cancelAuthenticationChallenge, nil) }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel); terminate(GatewayFailure(502, "invalid upstream response"), cancelTask: true); return
        }
        let type = (http.value(forHTTPHeaderField: "Content-Type") ?? "")
            .components(separatedBy: ";")[0].trimmingCharacters(in: .whitespaces).lowercased()
        lock.lock(); let waiter = headerWaiter; headerWaiter = nil; let cancelled = ended; lock.unlock()
        completionHandler(cancelled ? .cancel : .allow)
        waiter?.resume(returning: UpstreamHeaders(status: http.statusCode, contentType: type))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        guard !ended else { lock.unlock(); return }
        guard data.count <= Self.maximumBufferedBytes - buffered else {
            lock.unlock(); terminate(GatewayFailure(502, "upstream buffer limit exceeded"), cancelTask: true); return
        }
        if !suspended { dataTask.suspend(); suspended = true }
        if let waiter = bodyWaiter {
            bodyWaiter = nil; lock.unlock(); waiter.resume(returning: data)
        } else {
            chunks.append(data); buffered += data.count; lock.unlock()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        terminate(error, cancelTask: false)
    }

    private func terminate(_ error: Error?, cancelTask: Bool) {
        lock.lock()
        guard !ended else { lock.unlock(); return }
        ended = true; failure = error
        let header = headerWaiter; headerWaiter = nil
        let body = bodyWaiter; bodyWaiter = nil
        let current = task; task = nil
        let urlSession = session; session = nil
        if cancelTask { chunks.removeAll(); buffered = 0 }
        lock.unlock()
        header?.resume(throwing: error ?? GatewayFailure(502, "upstream ended before headers"))
        if let error { body?.resume(throwing: error) } else { body?.resume(returning: nil) }
        if cancelTask { current?.cancel(); urlSession?.invalidateAndCancel() }
        else { urlSession?.finishTasksAndInvalidate() }
    }
}
