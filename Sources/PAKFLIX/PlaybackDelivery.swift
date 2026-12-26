import Foundation
import AppKit

struct PlaybackMediaDescriptor: Sendable {
    let address: URL
    let kind: GatewayResourceKind
    let demuxer: String
    init(choice: PlaybackChoice, owner: SessionContext) throws {
        let policy = try owner.policy
        address = try policy.credentialFreeMediaURL(choice.url)
        if address.pathExtension.lowercased() == "m3u8" {
            kind = .playlist; demuxer = "hls"
        } else {
            guard choice.method != "Transcode" else { throw GatewayError.unsupportedPlaylist }
            kind = .media
            switch choice.source.container.lowercased() {
            case "mp4", "m4v", "mov": demuxer = "mov"
            case "m4a" where choice.item.isAudiobook, "m4b" where choice.item.isAudiobook: demuxer = "mov"
            case "mp3" where choice.item.isAudiobook: demuxer = "mp3"
            case "mkv", "webm": demuxer = "matroska"
            case "ts", "mpegts": demuxer = "mpegts"
            default: throw GatewayError.unsupportedPlaylist
            }
        }
    }
}

/// One player's ownership, independent of title, login and native engine handle.
/// A prepared replacement never retires current playback before listener readiness.
@MainActor
final class PlaybackDeliveryOwner {
    private(set) var operation = UUID()
    private(set) var current: PlaybackGatewayRegistration?
    private var pending: PlaybackGatewayRegistration?
    private var renewal: Task<Void, Never>?
    private var invalidation: UUID?
    private weak var context: SessionContext?
    private let configuration: GatewayConfiguration
    private let clock: any GatewayClock
    var failed: (() -> Void)?
    init(configuration: GatewayConfiguration = GatewayConfiguration(), clock: any GatewayClock = GatewaySystemClock()) {
        self.configuration = configuration; self.clock = clock
    }
    func cancelPreparation() {
        operation = UUID(); pending?.revoke(); pending = nil
    }
    func prepare(_ descriptor: PlaybackMediaDescriptor, owner: SessionContext) async throws -> (URL, UUID) {
        cancelPreparation(); let attempt = operation
        let gateway = try SecureMediaGateway(configuration: configuration, clock: clock)
        let candidate = try await gateway.register(authority: GatewaySessionAuthority(context: owner))
        do {
            try Task.checkCancellation(); try owner.check()
            guard operation == attempt else { throw CancellationError() }
            pending = candidate
            let url = try await candidate.resource(descriptor.address.absoluteString, kind: descriptor.kind)
            try Task.checkCancellation(); try owner.check()
            guard operation == attempt, pending === candidate else { throw CancellationError() }
            return (url,attempt)
        } catch { candidate.revoke(); if operation == attempt { pending = nil }; throw error }
    }
    func activate(_ attempt: UUID, owner: SessionContext) throws {
        try owner.check()
        guard operation == attempt, let candidate = pending, candidate.sessionID == owner.id else { throw CancellationError() }
        if let invalidation { context?.removeInvalidationObserver(invalidation) }
        renewal?.cancel(); current?.revoke(); current = candidate; pending = nil; context = owner
        invalidation = owner.observeInvalidation { [weak self] in
            candidate.revoke()
            Task { @MainActor [weak self] in
                guard self?.current === candidate else { return }
                self?.stop(); self?.failed?()
            }
        }
        renewal = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 30_000_000_000) } catch { return }
                guard let self, self.current === candidate else { return }
                do { try candidate.renew() }
                catch { self.stop(); self.failed?(); return }
            }
        }
    }
    /// Paused playback deliberately retains ownership. Sleep explicitly ends it;
    /// wake requires Retry/new registration, never revival of a stale capability.
    func renewNow() throws {
        guard let current else { throw GatewayError.revoked }
        do { try current.renew() } catch { stop(); throw error }
    }
    func stop() {
        cancelPreparation(); renewal?.cancel(); renewal = nil
        if let invalidation { context?.removeInvalidationObserver(invalidation) }
        invalidation = nil; context = nil; current?.revoke(); current = nil
    }
    deinit { if let invalidation { context?.removeInvalidationObserver(invalidation) }; renewal?.cancel(); current?.revoke(); pending?.revoke() }
}

/// Notification token is immutable; NotificationCenter removal is thread safe.
final class PlaybackSleepObserver: @unchecked Sendable {
    private let token: NSObjectProtocol
    init(_ callback: @escaping @Sendable () -> Void) {
        token = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in callback() }
    }
    deinit { NSWorkspace.shared.notificationCenter.removeObserver(token) }
}
