import Foundation

struct UpstreamHeaders: Sendable {
    let status: Int
    let contentType: String
}

/// Pull-based upstream transport. Production uses GatewayTransport; tests may inject
/// a deterministic bounded source without changing the router's streaming loop.
protocol GatewayTransporting: AnyObject, Sendable {
    func open(_ request: URLRequest) async throws -> UpstreamHeaders
    func next() async throws -> Data?
    func cancel()
}

typealias GatewayTransportFactory = @Sendable (GatewayNetworkPolicy) -> GatewayTransporting

/// A bounded pull mailbox. The URLSession task stays suspended while the consumer sends a chunk.
/// Already queued delegate callbacks are bounded too; overflow aborts instead of growing memory.
final class GatewayTransport: NSObject, URLSessionDataDelegate, @unchecked Sendable, GatewayTransporting {
    static let maximumBufferedBytes = 256 * 1024
    private let networkPolicy: GatewayNetworkPolicy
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

    init(networkPolicy: GatewayNetworkPolicy = GatewayNetworkPolicy()) {
        self.networkPolicy = networkPolicy
    }

    func open(_ request: URLRequest) async throws -> UpstreamHeaders {
        // Validate before creating a task or registering a continuation. Never throw while locked.
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil; config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil; config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.httpMaximumConnectionsPerHost = 1
        config.httpShouldUsePipelining = false
        config.timeoutIntervalForRequest = request.timeoutInterval
        config.timeoutIntervalForResource = request.timeoutInterval
        try networkPolicy.apply(to: config, for: request.url)
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                guard !started, !ended else {
                    lock.unlock(); continuation.resume(throwing: CancellationError()); return
                }
                started = true; headerWaiter = continuation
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

/// Diagnostic-only SSE parser. Never rewrites bytes, and never dispatches a partial event at EOF.
struct SSECompletionTracker {
    private let protocolKind: GatewayProtocol
    private static let maximumLineBytes = 4096
    private static let maximumEventBytes = 64 * 1024
    private var line = [UInt8]()
    private var lineOverflow = false
    private var eventOverflow = false
    private var eventName = ""
    private var eventData = Data()
    private var hasData = false
    private var skipLF = false
    private var failed = false
    private(set) var completed = false

    init(protocolKind: GatewayProtocol) { self.protocolKind = protocolKind }

    mutating func consume(_ chunk: Data) {
        for byte in chunk {
            if byte == 10 && skipLF { skipLF = false; continue }
            skipLF = false
            if byte == 10 || byte == 13 {
                inspectLine()
                line.removeAll(keepingCapacity: true); lineOverflow = false
                skipLF = byte == 13
            } else if line.count < Self.maximumLineBytes {
                line.append(byte)
            } else { lineOverflow = true }
        }
    }

    private mutating func inspectLine() {
        guard !lineOverflow else { eventOverflow = true; return }
        if line.isEmpty { inspectEvent(); return }
        guard line.first != 58 else { return } // SSE comment
        guard let text = String(bytes: line, encoding: .utf8) else { eventOverflow = true; return }
        let split = text.firstIndex(of: ":") ?? text.endIndex
        let field = text[..<split]
        var value = split == text.endIndex ? text[split...] : text[text.index(after: split)...]
        if value.first == " " { value = value.dropFirst() }
        if field == "event" { eventName = String(value) }
        if field == "data" {
            let bytes = Data(value.utf8)
            guard bytes.count < Self.maximumEventBytes - eventData.count else { eventOverflow = true; return }
            eventData.append(bytes); eventData.append(10); hasData = true
        }
    }

    private mutating func inspectEvent() {
        defer {
            eventName = ""; eventData.removeAll(keepingCapacity: true)
            hasData = false; eventOverflow = false
        }
        guard !eventOverflow, hasData else { return }
        eventData.removeLast() // SSE joins data fields with LF, excluding the final LF.
        if protocolKind == .chat {
            if !failed && eventData == Data("[DONE]".utf8) { completed = true }
            return
        }
        guard let object = (try? JSONSerialization.jsonObject(with: eventData)) as? [String: Any],
              let type = object["type"] as? String else { return }
        if ["response.failed", "response.incomplete", "error"].contains(eventName) ||
            ["response.failed", "response.incomplete", "error"].contains(type) {
            failed = true; completed = false; return
        }
        guard !failed else { return }
        switch protocolKind {
        case .responses:
            let response = object["response"] as? [String: Any]
            if eventName == "response.completed", type == "response.completed",
               response?["status"] as? String == "completed" { completed = true }
        case .messages:
            if eventName == "message_stop", type == "message_stop" { completed = true }
        case .chat: break
        }
    }
}
