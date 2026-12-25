#if PAKFLIX_GATEWAY_TEST
import Foundation
import Security

/// Synthetic driver only: per-process anchor, never installed in any trust store.
/// Strict SSL hostname evaluation is retained. Ordinary test-app login cannot set it.
final class GatewayFixtureTLS: @unchecked Sendable {
    static let shared = GatewayFixtureTLS()
    private let lock = NSLock()
    private var anchor: SecCertificate?
    func install(_ data: Data?) throws {
        let value = data.flatMap { SecCertificateCreateWithData(nil,$0 as CFData) }
        guard data == nil || value != nil else { throw GatewayError.invalidRequest }
        lock.lock(); anchor = value; lock.unlock()
    }
    func respond(_ challenge: URLAuthenticationChallenge, _ done: (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) -> Bool {
        lock.lock(); let anchor = self.anchor; lock.unlock()
        let host=challenge.protectionSpace.host
        guard let anchor, ["127.0.0.1","::1","[::1]"].contains(host),challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust else { return false }
        guard let trust=challenge.protectionSpace.serverTrust,
              SecTrustSetPolicies(trust,SecPolicyCreateSSL(true,host as CFString)) == errSecSuccess,
              SecTrustSetAnchorCertificates(trust,[anchor] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust,true) == errSecSuccess,
              SecTrustEvaluateWithError(trust,nil) else { done(.cancelAuthenticationChallenge,nil);return true }
        done(.useCredential,URLCredential(trust:trust));return true
    }
}
#endif
