import XCTest
@testable import PAKFLIX

final class GatewayTestClock: GatewayClock, @unchecked Sendable {
    private let lock = NSLock(); private var value: UInt64 = 1_000_000_000
    var now: UInt64 { lock.lock(); defer { lock.unlock() }; return value }
    func advance(_ seconds: Double) { lock.lock(); value += gatewayNanoseconds(seconds); lock.unlock() }
    func backwards() { lock.lock(); value = 0; lock.unlock() }
}
private final class GatewayUnusedTransport: SessionTransport {
    func data(for request: URLRequest) async throws -> (Data, URLResponse) { throw URLError(.unsupportedURL) }
    func cancel() { }
}
private final class GatewayFixture {
    let context: SessionContext, authority: GatewaySessionAuthority, clock = GatewayTestClock()
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("pakflix-gateway-unit-" + UUID().uuidString)
    init() throws {
        context = SessionContext(session: Session(serverUrl: "http://127.0.0.1:24680/proxy", serverName: "Fixture", userId: "fixture", userName: "Fixture", accessToken: "gateway-synthetic-secret-value", deviceId: "fixture"), transport: GatewayUnusedTransport(), subtitleRoot: root)
        authority = try GatewaySessionAuthority(context: context)
    }
    func lease(_ configuration: GatewayConfiguration = GatewayConfiguration()) throws -> PlaybackMediaLease { try PlaybackMediaLease(authority: authority, configuration: configuration, clock: clock) }
    func registry(_ configuration: GatewayConfiguration = GatewayConfiguration()) throws -> GatewayResourceRegistry { GatewayResourceRegistry(lease: try lease(configuration), configuration: configuration, clock: clock) }
    deinit { context.invalidate(); try? FileManager.default.removeItem(at: root) }
}

final class GatewayLeaseTests: XCTestCase {
    func testRenewalKeepsSixHourPlaybackAuthorized() throws {
        let f = try GatewayFixture(), lease = try f.lease()
        for _ in 0..<2160 { f.clock.advance(10); try lease.renew() }
        XCTAssertTrue(lease.isActive)
    }
    func testTenMinuteBoundaryDoesNotExpireRenewedLease() throws {
        let f = try GatewayFixture(), lease = try f.lease()
        for _ in 0..<15 { f.clock.advance(50); try lease.renew() }
        XCTAssertTrue(lease.isActive)
    }
    func testAbandonedOwnerExpiresAndCannotRenew() throws {
        let f = try GatewayFixture(), lease = try f.lease(); f.clock.advance(120)
        XCTAssertFalse(lease.isActive); XCTAssertThrowsError(try lease.renew())
    }
    func testRenewBeforeExpiration() throws {
        let f = try GatewayFixture(), lease = try f.lease(); f.clock.advance(119); try lease.renew(); f.clock.advance(119)
        XCTAssertTrue(lease.isActive)
    }
    func testRevocationCannotBeUndoneByRenewal() throws {
        let f = try GatewayFixture(), lease = try f.lease(); lease.revoke()
        XCTAssertThrowsError(try lease.renew()); XCTAssertFalse(lease.isActive)
    }
    func testAbsoluteTwelveHourLimit() throws {
        let f = try GatewayFixture(), lease = try f.lease()
        for _ in 0..<4319 { f.clock.advance(10); try lease.renew() }
        f.clock.advance(10); XCTAssertFalse(lease.isActive); XCTAssertThrowsError(try lease.renew())
    }
    func testClockRollbackCannotReviveLease() throws {
        let f = try GatewayFixture(), lease = try f.lease(); f.clock.backwards()
        XCTAssertFalse(lease.isActive); f.clock.advance(1); XCTAssertFalse(lease.isActive)
    }
    func testSessionInvalidationSynchronouslyRevokesLease() throws {
        let f = try GatewayFixture(), lease = try f.lease()
        f.context.invalidate(); XCTAssertFalse(lease.isActive)
        XCTAssertThrowsError(try f.authority.request(url: URL(string: "http://127.0.0.1:24680/file")!, method: "GET", range: nil))
    }
    func testMissingSessionDoesNotAcquireAuthority() throws {
        var context: SessionContext? = SessionContext(session: Session(serverUrl: "http://127.0.0.1", serverName: "Fixture", userId: "f", userName: "f", accessToken: "synthetic-only", deviceId: "f"), transport: GatewayUnusedTransport(), subtitleRoot: FileManager.default.temporaryDirectory)
        let authority = try GatewaySessionAuthority(context: context!)
        context = nil; XCTAssertFalse(authority.active)
        XCTAssertThrowsError(try PlaybackMediaLease(authority: authority, configuration: GatewayConfiguration(), clock: GatewayTestClock()).renew())
    }
    func testEachPlaybackHasIndependentGeneration() throws {
        let f = try GatewayFixture(), a = try f.lease(), b = try f.lease()
        XCTAssertNotEqual(a.playbackID, b.playbackID); a.revoke(); XCTAssertTrue(b.isActive)
    }
    func testInvalidLimitsRejectedWithoutNetwork() {
        var c = GatewayConfiguration(); c.idleSeconds = .nan; XCTAssertThrowsError(try SecureMediaGateway(configuration: c))
        c = GatewayConfiguration(); c.cacheEntries = 0; XCTAssertThrowsError(try SecureMediaGateway(configuration: c))
        c = GatewayConfiguration(); c.maximumClients = 999; XCTAssertThrowsError(try SecureMediaGateway(configuration: c))
    }
}

final class GatewayRegistryTests: XCTestCase {
    func testFiveThousandReferencesStayBoundedAndRewindReconstructs() throws {
        let f = try GatewayFixture(); var c = GatewayConfiguration(); c.cacheEntries = 16
        var registry = try f.registry(c); var first = ""
        for i in 0..<5000 {
            let descriptor = try registry.descriptor(raw: "/segments/\(i).ts", kind: .media)
            let token = try registry.register(descriptor); if i == 0 { first = token }
            let read = try registry.pin(token); XCTAssertTrue(read.address.hasSuffix("/\(i).ts")); registry.unpin(token)
            XCTAssertLessThanOrEqual(registry.statistics.entries, 16)
        }
        let rewound = try registry.pin(first)
        XCTAssertTrue(rewound.address.hasSuffix("/0.ts")); registry.unpin(first)
        XCTAssertGreaterThan(registry.statistics.reconstructions, 0)
        XCTAssertLessThanOrEqual(registry.statistics.bytes, c.cacheBytes)
    }
    func testCacheDeduplicatesRepeatedReference() throws {
        let f = try GatewayFixture(); var r = try f.registry(); let d = try r.descriptor(raw: "/a.ts", kind: .media)
        let a = try r.register(d), b = try r.register(d); XCTAssertEqual(a, b); XCTAssertEqual(r.statistics.entries, 1)
    }
    func testOpaqueDescriptorHidesURLAndSecret() throws {
        let f = try GatewayFixture(); var r = try f.registry()
        let token = try r.register(r.descriptor(raw: "/a.ts?ApiKey=gateway-synthetic-secret-value", kind: .media))
        XCTAssertFalse(token.contains("127")); XCTAssertFalse(token.contains("synthetic")); XCTAssertFalse(token.contains("http"))
        XCTAssertFalse(try r.pin(token).address.contains("ApiKey")); r.unpin(token)
    }
    func testTamperedCiphertextAndExtensionRejected() throws {
        let f = try GatewayFixture(); var r = try f.registry(); let token = try r.register(r.descriptor(raw: "/a.ts", kind: .media))
        XCTAssertThrowsError(try r.pin("!" + token.dropFirst()))
        XCTAssertThrowsError(try r.pin(String(token.dropLast(2)) + "mp4"))
    }
    func testResourceCannotCrossPlaybackKey() throws {
        let f = try GatewayFixture(); var a = try f.registry(), b = try f.registry()
        let token = try a.register(a.descriptor(raw: "/a.ts", kind: .media)); XCTAssertThrowsError(try b.pin(token))
    }
    func testPinsSurviveEvictionAndExhaustionRecovers() throws {
        let f = try GatewayFixture(); var c = GatewayConfiguration(); c.cacheEntries = 2; var r = try f.registry(c)
        let a = try r.register(r.descriptor(raw: "/a.ts", kind: .media)); _ = try r.pin(a)
        let b = try r.register(r.descriptor(raw: "/b.ts", kind: .media)); _ = try r.pin(b)
        XCTAssertThrowsError(try r.register(r.descriptor(raw: "/c.ts", kind: .media)))
        r.unpin(b); _ = try r.register(r.descriptor(raw: "/c.ts", kind: .media))
        XCTAssertTrue(try r.pin(a).address.hasSuffix("/a.ts")); r.unpin(a); r.unpin(a)
    }
    func testRateLimitRecoversWithoutReusingAuthoritySlots() throws {
        let f = try GatewayFixture(); var c = GatewayConfiguration(); c.mintBudgetPerMinute = 2; var r = try f.registry(c)
        let old = try r.register(r.descriptor(raw: "/a.ts", kind: .media)); _ = try r.register(r.descriptor(raw: "/b.ts", kind: .media))
        XCTAssertThrowsError(try r.register(r.descriptor(raw: "/c.ts", kind: .media)))
        f.clock.advance(60); _ = try r.register(r.descriptor(raw: "/c.ts", kind: .media))
        XCTAssertTrue(try r.pin(old).address.hasSuffix("/a.ts")); r.unpin(old)
    }
    func testCrossOriginAndCyclesRejectedBeforeMint() throws {
        let f = try GatewayFixture(); var r = try f.registry()
        XCTAssertThrowsError(try r.descriptor(raw: "http://127.0.0.1:24681/a.ts", kind: .media))
        let u = URL(string: "http://127.0.0.1:24680/a.m3u8")!
        XCTAssertThrowsError(try r.descriptor(raw: u.absoluteString, kind: .playlist, ancestors: [GatewayResourceDescriptor.fingerprint(u)]))
        XCTAssertEqual(r.statistics.minted, 0)
        _ = try r.register(r.descriptor(raw: "/safe.ts", kind: .media))
    }
    func testNestedDepthAndURLBounds() throws {
        let f = try GatewayFixture(); let r = try f.registry()
        XCTAssertThrowsError(try r.descriptor(raw: "/" + String(repeating: "a", count: 3000), kind: .media))
        XCTAssertThrowsError(try r.descriptor(raw: "/a.ts", kind: .media, ancestors: (0..<8).map { String(format: "%064x", $0) }))
    }
}

final class GatewayProtocolTests: XCTestCase {
    func testPlaylistRelativeResolutionUsesFinalProxyDirectory() throws {
        let p = try NetworkPolicy(server: "https://media.test/proxy")
        XCTAssertEqual(try p.resolveMediaReference("../part.ts", relativeTo: URL(string: "https://media.test/proxy/hls/main.m3u8")!).path, "/proxy/part.ts")
        XCTAssertEqual(try p.resolve("/Videos/item").path, "/proxy/Videos/item")
    }
    func testReferencesCannotBypassSharedOriginSyntax() throws {
        let p = try NetworkPolicy(server: "https://media.test/proxy"), base = URL(string: "https://media.test/proxy/main.m3u8")!
        for raw in ["//evil.test/a", "http://media.test/a", "https://media.test:444/a", "https://media.test.evil/a", "https://u@media.test/a", "https://%6dedia.test/a", "a%ZZ.ts", "a\n.ts"] { XCTAssertThrowsError(try p.resolveMediaReference(raw, relativeTo: base), raw) }
    }
    func testMalformedHTTPAndHeaderCountRejected() throws {
        let good = "GET /cap/id.ts HTTP/1.1\r\nHost: 127.0.0.1:1234\r\n"
        for suffix in ["Origin: https://bad.test\r\n\r\n", "Transfer-Encoding: chunked\r\n\r\n", "Content-Length: 1\r\n\r\n", "Host: bad\r\n\r\n", "X: a\nb\r\n\r\n"] { XCTAssertThrowsError(try GatewayHTTPRequest(Data((good + suffix).utf8), host: "127.0.0.1:1234")) }
        let many = (0..<65).map { "X-\($0): y\r\n" }.joined()
        XCTAssertThrowsError(try GatewayHTTPRequest(Data((good + many + "\r\n").utf8), host: "127.0.0.1:1234"))
    }
    func testSingleRangesValidated() throws {
        for value in ["bytes=0-", "bytes=3-4", "bytes=-5"] { XCTAssertEqual(try GatewayByteRange(value).header, value) }
        for value in ["bytes=-0", "bytes=9-3", "bytes=0-1,3-4", "bytes=9223372036854775808-", "bytes=x-y"] { XCTAssertThrowsError(try GatewayByteRange(value)) }
    }
    private func response(_ code: Int = 206, _ fields: [String:String]) -> HTTPURLResponse { HTTPURLResponse(url: URL(string: "http://127.0.0.1/file")!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: fields)! }
    func testRangeLengthAndTotalMustAgree() throws {
        XCTAssertNoThrow(try GatewayHTTPResponse(response(206,["Content-Range":"bytes 10-19/100","Content-Length":"10"]), requested: .offsets(10,19)))
        for fields in [["Content-Range":"bytes 10-19/100","Content-Length":"9"], ["Content-Range":"bytes 10-19/19"], ["Content-Range":"bytes 5-19/100"]] { XCTAssertThrowsError(try GatewayHTTPResponse(response(206,fields), requested: .offsets(10,19))) }
    }
    func testGzipAndInjectedLengthRejected() throws {
        XCTAssertThrowsError(try GatewayHTTPResponse(response(200,["Content-Encoding":"gzip"]), requested: nil))
        XCTAssertThrowsError(try GatewayHTTPResponse(response(200,["Content-Length":"5,6"]), requested: nil))
    }
    func testAmbiguousUpstreamTransferFramingRejected() throws {
        XCTAssertThrowsError(try GatewayHTTPResponse(response(200,["Transfer-Encoding":"chunked","Content-Length":"10"]),requested:nil))
        XCTAssertThrowsError(try GatewayHTTPResponse(response(200,["Transfer-Encoding":"gzip"]),requested:nil))
        XCTAssertNoThrow(try GatewayHTTPResponse(response(200,["Transfer-Encoding":"chunked"]),requested:nil))
    }
    func testUnknownLengthAndSafeErrorSemantics() throws {
        XCTAssertNil(try GatewayHTTPResponse(response(200,[:]), requested: nil).length)
        for code in [401,403,404,429,500,503] {
            let r = try GatewayHTTPResponse(response(code,["Set-Cookie":"secret","Retry-After":"999"]), requested: nil)
            XCTAssertEqual(r.status, code); XCTAssertEqual(r.length, 0); XCTAssertFalse(r.fields.contains { $0.0 == "Set-Cookie" || $0.0 == "Retry-After" })
        }
    }
}

final class GatewayHLSTests: XCTestCase {
    private func rewrite(_ text: String, configuration: GatewayConfiguration = GatewayConfiguration()) throws -> (Data, GatewayRegistryStatistics) {
        let f = try GatewayFixture(); var r = try f.registry(configuration)
        let root = try r.descriptor(raw: "/hls/main.m3u8", kind: .playlist)
        let output = try HLSResourceRewriter.rewrite(Data(text.utf8), base: root.url, parent: root, authority: f.authority, configuration: configuration) { raw, kind, base, ancestors in
            let d = try r.descriptor(raw: raw, kind: kind, base: base, ancestors: ancestors)
            return "http://127.0.0.1:1234/cap/" + (try r.register(d))
        }
        return (output,r.statistics)
    }
    func testLongPlaylistRewritesWithBoundedRegistry() throws {
        let text = "#EXTM3U\n#EXT-X-TARGETDURATION:2\n" + (0..<5000).map { "#EXTINF:2,\n\($0).ts\n" }.joined() + "#EXT-X-ENDLIST\n"
        let (data, stats) = try rewrite(text)
        XCTAssertEqual(String(decoding:data,as:UTF8.self).components(separatedBy:"http://").count-1,5000)
        XCTAssertLessThanOrEqual(stats.entries,256); XCTAssertGreaterThan(stats.evictions,1024)
    }
    func testAllSupportedURIAttributeFamiliesAreRewritten() throws {
        let text = "#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"a\",NAME=\"Audio\",URI=\"audio.m3u8\"\n#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"s\",NAME=\"Sub\",URI=\"sub.m3u8\"\n#EXT-X-MAP:URI=\"init.mp4\",BYTERANGE=\"100@0\"\n#EXT-X-KEY:METHOD=AES-128,URI=\"key.bin\"\n#EXT-X-IMAGE-STREAM-INF:BANDWIDTH=100,URI=\"images.m3u8\"\n#EXT-X-STREAM-INF:BANDWIDTH=100000\nvideo.m3u8\n"
        XCTAssertEqual(String(decoding:try rewrite(text).0,as:UTF8.self).components(separatedBy:"http://").count-1,6)
    }
    func testExternalNestedURIsAndUnknownExtensionsFailClosed() {
        for text in ["#EXTM3U\n#EXTINF:2,\n//evil.test/a.ts\n", "#EXTM3U\n#EXT-X-MAP:URI=\"http://evil.test/a\"\n", "#EXTM3U\n#EXT-X-PART:DURATION=1,URI=\"a.ts\"\n", "#EXTM3U\n#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"key\"\n"] { XCTAssertThrowsError(try rewrite(text)) }
    }
    func testMalformedAndUnterminatedPlaylistRejected() {
        for text in ["wrong\n", "#EXTM3U\n#EXTINF:NaN,\na.ts\n", "#EXTM3U\n#EXTINF:2,\n", "#EXTM3U\n#EXT-X-MAP:URI=\"a\",URI=\"b\"\n", "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=100\n", "#EXTM3U\n#EXT-X-BYTERANGE:0@-1\n"] { XCTAssertThrowsError(try rewrite(text)) }
    }
    func testLiveSequenceTimingAndByteRangesSurviveRewrite() throws {
        let text = "#EXTM3U\n#EXT-X-PLAYLIST-TYPE:EVENT\n#EXT-X-MEDIA-SEQUENCE:99\n#EXT-X-TARGETDURATION:2\n#EXTINF:2,\n#EXT-X-BYTERANGE:1024@0\na.ts\n#EXT-X-DISCONTINUITY\n#EXTINF:2,\nb.ts\n"
        let out = String(decoding:try rewrite(text).0,as:UTF8.self)
        for field in ["#EXT-X-MEDIA-SEQUENCE:99", "#EXT-X-BYTERANGE:1024@0", "#EXT-X-DISCONTINUITY", "#EXT-X-PLAYLIST-TYPE:EVENT"] { XCTAssertTrue(out.contains(field)) }
    }
    func testInputOutputAndReferenceQuotasFailSafely() {
        var c = GatewayConfiguration(); c.maximumPlaylistBytes = 128
        XCTAssertThrowsError(try rewrite("#EXTM3U\n" + String(repeating:"a",count:200),configuration:c))
        c = GatewayConfiguration(); c.maximumReferences = 1
        XCTAssertThrowsError(try rewrite("#EXTM3U\n#EXTINF:1,\na.ts\n#EXTINF:1,\nb.ts\n",configuration:c))
        c = GatewayConfiguration(); c.maximumRewrittenBytes = 128
        XCTAssertThrowsError(try rewrite("#EXTM3U\n#EXTINF:1,\na.ts\n",configuration:c))
    }
}

final class GatewayServiceLifecycleTests: XCTestCase {
    func testReplacementRejectsPreviousGenerationEvenForSameMedia() async throws {
        let f = try GatewayFixture(), service = try SecureMediaGateway()
        let first = try await service.register(authority: f.authority)
        _ = try await first.resource("/movie.mp4", kind: .media)
        let second = try await service.register(authority: f.authority)
        XCTAssertNotEqual(first.playbackID, second.playbackID)
        XCTAssertEqual(first.sessionID, second.sessionID)
        do { _ = try await first.resource("/movie.mp4", kind: .media); XCTFail("stale generation") } catch { }
        XCTAssertThrowsError(try first.renew())
        _ = try await second.resource("/movie.mp4", kind: .media)
        await service.stop()
        let d = await service.diagnostics(); XCTAssertFalse(d.active); XCTAssertNil(d.port)
    }
    func testDroppingOwnerAndSessionTeardownEndAuthorization() async throws {
        let f = try GatewayFixture(), service = try SecureMediaGateway()
        var owner: PlaybackGatewayRegistration? = try await service.register(authority: f.authority)
        _ = try await owner!.resource("/movie.mp4", kind: .media)
        owner = nil
        let dropped = await service.diagnostics(); XCTAssertFalse(dropped.active); XCTAssertEqual(dropped.registry.entries,0)
        let next = try await service.register(authority: f.authority)
        f.context.invalidate(); XCTAssertThrowsError(try next.renew())
        let stopped = await service.diagnostics(); XCTAssertFalse(stopped.active); XCTAssertEqual(stopped.clients,0)
    }
    func testExpiredListenerIsSweptWithDeterministicClock() async throws {
        let f = try GatewayFixture(), service = try SecureMediaGateway(clock:f.clock)
        let owner = try await service.register(authority:f.authority)
        f.clock.advance(119); try owner.renew(); f.clock.advance(119)
        let active = await service.diagnostics(); XCTAssertTrue(active.active)
        f.clock.advance(1)
        let expired = await service.diagnostics(); XCTAssertFalse(expired.active); XCTAssertNil(expired.port)
        XCTAssertThrowsError(try owner.renew())
    }
    func testThirtyRapidRegisterStopCyclesLeaveNoClientsOrResources() async throws {
        let f = try GatewayFixture(), service = try SecureMediaGateway()
        var ids = Set<UUID>()
        for _ in 0..<30 {
            let owner = try await service.register(authority:f.authority); ids.insert(owner.playbackID)
            _ = try await owner.resource("/movie.mp4", kind:.media)
            owner.revoke(); await service.stop()
            let d = await service.diagnostics()
            XCTAssertFalse(d.active); XCTAssertEqual(d.clients,0); XCTAssertEqual(d.registry.entries,0)
        }
        XCTAssertEqual(ids.count,30)
    }
    func testInvalidSessionCannotStartAnAuthorizedListener() async throws {
        let f = try GatewayFixture(), service = try SecureMediaGateway()
        f.context.invalidate()
        XCTAssertThrowsError(try GatewaySessionAuthority(context:f.context))
        do { _ = try await service.register(authority:f.authority); XCTFail("invalid session") } catch { }
        let d = await service.diagnostics(); XCTAssertFalse(d.active); XCTAssertNil(d.port)
    }
}
