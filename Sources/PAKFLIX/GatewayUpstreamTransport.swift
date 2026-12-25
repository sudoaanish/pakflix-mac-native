import Foundation

/// One serial Foundation delegate queue per active request, capped by gateway
/// concurrency. Backpressure may block that queue, never MainActor or the actor.
final class GatewayUpstreamTransport: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let chunks: AsyncThrowingStream<Data, Error>
    private let sink: AsyncThrowingStream<Data, Error>.Continuation
    private let lease: PlaybackMediaLease
    private let timeout: Double
    private let lock = NSLock()
    private let consumed = DispatchSemaphore(value: 0)
    private var network: URLSession?
    private var task: URLSessionDataTask?
    private var waiter: CheckedContinuation<HTTPURLResponse, Error>?
    private var closed = false
    private var redirects = 0
    private var failure: GatewayError?
    private var callback: UUID?
    private var largest = 0
    var largestChunk: Int { lock.lock(); defer { lock.unlock() }; return largest }
    init(lease: PlaybackMediaLease, timeout: Double) {
        self.lease = lease; self.timeout = timeout
        var continuation: AsyncThrowingStream<Data, Error>.Continuation!
        chunks = AsyncThrowingStream(bufferingPolicy: .bufferingOldest(1)) { continuation = $0 }; sink = continuation
        super.init()
        callback = lease.onRevocation { [weak self] in self?.cancel() }
    }
    func open(url: URL, method: String, range: GatewayByteRange?) async throws -> HTTPURLResponse {
        var request = try lease.authority.request(url: url, method: method, range: range?.header)
        request.timeoutInterval = timeout
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { done in
                lock.lock()
                guard !closed else { lock.unlock(); done.resume(throwing: GatewayError.revoked); return }
                waiter = done
                let config = URLSessionConfiguration.ephemeral
                config.httpCookieStorage = nil; config.urlCredentialStorage = nil; config.urlCache = nil
                config.httpShouldSetCookies = false; config.httpAdditionalHeaders = nil; config.connectionProxyDictionary = [:]
                config.requestCachePolicy = .reloadIgnoringLocalCacheData
                config.timeoutIntervalForRequest = timeout; config.timeoutIntervalForResource = 604_800
                let queue = OperationQueue(); queue.maxConcurrentOperationCount = 1
                network = URLSession(configuration: config, delegate: self, delegateQueue: queue)
                task = network!.dataTask(with: request)
                let starting = task!; lock.unlock()
                do { try lease.perform { try lease.authority.authorized { starting.resume() } } }
                catch {
                    lock.lock(); let pending = waiter; waiter = nil; lock.unlock()
                    pending?.resume(throwing: GatewayError.revoked)
                }
            }
        }, onCancel: { self.cancel() })
    }
    func acknowledge() { consumed.signal() }
    func cancel() {
        lock.lock(); closed = true
        let network = self.network; self.network = nil; let task = self.task; self.task = nil
        let waiter = self.waiter; self.waiter = nil; lock.unlock()
        waiter?.resume(throwing: GatewayError.revoked); sink.finish(throwing: GatewayError.revoked)
        consumed.signal(); task?.cancel(); network?.invalidateAndCancel()
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        lock.lock(); redirects += 1; let count = redirects; let closed = self.closed; lock.unlock()
        do {
            guard !closed, count <= 8, let url = request.url, [301,302,303,307,308].contains(response.statusCode),
                  ["GET", "HEAD"].contains(request.httpMethod ?? "") else { throw GatewayError.unauthorized }
            // Shared policy validates each destination before credentials exist
            // on that new request. Never copy client or proposed redirect auth.
            var safe = try lease.authority.request(url: url, method: request.httpMethod!, range: request.value(forHTTPHeaderField: "Range"))
            safe.timeoutInterval = timeout
            try lease.perform { try lease.authority.authorized { completionHandler(safe) } }
        } catch {
            lock.lock(); failure = .unauthorized; lock.unlock(); completionHandler(nil)
        }
    }
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) { challengeResponse(challenge, completionHandler) }
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) { challengeResponse(challenge, completionHandler) }
    private func challengeResponse(_ challenge: URLAuthenticationChallenge, _ done: (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
#if PAKFLIX_GATEWAY_TEST
        if GatewayFixtureTLS.shared.respond(challenge, done) { return }
#endif
        // Ordinary builds always retain platform trust validation.
        done(challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock(); let waiter = self.waiter; self.waiter = nil; let failure = self.failure; let closed = self.closed; lock.unlock()
        if !closed, failure == nil, lease.isActive, let http = response as? HTTPURLResponse, let final = http.url,
           (try? lease.authority.policy.validate(final)) != nil {
            waiter?.resume(returning: http); completionHandler(.allow)
        } else { waiter?.resume(throwing: failure ?? .revoked); completionHandler(.cancel) }
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock(); largest = max(largest, data.count); let closed = self.closed; lock.unlock()
        guard !closed, lease.isActive, data.count <= 8_388_608 else { sink.finish(throwing: GatewayError.capacity); dataTask.cancel(); return }
        dataTask.suspend()
        switch sink.yield(data) {
        case .enqueued:
            if consumed.wait(timeout: .now() + timeout) == .success {
                do { try lease.perform { try lease.authority.authorized { dataTask.resume() } } }
                catch { sink.finish(throwing: GatewayError.revoked); dataTask.cancel() }
            } else { sink.finish(throwing: GatewayError.transport); dataTask.cancel() }
        case .dropped, .terminated: sink.finish(throwing: GatewayError.capacity); dataTask.cancel()
        @unknown default: sink.finish(throwing: GatewayError.capacity); dataTask.cancel()
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock(); let waiter = self.waiter; self.waiter = nil; let failure = self.failure; lock.unlock()
        if error != nil || failure != nil { waiter?.resume(throwing: failure ?? .transport); sink.finish(throwing: failure ?? .transport) }
        else { waiter?.resume(throwing: GatewayError.invalidResponse); sink.finish() }
    }
    deinit { if let callback { lease.removeCallback(callback) }; cancel() }
}
