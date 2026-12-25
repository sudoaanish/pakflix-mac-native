import Foundation

protocol SessionTransport: AnyObject, Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
    func cancel()
}
/// One delegate per task binds every redirect to its initial origin and lifetime.
/// No shared mutable "current user" on the URLSession delegate.
final class AuthenticatedRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let origin: NetworkOrigin
    private let original: URLRequest
    private let active: @Sendable () -> Bool
    private let lock = NSLock()
    private var redirects = 0
    private var blocked: NetworkPolicyError?
    init(request: URLRequest, active: @escaping @Sendable () -> Bool = { true }) throws {
        guard let url = request.url else { throw NetworkPolicyError.invalidURL }
        _ = try NetworkPolicy.parseAbsolute(url.absoluteString)
        origin = try NetworkOrigin(url: url); original = request; self.active = active
    }
    var failure: NetworkPolicyError? { lock.lock(); defer { lock.unlock() }; return blocked }
    func redirected(_ request: URLRequest) -> URLRequest? {
        lock.lock(); defer { lock.unlock() }
        guard active(), let url = request.url,
              (try? NetworkPolicy.parseAbsolute(url.absoluteString)) != nil,
              (try? NetworkOrigin(url: url)) == origin else { blocked = .redirectDenied; return nil }
        redirects += 1
        guard redirects <= 8 else { blocked = .redirectLimit; return nil }
        var safe = request
        safe.httpShouldHandleCookies = false
        safe.setValue(nil, forHTTPHeaderField: "Cookie")
        for field in ["Authorization", "X-Emby-Token", "X-MediaBrowser-Token"] {
            safe.setValue(original.value(forHTTPHeaderField: field), forHTTPHeaderField: field)
        }
        return safe
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(redirected(request))
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
#if PAKFLIX_GATEWAY_TEST
        if GatewayFixtureTLS.shared.respond(challenge, completionHandler) { return }
#endif
        // Keep platform TLS validation. Never consult saved HTTP Basic/NTLM or
        // client credentials when Jellyfin token authentication is in use.
        completionHandler(challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
    }
}
final class URLSessionTransport: SessionTransport, @unchecked Sendable {
    private let session: URLSession
    init(configuration: URLSessionConfiguration) {
        let config = configuration.copy() as! URLSessionConfiguration
        config.urlCache = nil; config.httpCookieStorage = nil; config.urlCredentialStorage = nil
        config.httpShouldSetCookies = false
        config.httpAdditionalHeaders = nil
        session = URLSession(configuration: config)
    }
    func data(for request: URLRequest) async throws -> (Data, URLResponse) { try await data(for: request, active: { true }) }
    func data(for request: URLRequest, active: @escaping @Sendable () -> Bool) async throws -> (Data, URLResponse) {
        let delegate = try AuthenticatedRedirectDelegate(request: request, active: active)
        do {
            guard active() else { throw CancellationError() }
            var safe = request; safe.httpShouldHandleCookies = false
            let result = try await session.data(for: safe, delegate: delegate)
            if let failure = delegate.failure { throw failure }
            guard active() else { throw CancellationError() }
            return result
        } catch { if let failure = delegate.failure { throw failure }; throw NetworkPolicy.safeError(error) }
    }
    func bytes(for request: URLRequest, active: @escaping @Sendable () -> Bool) async throws -> (URLSession.AsyncBytes, URLResponse) {
        let delegate = try AuthenticatedRedirectDelegate(request: request, active: active)
        do {
            guard active() else { throw CancellationError() }
            var safe = request; safe.httpShouldHandleCookies = false
            let (bytes, response) = try await session.bytes(for: safe, delegate: delegate)
            if let failure = delegate.failure { bytes.task.cancel(); throw failure }
            guard active() else { bytes.task.cancel(); throw CancellationError() }
            return (bytes, response)
        } catch { if let failure = delegate.failure { throw failure }; throw NetworkPolicy.safeError(error) }
    }
    func cancel() { session.invalidateAndCancel() }
    deinit { session.invalidateAndCancel() }
}

/// A login instance, not just server/user equality. The short lock also makes
/// invalidation atomic with cache publication on image actors.
final class SessionContext: @unchecked Sendable {
    let id = UUID()
    let session: Session
    let transport: SessionTransport
    let subtitleFolder: URL
    var namespace: String { session.serverUrl + "|" + session.userId }
    private let rejected: (@Sendable (SessionContext) -> Void)?
    private let lock = NSLock()
    private var valid = true
    private var invalidationObservers: [UUID: @Sendable () -> Void] = [:]
    init(session: Session, transport: SessionTransport, subtitleRoot: URL = AppEnvironment.current.subtitleRoot, rejected: (@Sendable (SessionContext) -> Void)? = nil) {
        self.session = session; self.transport = transport; self.rejected = rejected
        subtitleFolder = subtitleRoot.appendingPathComponent(id.uuidString, isDirectory: true)
    }
    var policy: NetworkPolicy { get throws { try NetworkPolicy(server: session.serverUrl) } }
    func validate(_ request: URLRequest) throws {
        try check()
        guard let url = request.url else { throw NetworkPolicyError.invalidURL }
        try policy.validate(url)
    }
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try validate(request); try Task.checkCancellation()
        do {
            let result: (Data, URLResponse)
            if let native = transport as? URLSessionTransport {
                result = try await native.data(for: request, active: { [weak self] in self?.isValid == true })
            } else { result = try await transport.data(for: request) }
            try check(); try Task.checkCancellation()
            guard let final = result.1.url else { throw APIError.malformedResponse }
            try policy.validate(final)
            return result
        } catch { try check(); throw NetworkPolicy.safeError(error) }
    }
    var isValid: Bool { lock.lock(); defer { lock.unlock() }; return valid }
    func authenticationRejected() { if isValid { rejected?(self) } }
    func check() throws { guard isValid else { throw CancellationError() } }
    func commit<T>(_ body: () throws -> T) throws -> T {
        lock.lock(); defer { lock.unlock() }
        guard valid else { throw CancellationError() }
        return try body()
    }
    func invalidate() {
        lock.lock(); let wasValid = valid; valid = false
        let callbacks = Array(invalidationObservers.values); invalidationObservers.removeAll(); lock.unlock()
        if wasValid { transport.cancel(); callbacks.forEach { $0() } }
    }
    /// Dormant unless an owned subsystem explicitly subscribes. Callbacks run
    /// outside the session lock so they can synchronously revoke network work.
    func observeInvalidation(_ callback: @escaping @Sendable () -> Void) -> UUID? {
        lock.lock()
        guard valid else { lock.unlock(); callback(); return nil }
        let key = UUID(); invalidationObservers[key] = callback; lock.unlock(); return key
    }
    func removeInvalidationObserver(_ key: UUID) { lock.lock(); invalidationObservers[key] = nil; lock.unlock() }
    deinit { invalidate() }
}
