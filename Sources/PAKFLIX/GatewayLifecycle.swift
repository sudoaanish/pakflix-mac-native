import Foundation
import Security

enum GatewayError: String, Error, LocalizedError, Sendable {
    case unauthorized, expired, revoked, capacity, invalidRequest, invalidResponse, unsupportedPlaylist, cycle, transport, truncated
    var errorDescription: String? { "Media gateway: \(rawValue)." }
    var status: Int {
        switch self {
        case .capacity: return 503
        case .transport, .invalidResponse, .truncated: return 502
        case .expired, .revoked: return 410
        case .unauthorized, .invalidRequest, .unsupportedPlaylist, .cycle: return 403
        }
    }
}

struct GatewayConfiguration: Sendable {
    var idleSeconds: Double = 120
    var maximumSeconds: Double = 43_200
    var maximumClients = 8
    var cacheEntries = 256
    var cacheBytes = 4 * 1_048_576
    var maximumURLBytes = 2048
    var maximumReferences = 20_000
    var maximumPlaylistBytes = 4 * 1_048_576
    var maximumRewrittenBytes = 16 * 1_048_576
    var mintBudgetPerMinute = 64_000
    var maximumDepth = 8
    var headerTimeoutSeconds: Double = 10
    var upstreamTimeoutSeconds: Double = 30
    func validate() throws {
        guard idleSeconds.isFinite, maximumSeconds.isFinite, idleSeconds > 0, maximumSeconds >= idleSeconds, maximumSeconds <= 604_800,
              (1...16).contains(maximumClients), (1...4096).contains(cacheEntries), (4096...16*1_048_576).contains(cacheBytes),
              (128...2048).contains(maximumURLBytes), (1...20_000).contains(maximumReferences), (1...8).contains(maximumDepth),
              (128...4*1_048_576).contains(maximumPlaylistBytes), (128...16*1_048_576).contains(maximumRewrittenBytes),
              (1...1_000_000).contains(mintBudgetPerMinute), headerTimeoutSeconds > 0, headerTimeoutSeconds <= 60,
              upstreamTimeoutSeconds > 0, upstreamTimeoutSeconds <= 60 else { throw GatewayError.invalidRequest }
    }
}

protocol GatewayClock: Sendable { var now: UInt64 { get } }
struct GatewaySystemClock: GatewayClock { var now: UInt64 { DispatchTime.now().uptimeNanoseconds } }
func gatewayNanoseconds(_ seconds: Double) -> UInt64 { UInt64(seconds * 1e9) }
func gatewayRandom() throws -> String {
    var bytes = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw GatewayError.capacity }
    return bytes.map { String(format: "%02x", $0) }.joined()
}

/// This capability borrows a live login context; it never restores/persists a
/// session or stores a second reusable token. All callers use the same policy.
final class GatewaySessionAuthority: @unchecked Sendable {
    private weak var context: SessionContext?
    let sessionID: UUID
    let policy: NetworkPolicy
    init(context: SessionContext) throws {
        try context.check(); self.context = context; sessionID = context.id; policy = try context.policy
    }
    var active: Bool { context?.isValid == true }
    func authorized<T>(_ action: () throws -> T) throws -> T {
        guard let context else { throw GatewayError.revoked }
        return try context.commit(action)
    }
    func request(url: URL, method: String, range: String?) throws -> URLRequest {
        try authorized {
            guard let context else { throw GatewayError.revoked }
            let clean = try policy.credentialFreeMediaURL(url)
            var request = try policy.request(clean.absoluteString, session: context.session, tokenHeader: true)
            request.httpMethod = method; request.httpShouldHandleCookies = false
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            request.setValue(range, forHTTPHeaderField: "Range")
            return request
        }
    }
    func containsCredential(_ text: String) throws -> Bool {
        try authorized { guard let context else { throw GatewayError.revoked }; return text.contains(context.session.accessToken) }
    }
    func observe(_ callback: @escaping @Sendable () -> Void) -> UUID? { context?.observeInvalidation(callback) }
    func removeObserver(_ id: UUID) { context?.removeInvalidationObserver(id) }
    func rejected() { context?.authenticationRejected() }
}

/// Lock protects the authorization/revocation linearization point. Callbacks
/// execute after unlocking; transport cancellation must never invert lock order.
final class PlaybackMediaLease: @unchecked Sendable {
    enum State: String, Sendable { case active, expired, revoked }
    let playbackID = UUID()
    let authority: GatewaySessionAuthority
    private let clock: any GatewayClock
    private let idle: UInt64, maximum: UInt64, started: UInt64
    private let lock = NSLock()
    private var renewed: UInt64
    private var state: State = .active
    private var callbacks: [UUID: @Sendable () -> Void] = [:]
    private var observer: UUID?
    init(authority: GatewaySessionAuthority, configuration: GatewayConfiguration, clock: any GatewayClock) throws {
        try configuration.validate()
        self.authority = authority; self.clock = clock; idle = gatewayNanoseconds(configuration.idleSeconds)
        maximum = gatewayNanoseconds(configuration.maximumSeconds); started = clock.now; renewed = started
        observer = authority.observe { [weak self] in self?.revoke() }
        if !authority.active { revoke() }
    }
    private func checkedState() -> State {
        let now = clock.now
        guard authority.active else { return .revoked }
        // A test clock moving backwards cannot extend or revive a lease.
        guard now >= renewed, now >= started, now - renewed < idle, now - started < maximum else { return .expired }
        return .active
    }
    func perform<T>(_ body: () throws -> T) throws -> T {
        lock.lock()
        if state == .active { state = checkedState() }
        guard state == .active else {
            let reason = state; let actions = Array(callbacks.values); callbacks.removeAll(); lock.unlock()
            actions.forEach { $0() }; throw reason == .expired ? GatewayError.expired : GatewayError.revoked
        }
        defer { lock.unlock() }
        return try body()
    }
    var isActive: Bool { (try? perform { true }) == true }
    var remainingNanoseconds: UInt64 {
        (try? perform {
            let now = clock.now
            guard now >= renewed, now >= started, now - renewed < idle, now - started < maximum else { return UInt64(0) }
            return min(idle - (now - renewed), maximum - (now - started))
        }) ?? 0
    }
    func renew() throws { try perform { renewed = clock.now } }
    func revoke() {
        lock.lock(); state = .revoked; let actions = Array(callbacks.values); callbacks.removeAll(); lock.unlock()
        actions.forEach { $0() }
    }
    func onRevocation(_ callback: @escaping @Sendable () -> Void) -> UUID? {
        lock.lock()
        if state == .active { state = checkedState() }
        guard state == .active else { lock.unlock(); callback(); return nil }
        let key = UUID(); callbacks[key] = callback; lock.unlock(); return key
    }
    func removeCallback(_ id: UUID) { lock.lock(); callbacks[id] = nil; lock.unlock() }
    deinit { if let observer { authority.removeObserver(observer) }; revoke() }
}
