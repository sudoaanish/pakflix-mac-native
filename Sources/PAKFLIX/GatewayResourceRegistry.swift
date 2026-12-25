import Foundation
import CryptoKit

enum GatewayResourceKind: String, Codable, Sendable { case media, playlist }
struct GatewayResourceDescriptor: Codable, Sendable, Equatable {
    let version: Int
    let address: String
    let kind: GatewayResourceKind
    let ancestors: [String]
    var url: URL { URL(string: address)! } // Constructed/decoded only after validate.
    var fileExtension: String {
        if kind == .playlist { return "m3u8" }
        let value = url.pathExtension.lowercased()
        return !value.isEmpty && value.count <= 8 && value.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) }) ? value : "bin"
    }
    static func fingerprint(_ url: URL) -> String { SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined() }
}

struct GatewayRegistryStatistics: Sendable {
    var entries = 0, bytes = 0, pinned = 0, evictions = 0, reconstructions = 0, minted = 0, peakEntries = 0
}

/// Actor-confined cache, not an ever-growing authorization map. AEAD-sealed
/// descriptors can be reconstructed after eviction, so old playlist URLs remain
/// seekable without retaining an entry for every segment. Keys die with playback.
struct GatewayResourceRegistry {
    private struct Entry {
        let descriptor: GatewayResourceDescriptor
        let identity: String
        let cost: Int
        var lastUsed: UInt64
        var pins: Int
    }
    private let authority: GatewaySessionAuthority
    private let key = SymmetricKey(size: .bits256)
    private let associatedData: Data
    private let configuration: GatewayConfiguration
    private let clock: any GatewayClock
    private var cache: [String: Entry] = [:]
    private var identities: [String: String] = [:]
    private var serial: UInt64 = 0
    private var window: UInt64
    private var windowMints = 0
    private(set) var statistics = GatewayRegistryStatistics()
    init(lease: PlaybackMediaLease, configuration: GatewayConfiguration, clock: any GatewayClock) {
        authority = lease.authority; associatedData = Data(lease.playbackID.uuidString.utf8)
        self.configuration = configuration; self.clock = clock; window = clock.now
    }
    private func validated(_ descriptor: GatewayResourceDescriptor) throws -> GatewayResourceDescriptor {
        guard descriptor.version == 1, descriptor.address.utf8.count <= configuration.maximumURLBytes,
              descriptor.ancestors.count < configuration.maximumDepth,
              Set(descriptor.ancestors).count == descriptor.ancestors.count,
              descriptor.ancestors.allSatisfy({ $0.count == 64 && $0.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) }) else { throw GatewayError.invalidRequest }
        let url = try NetworkPolicy.parseAbsolute(descriptor.address)
        try authority.policy.validate(url)
        guard try authority.policy.credentialFreeMediaURL(url).absoluteString == descriptor.address,
              try !authority.containsCredential(descriptor.address) else { throw GatewayError.unauthorized }
        if descriptor.ancestors.contains(GatewayResourceDescriptor.fingerprint(url)) { throw GatewayError.cycle }
        return descriptor
    }
    func descriptor(raw: String, kind: GatewayResourceKind, base: URL? = nil, ancestors: [String] = []) throws -> GatewayResourceDescriptor {
        let resolved = try base.map { try authority.policy.resolveMediaReference(raw, relativeTo: $0) } ?? authority.policy.resolve(raw)
        let clean = try authority.policy.credentialFreeMediaURL(resolved)
        return try validated(GatewayResourceDescriptor(version: 1, address: clean.absoluteString, kind: kind, ancestors: ancestors))
    }
    private mutating func retain(_ token: String, descriptor: GatewayResourceDescriptor, identity: String, cost: Int) throws {
        guard cost <= configuration.cacheBytes else { throw GatewayError.capacity }
        while cache.count >= configuration.cacheEntries || statistics.bytes + cost > configuration.cacheBytes {
            guard let oldest = cache.filter({ $0.value.pins == 0 }).min(by: { $0.value.lastUsed < $1.value.lastUsed }) else { throw GatewayError.capacity }
            cache[oldest.key] = nil
            if identities[oldest.value.identity] == oldest.key { identities[oldest.value.identity] = nil }
            statistics.bytes -= oldest.value.cost; statistics.evictions += 1
        }
        serial &+= 1; cache[token] = Entry(descriptor: descriptor, identity: identity, cost: cost, lastUsed: serial, pins: 0)
        identities[identity] = token; statistics.bytes += cost
        statistics.entries = cache.count; statistics.peakEntries = max(statistics.peakEntries, cache.count)
    }
    mutating func register(_ descriptor: GatewayResourceDescriptor) throws -> String {
        let descriptor = try validated(descriptor)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(descriptor)
        let identity = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        if let token = identities[identity], var entry = cache[token] {
            serial &+= 1; entry.lastUsed = serial; cache[token] = entry; return token
        }
        let now = clock.now
        guard now >= window else { throw GatewayError.expired }
        if now - window >= 60_000_000_000 { window = now; windowMints = 0 }
        guard windowMints < configuration.mintBudgetPerMinute else { throw GatewayError.capacity }
        let sealed = try AES.GCM.seal(data, using: key, authenticating: associatedData)
        guard let combined = sealed.combined else { throw GatewayError.invalidResponse }
        let token = combined.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") + "." + descriptor.fileExtension
        guard token.utf8.count <= 3900 else { throw GatewayError.capacity }
        try retain(token, descriptor: descriptor, identity: identity, cost: data.count + token.utf8.count + 256)
        windowMints += 1; statistics.minted += 1; return token
    }
    mutating func pin(_ token: String) throws -> GatewayResourceDescriptor {
        guard !token.isEmpty, token.utf8.count <= 3900 else { throw GatewayError.unauthorized }
        if cache[token] == nil {
            let parts = token.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 2, parts[0].utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }) else { throw GatewayError.unauthorized }
            var base64 = String(parts[0]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
            guard let bytes = Data(base64Encoded: base64) else { throw GatewayError.unauthorized }
            let data: Data
            do { data = try AES.GCM.open(AES.GCM.SealedBox(combined: bytes), using: key, authenticating: associatedData) }
            catch { throw GatewayError.unauthorized }
            let descriptor: GatewayResourceDescriptor
            do { descriptor = try validated(JSONDecoder().decode(GatewayResourceDescriptor.self, from: data)) }
            catch { throw GatewayError.unauthorized }
            guard String(parts[1]) == descriptor.fileExtension else { throw GatewayError.unauthorized }
            let identity = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            // Another opaque encoding may describe the same resource after an
            // eviction. Cache lookup is by its authenticated token, never by a
            // recycled numeric slot. Keep one dedup alias without growing maps.
            try retain(token, descriptor: descriptor, identity: identity, cost: data.count + token.utf8.count + 256)
            statistics.reconstructions += 1
        }
        serial &+= 1; cache[token]!.pins += 1; cache[token]!.lastUsed = serial; statistics.pinned += 1
        return cache[token]!.descriptor
    }
    mutating func unpin(_ token: String) {
        guard let entry = cache[token], entry.pins > 0 else { return }
        cache[token]!.pins -= 1; statistics.pinned -= 1
    }
}
