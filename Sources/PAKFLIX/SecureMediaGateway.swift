import Foundation
import Network

private final class GatewayAdmission: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    let limit: Int
    init(_ limit: Int) { self.limit = limit }
    func acquire() -> Bool { lock.lock(); defer { lock.unlock() }; guard count < limit else { return false }; count += 1; return true }
    func release() { lock.lock(); count -= 1; lock.unlock() }
}

private final class GatewayListener: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.pakflix.gateway.listener", qos: .userInitiated)
    private let lock = NSLock()
    private var waiter: CheckedContinuation<UInt16, Error>?
    private var complete = false, closed = false
    init(lease: PlaybackMediaLease, limit: Int, connection: @escaping @Sendable (GatewayClient) -> Void, failure: @escaping @Sendable () -> Void) throws {
        let p = NWParameters.tcp
        p.requiredLocalEndpoint = .hostPort(host: .ipv4(IPv4Address("127.0.0.1")!), port: .any)
        p.allowLocalEndpointReuse = false
        listener = try NWListener(using: p, on: .any)
        let admission = GatewayAdmission(limit)
        listener.newConnectionHandler = { c in
            guard lease.isActive, admission.acquire() else { c.cancel(); return }
            connection(GatewayClient(c, lease: lease, released: { admission.release() }))
        }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready: self.ready()
            case .failed: self.cancel(); failure()
            default: break
            }
        }
    }
    func start() async throws -> UInt16 {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { done in
                lock.lock()
                guard !closed else { lock.unlock(); done.resume(throwing: GatewayError.revoked); return }
                waiter = done; lock.unlock(); listener.start(queue: queue)
                queue.asyncAfter(deadline: .now() + 10) { [weak self] in self?.startupTimeout() }
            }
        }, onCancel: { self.cancel() })
    }
    private func ready() {
        lock.lock(); guard !closed, !complete, let port = listener.port?.rawValue else { lock.unlock(); return }
        complete = true; let waiter = self.waiter; self.waiter = nil; lock.unlock(); waiter?.resume(returning: port)
    }
    private func startupTimeout() { lock.lock(); let pending = !complete; lock.unlock(); if pending { cancel() } }
    func cancel() {
        lock.lock(); closed = true; let waiter = self.waiter; self.waiter = nil; lock.unlock()
        waiter?.resume(throwing: GatewayError.revoked); listener.cancel()
    }
    deinit { cancel() }
}

/// Cancellation is synchronous even if the actor is occupied parsing a playlist.
/// All mutable callback/connection ownership fields below are protected by lock.
private final class GatewayClient: @unchecked Sendable {
    let connection: NWConnection
    let lease: PlaybackMediaLease
    private let lock = NSLock()
    private var work: Task<Void, Never>?
    private var upstream: GatewayUpstreamTransport?
    private var closed = false
    private var callback: UUID?
    private let released: @Sendable () -> Void
    init(_ connection: NWConnection, lease: PlaybackMediaLease, released: @escaping @Sendable () -> Void) {
        self.connection = connection; self.lease = lease
        self.released = released
        callback = lease.onRevocation { [weak self] in self?.close() }
    }
    func install(_ work: Task<Void, Never>) {
        lock.lock(); if closed { lock.unlock(); work.cancel() } else { self.work = work; lock.unlock() }
    }
    func install(_ upstream: GatewayUpstreamTransport) {
        lock.lock(); if closed { lock.unlock(); upstream.cancel() } else { self.upstream = upstream; lock.unlock() }
    }
    func close() {
        lock.lock(); guard !closed else { lock.unlock(); return }; closed = true
        let work = self.work; self.work = nil; let upstream = self.upstream; self.upstream = nil; lock.unlock()
        connection.cancel(); upstream?.cancel(); work?.cancel(); released()
    }
    deinit { if let callback { lease.removeCallback(callback) }; close() }
}

private final class GatewayRegistrationState {
    let lease: PlaybackMediaLease, capability: String
    let listener: GatewayListener
    var registry: GatewayResourceRegistry
    var port: UInt16 = 0
    var callback: UUID?
    init(lease: PlaybackMediaLease, capability: String, listener: GatewayListener, registry: GatewayResourceRegistry) {
        self.lease = lease; self.capability = capability; self.listener = listener; self.registry = registry
    }
    deinit { if let callback { lease.removeCallback(callback) }; listener.cancel() }
}

struct GatewayDiagnostics: Sendable {
    let active: Bool
    let port: UInt16?
    let clients: Int, peakClients: Int, requests: Int, denied: Int, bytes: UInt64, largestCallback: Int
    let firstUpstreamByteSeconds: Double?, firstDownstreamByteSeconds: Double?
    let registry: GatewayRegistryStatistics
}

/// Trusted in-process ownership handle. It is never created through HTTP and is
/// not retained by the service. Drop/revoke ends authority; HTTP cannot renew it.
final class PlaybackGatewayRegistration: @unchecked Sendable {
    let playbackID: UUID
    let sessionID: UUID
    private let lease: PlaybackMediaLease
    private let service: SecureMediaGateway
    fileprivate init(lease: PlaybackMediaLease, service: SecureMediaGateway) {
        self.lease = lease; self.service = service; playbackID = lease.playbackID; sessionID = lease.authority.sessionID
    }
    func diagnostics() async -> GatewayDiagnostics { await service.diagnostics() }
    func renew() throws { try lease.renew() }
    func revoke() { lease.revoke() }
    func resource(_ address: String, kind: GatewayResourceKind) async throws -> URL { try await service.resource(address, kind: kind, playbackID: playbackID) }
    deinit { lease.revoke() }
}

/// No singleton, startup side effect or playback call site. One active playback
/// per service; registering a replacement revokes the previous generation.
actor SecureMediaGateway {
    private let configuration: GatewayConfiguration
    private let clock: any GatewayClock
    private let queue = DispatchQueue(label: "com.pakflix.gateway.connections", qos: .userInitiated)
    private var current: GatewayRegistrationState?
    private var clients: [UUID: GatewayClient] = [:]
    private var expiryTask: Task<Void, Never>?
    private var firstUpstreamByteSeconds: Double?, firstDownstreamByteSeconds: Double?
    private var peakClients = 0
    private var requests = 0, denied = 0, transferred: UInt64 = 0, largestCallback = 0
    init(configuration: GatewayConfiguration = GatewayConfiguration(), clock: any GatewayClock = GatewaySystemClock()) throws {
        try configuration.validate(); self.configuration = configuration; self.clock = clock
    }
    func register(authority: GatewaySessionAuthority) async throws -> PlaybackGatewayRegistration {
        stop()
        firstUpstreamByteSeconds = nil; firstDownstreamByteSeconds = nil
        let lease = try PlaybackMediaLease(authority: authority, configuration: configuration, clock: clock)
        let playbackID = lease.playbackID
        let listener = try GatewayListener(lease: lease, limit: configuration.maximumClients, connection: { [weak self] client in
            Task { if let self { await self.accept(client, playbackID: playbackID) } else { client.close() } }
        }, failure: { [weak lease] in lease?.revoke() })
        let state = GatewayRegistrationState(lease: lease, capability: try gatewayRandom(), listener: listener,
                                            registry: GatewayResourceRegistry(lease: lease, configuration: configuration, clock: clock))
        current = state
        state.callback = lease.onRevocation { [weak self, weak listener] in
            listener?.cancel()
            Task { await self?.sweepExpiration() }
        }
        do { state.port = try await listener.start() }
        catch { lease.revoke(); if current?.lease.playbackID == playbackID { stop() }; throw GatewayError.revoked }
        guard current?.lease.playbackID == playbackID, lease.isActive else { listener.cancel(); throw GatewayError.revoked }
        expiryTask = Task { [weak self, weak lease] in
            while !Task.isCancelled {
                guard let lease else { return }
                let wait = lease.remainingNanoseconds
                if wait == 0 { await self?.sweepExpiration(); return }
                do { try await Task.sleep(nanoseconds: wait) } catch { return }
                if !lease.isActive { await self?.sweepExpiration(); return }
            }
        }
        return PlaybackGatewayRegistration(lease: lease, service: self)
    }
    func sweepExpiration() { if let current, !current.lease.isActive { stop() } }
    func stop() {
        expiryTask?.cancel(); expiryTask = nil
        let previous = current; current = nil; previous?.lease.revoke(); previous?.listener.cancel()
        let closing = Array(clients.values); clients.removeAll(); closing.forEach { $0.close() }
    }
    func diagnostics() -> GatewayDiagnostics {
        sweepExpiration()
        return GatewayDiagnostics(active: current?.lease.isActive == true, port: current?.port,
                                  clients: clients.count, peakClients: peakClients, requests: requests, denied: denied, bytes: transferred,
                                  largestCallback: largestCallback, firstUpstreamByteSeconds: firstUpstreamByteSeconds, firstDownstreamByteSeconds: firstDownstreamByteSeconds, registry: current?.registry.statistics ?? GatewayRegistryStatistics())
    }
    fileprivate func resource(_ raw: String, kind: GatewayResourceKind, playbackID: UUID) throws -> URL {
        guard let state = current, state.lease.playbackID == playbackID else { throw GatewayError.revoked }
        return try state.lease.perform {
            let descriptor = try state.registry.descriptor(raw: raw, kind: kind)
            return local(try state.registry.register(descriptor), state: state)
        }
    }
    private func local(_ token: String, state: GatewayRegistrationState) -> URL { URL(string: "http://127.0.0.1:\(state.port)/\(state.capability)/\(token)")! }
    private func accept(_ client: GatewayClient, playbackID: UUID) {
        guard let state = current, state.lease.playbackID == playbackID, state.lease.isActive,
              clients.count < configuration.maximumClients else { client.close(); return }
        let id = UUID(), connection = client.connection
        clients[id] = client
        peakClients = max(peakClients, clients.count)
        connection.stateUpdateHandler = { [weak self] state in
            switch state { case .failed, .cancelled: Task { await self?.finish(id) }; default: break }
        }
        connection.start(queue: queue)
        client.install(Task { [weak self] in await self?.serve(client, id: id, playbackID: playbackID) })
    }
    private func finish(_ id: UUID) { clients.removeValue(forKey: id)?.close() }
    private func receive(_ c: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { done in
            c.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, complete, error in
                if error != nil || complete && (data?.isEmpty ?? true) { done.resume(throwing: GatewayError.transport) }
                else { done.resume(returning: data ?? Data()) }
            }
        }
    }
    private func send(_ client: GatewayClient, _ data: Data) async throws {
        // A connected client that stops reading cannot retain a slot forever.
        let timeout = gatewayNanoseconds(configuration.upstreamTimeoutSeconds)
        let watchdog = Task {
            try? await Task.sleep(nanoseconds: timeout)
            if !Task.isCancelled { client.close() }
        }
        defer { watchdog.cancel() }
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            do {
                try client.lease.perform { try client.lease.authority.authorized {
                    client.connection.send(content: data, completion: .contentProcessed { error in
                        if error != nil { done.resume(throwing: GatewayError.transport) } else { done.resume() }
                    })
                } }
            } catch { done.resume(throwing: GatewayError.revoked) }
        }
    }
    private func capabilityMatches(_ a: Substring, _ b: String) -> Bool {
        guard a.utf8.count == 64, b.utf8.count == 64 else { return false }
        return zip(a.utf8, b.utf8).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
    private func serve(_ client: GatewayClient, id: UUID, playbackID: UUID) async {
        guard let state = current, state.lease.playbackID == playbackID else { finish(id); return }
        var sent = false
        let began = DispatchTime.now().uptimeNanoseconds
        func elapsed() -> Double { Double(DispatchTime.now().uptimeNanoseconds - began) / 1e9 }
        var pinned: String?
        let c = client.connection
        let watchdog = Task { try? await Task.sleep(nanoseconds: gatewayNanoseconds(configuration.headerTimeoutSeconds)); if !Task.isCancelled { client.close() } }
        defer { watchdog.cancel(); if let pinned { state.registry.unpin(pinned) }; finish(id) }
        do {
            var input = Data()
            while input.range(of: Data("\r\n\r\n".utf8)) == nil {
                guard input.count <= 16_384 else { throw GatewayError.invalidRequest }
                input.append(try await receive(c))
            }
            let request = try GatewayHTTPRequest(input, host: "127.0.0.1:\(state.port)")
            watchdog.cancel(); requests += 1
            c.receive(minimumIncompleteLength: 1, maximumLength: 1) { data, _, complete, error in
                if complete || error != nil || data?.isEmpty == false { client.close() }
            }
            guard current?.lease.playbackID == state.lease.playbackID, !Task.isCancelled else { throw GatewayError.revoked }
            let parts = request.target.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 3, parts[0].isEmpty, capabilityMatches(parts[1], state.capability) else { throw GatewayError.unauthorized }
            let token = String(parts[2])
            let descriptor = try state.lease.perform { try state.registry.pin(token) }; pinned = token
            guard descriptor.kind != .playlist || request.range == nil || request.range == .offsets(0, nil) else { throw GatewayError.invalidRequest }
            let upstream = GatewayUpstreamTransport(lease: state.lease, timeout: configuration.upstreamTimeoutSeconds)
            client.install(upstream); defer { largestCallback = max(largestCallback, upstream.largestChunk); upstream.cancel() }
            let http = try await upstream.open(url: descriptor.url, method: request.method, range: descriptor.kind == .playlist ? nil : request.range)
            guard let final = http.url else { throw GatewayError.invalidResponse }
            try state.lease.authority.policy.validate(final)
            let response = try GatewayHTTPResponse(http, requested: descriptor.kind == .playlist ? nil : request.range)
            if response.status >= 400 {
                if response.status == 401 { state.lease.authority.rejected() }
                try await send(client, GatewayHTTPResponse.header(response.status, fields: response.fields)); return
            }
            if descriptor.kind == .playlist {
                guard response.status == 200 else { throw GatewayError.invalidResponse }
                if request.method == "HEAD" { try await send(client, GatewayHTTPResponse.header(200, fields: [("Content-Type", "application/vnd.apple.mpegurl")])); return }
                var data = Data()
                for try await chunk in upstream.chunks {
                    if current?.lease.playbackID == playbackID, firstUpstreamByteSeconds == nil { firstUpstreamByteSeconds = elapsed() }
                    guard state.lease.isActive, !Task.isCancelled else { throw GatewayError.revoked }
                    guard data.count + chunk.count <= configuration.maximumPlaylistBytes else { throw GatewayError.capacity }
                    data.append(chunk); upstream.acknowledge()
                }
                guard state.lease.isActive else { throw GatewayError.revoked }
                guard response.length == nil || response.length == Int64(data.count) else { throw GatewayError.truncated }
                let rewritten = try rewritePlaylist(data, final: final, descriptor: descriptor, state: state)
                try await send(client, GatewayHTTPResponse.header(200, fields: [("Content-Type", "application/vnd.apple.mpegurl"), ("Content-Length", String(rewritten.count))])); sent = true
                try await send(client, rewritten); if current?.lease.playbackID == playbackID, firstDownstreamByteSeconds == nil { firstDownstreamByteSeconds = elapsed() }; transferred &+= UInt64(rewritten.count)
            } else {
                guard !response.mime.contains("mpegurl"), !["text/html", "application/xml", "application/dash+xml"].contains(response.mime) else { throw GatewayError.unsupportedPlaylist }
                if request.method == "HEAD" { try await send(client, GatewayHTTPResponse.header(response.status, fields: response.fields)); return }
                var iterator = upstream.chunks.makeAsyncIterator(), count: Int64 = 0
                var chunk = try await iterator.next()
                if let chunk {
                    if current?.lease.playbackID == playbackID, firstUpstreamByteSeconds == nil { firstUpstreamByteSeconds = elapsed() }
                    let prefix = String(decoding: chunk.prefix(1024), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    guard !prefix.contains("#extm3u"), !["<", "http:", "https:", "file:", "data:", "[playlist]"].contains(where: prefix.hasPrefix) else { throw GatewayError.unsupportedPlaylist }
                }
                try await send(client, GatewayHTTPResponse.header(response.status, fields: response.fields)); sent = true
                while let next = chunk {
                    guard state.lease.isActive, !Task.isCancelled else { throw GatewayError.revoked }
                    guard count <= Int64.max - Int64(next.count), response.length == nil || count + Int64(next.count) <= response.length! else { throw GatewayError.truncated }
                    for offset in stride(from: 0, to: next.count, by: 65_536) {
                        let bytes = next.subdata(in: offset..<min(offset + 65_536, next.count))
                        try await send(client, bytes); if current?.lease.playbackID == playbackID, firstDownstreamByteSeconds == nil { firstDownstreamByteSeconds = elapsed() }; transferred &+= UInt64(bytes.count)
                    }
                    count += Int64(next.count); upstream.acknowledge(); chunk = try await iterator.next()
                }
                if let length = response.length, length != count { throw GatewayError.truncated }
            }
        } catch {
            denied += 1
            let failure = error as? GatewayError ?? (error is NetworkPolicyError ? .unauthorized : .transport)
            if !sent { try? await send(client, GatewayHTTPResponse.header(failure.status, fields: [("Content-Length", "0")])) }
        }
    }
    // Keep registry mutation within a synchronous actor turn. The parser receives
    // value-owned state only; no registration object crosses its closure boundary.
    private func rewritePlaylist(_ data: Data, final: URL, descriptor: GatewayResourceDescriptor, state: GatewayRegistrationState) throws -> Data {
        var registry = state.registry
        defer { state.registry = registry }
        let lease = state.lease
        let prefix = "http://127.0.0.1:\(state.port)/\(state.capability)/"
        return try HLSResourceRewriter.rewrite(data, base: final, parent: descriptor, authority: lease.authority, configuration: configuration) { raw, kind, base, ancestors in
            guard lease.isActive else { throw GatewayError.revoked }
            let resource = try registry.descriptor(raw: raw, kind: kind, base: base, ancestors: ancestors)
            return prefix + (try registry.register(resource))
        }
    }
    deinit { expiryTask?.cancel() }
}
