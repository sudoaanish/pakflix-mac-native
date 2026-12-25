import Foundation
import Darwin

/// No URLs, hosts, query values or server payloads in policy error messages.
enum NetworkPolicyError: LocalizedError, Equatable {
    case invalidURL, unapprovedOrigin, redirectDenied, redirectLimit, invalidCredential
    var errorDescription: String? {
        switch self {
        case .invalidURL: return "The server supplied an invalid or unsupported network address."
        case .unapprovedOrigin: return "This resource is outside the configured Jellyfin server. Cross-origin authentication is disabled."
        case .redirectDenied: return "A redirect left the approved server or the request is no longer active. The request was stopped safely."
        case .redirectLimit: return "The server redirected too many times. Check its proxy configuration and retry."
        case .invalidCredential: return "The saved authentication data is invalid. Sign in again."
        }
    }
}

struct NetworkOrigin: Hashable, Sendable {
    let scheme: String
    let host: String
    let port: Int
    init(url: URL) throws {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              parts.user == nil, parts.password == nil, parts.fragment == nil,
              let rawHost = url.host, !rawHost.isEmpty else { throw NetworkPolicyError.invalidURL }
        let port = parts.port ?? (scheme == "https" ? 443 : 80)
        guard (1...65535).contains(port) else { throw NetworkPolicyError.invalidURL }
        var host = rawHost.lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host.contains(":") {
            var address = in6_addr()
            guard inet_pton(AF_INET6, host, &address) == 1 else { throw NetworkPolicyError.invalidURL }
            var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &address, &text, socklen_t(text.count)) != nil else { throw NetworkPolicyError.invalidURL }
            host = String(cString: text)
        } else {
            if host.hasSuffix(".") { host.removeLast() }
            guard !host.isEmpty, !host.hasSuffix("."), host.utf8.allSatisfy({ ($0 == 45 || $0 == 46 || (48...57).contains($0)) || (97...122).contains($0) }),
                  host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && !$0.hasPrefix("-") && !$0.hasSuffix("-") }) else { throw NetworkPolicyError.invalidURL }
        }
        self.scheme = scheme; self.host = host; self.port = port
    }
}

struct NetworkPolicy: Sendable {
    let server: URL
    let origin: NetworkOrigin
    init(server: String) throws {
        let raw = server.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = try Self.parseAbsolute(raw)
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false), parts.query == nil else { throw NetworkPolicyError.invalidURL }
        self.origin = try NetworkOrigin(url: url)
        var normalized = parts
        normalized.percentEncodedPath = parts.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !normalized.percentEncodedPath.isEmpty { normalized.percentEncodedPath = "/" + normalized.percentEncodedPath }
        guard let server = normalized.url else { throw NetworkPolicyError.invalidURL }
        self.server = server
    }
    static func validateReferenceSyntax(_ raw: String) throws {
        guard !raw.isEmpty, raw.utf8.count <= 16_384,
              !raw.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }),
              !raw.contains("\\") else { throw NetworkPolicyError.invalidURL }
        let bytes = Array(raw.utf8)
        for i in bytes.indices where bytes[i] == 37 {
            guard i + 2 < bytes.count, bytes[(i+1)...(i+2)].allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else { throw NetworkPolicyError.invalidURL }
        }
    }
    static func parseAbsolute(_ raw: String) throws -> URL {
        try validateReferenceSyntax(raw)
        guard let marker = raw.range(of: "://") else { throw NetworkPolicyError.invalidURL }
        let authority = raw[marker.upperBound...].prefix { !"/?#".contains($0) }
        // Foundation can return nil for an overflowing explicit port; never
        // reinterpret that as the scheme's default port.
        let portText: Substring?
        if authority.hasPrefix("[") {
            guard let close = authority.firstIndex(of: "]") else { throw NetworkPolicyError.invalidURL }
            let suffix = authority[authority.index(after: close)...]
            guard suffix.isEmpty || suffix.hasPrefix(":") else { throw NetworkPolicyError.invalidURL }
            portText = suffix.isEmpty ? nil : suffix.dropFirst()
        } else {
            let pieces = authority.split(separator: ":", omittingEmptySubsequences: false)
            guard pieces.count <= 2 else { throw NetworkPolicyError.invalidURL }
            portText = pieces.count == 2 ? pieces[1] : nil
        }
        if let portText {
            guard !portText.isEmpty, portText.utf8.allSatisfy({ (48...57).contains($0) }),
                  let port = Int(portText), (1...65535).contains(port) else { throw NetworkPolicyError.invalidURL }
        }
        guard !authority.contains("%"), !authority.contains("@"),
              let components = URLComponents(string: raw), let url = components.url else { throw NetworkPolicyError.invalidURL }
        _ = try NetworkOrigin(url: url)
        return url
    }
    func validate(_ url: URL) throws {
        let checked = try Self.parseAbsolute(url.absoluteString)
        guard try NetworkOrigin(url: checked) == origin else { throw NetworkPolicyError.unapprovedOrigin }
    }
    /// RFC-relative playlist references resolve against the final response URL,
    /// unlike Jellyfin API paths which intentionally preserve the app prefix.
    func resolveMediaReference(_ raw: String, relativeTo base: URL) throws -> URL {
        try validate(base); try Self.validateReferenceSyntax(raw)
        guard let url = URL(string: raw, relativeTo: base)?.absoluteURL else { throw NetworkPolicyError.invalidURL }
        try validate(url); return url
    }
    func credentialFreeMediaURL(_ url: URL) throws -> URL {
        try validate(url)
        guard var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw NetworkPolicyError.invalidURL }
        c.queryItems = c.queryItems?.filter { !Self.isCredentialQuery($0.name) }
        if c.queryItems?.isEmpty == true { c.queryItems = nil }
        guard let clean = c.url else { throw NetworkPolicyError.invalidURL }
        return clean
    }
    /// Jellyfin app-relative paths preserve a configured proxy prefix. A response
    /// already containing that prefix is not prefixed twice. Absolute URLs retain
    /// their path but must independently pass the same origin policy.
    func resolve(_ raw: String) throws -> URL {
        guard !raw.isEmpty else { throw NetworkPolicyError.invalidURL }
        let url: URL
        if raw.hasPrefix("//") { url = try Self.parseAbsolute(origin.scheme + ":" + raw) }
        else if URLComponents(string: raw)?.scheme != nil { url = try Self.parseAbsolute(raw) }
        else {
            guard let relative = URLComponents(string: raw), relative.fragment == nil else { throw NetworkPolicyError.invalidURL }
            var base = URLComponents(url: server, resolvingAgainstBaseURL: false)!
            let prefix = base.percentEncodedPath
            let path = relative.percentEncodedPath
            if path == prefix || (!prefix.isEmpty && path.hasPrefix(prefix + "/")) { base.percentEncodedPath = path }
            else { base.percentEncodedPath = prefix + (path.hasPrefix("/") ? "" : "/") + path }
            base.percentEncodedQuery = relative.percentEncodedQuery
            guard let result = base.url else { throw NetworkPolicyError.invalidURL }
            // Validate raw input before Foundation can repair malformed escaping.
            _ = try Self.parseAbsolute(server.absoluteString + (raw.hasPrefix("/") ? "" : "/") + raw)
            url = result
        }
        try validate(url); return url
    }
    static func isCredentialQuery(_ name: String) -> Bool {
        ["apikey", "accesstoken", "token", "xembytoken", "xmediabrowsertoken", "authorization"].contains(name.lowercased().replacingOccurrences(of: "_", with: "").replacingOccurrences(of: "-", with: ""))
    }
    func authenticatedURL(_ raw: String, token: String) throws -> URL {
        let url = try resolve(raw) // Validate BEFORE reading/inserting any secret.
        guard !token.isEmpty, !token.contains("\r"), !token.contains("\n") else { throw NetworkPolicyError.invalidCredential }
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        parts.queryItems = (parts.queryItems ?? []).filter { !Self.isCredentialQuery($0.name) } + [URLQueryItem(name: "api_key", value: token)]
        guard let result = parts.url else { throw NetworkPolicyError.invalidURL }
        return result
    }
    func request(_ raw: String, session: Session, tokenHeader: Bool = false, queryToken: Bool = false) throws -> URLRequest {
        let url = queryToken ? try authenticatedURL(raw, token: session.accessToken) : try resolve(raw)
        guard !session.accessToken.isEmpty,
              !session.accessToken.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !session.deviceId.contains("\""), !session.deviceId.contains("\\"),
              !session.deviceId.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw NetworkPolicyError.invalidCredential }
        var request = URLRequest(url: url)
        if tokenHeader { request.setValue(session.accessToken, forHTTPHeaderField: "X-Emby-Token") }
        else {
            guard !session.accessToken.contains("\""), !session.accessToken.contains("\\") else { throw NetworkPolicyError.invalidCredential }
            request.setValue("MediaBrowser Client=\"PAKFLIX Mac\", Device=\"macOS\", DeviceId=\"\(session.deviceId)\", Version=\"1.0.0\", Token=\"\(session.accessToken)\"", forHTTPHeaderField: "Authorization")
        }
        return request
    }
    /// Disk key material uses only known non-secret image transformation fields.
    static func cacheIdentity(_ url: URL) -> String {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return "invalid" }
        let allowed = ["maxwidth", "maxheight", "quality", "tag", "format", "fillwidth", "fillheight", "imageindex"]
        parts.queryItems = parts.queryItems?.filter { allowed.contains($0.name.lowercased()) }
        parts.fragment = nil; parts.user = nil; parts.password = nil
        return parts.string ?? "invalid"
    }
    static func validatePublic(_ request: URLRequest) throws {
        guard let url = request.url else { throw NetworkPolicyError.invalidURL }
        _ = try parseAbsolute(url.absoluteString)
        guard ["Authorization", "X-Emby-Token", "X-MediaBrowser-Token", "Cookie", "Proxy-Authorization"].allSatisfy({ request.value(forHTTPHeaderField: $0) == nil }),
              !(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).contains(where: { isCredentialQuery($0.name) }) else { throw NetworkPolicyError.unapprovedOrigin }
    }
    static func safeError(_ error: Error) -> Error {
        if error is CancellationError || error is NetworkPolicyError || error is APIError { return error }
        if let urlError = error as? URLError { return URLError(urlError.code) }
        return APIError.malformedResponse
    }
    static func publicLink(_ raw: String) -> URL? {
        guard let url = try? parseAbsolute(raw), let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              !(parts.queryItems ?? []).contains(where: { isCredentialQuery($0.name) || ["signature", "sig", "x-amz-signature"].contains($0.name.lowercased()) }) else { return nil }
        return url
    }
}
