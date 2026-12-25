import XCTest
import NativePlayer
@testable import PAKFLIX

private final class DeliveryUnusedTransport: SessionTransport {
    func data(for request: URLRequest) async throws -> (Data,URLResponse) { throw URLError(.unsupportedURL) }
    func cancel() { }
}
@MainActor
final class PlaybackDeliveryTests: XCTestCase {
    private func context() -> SessionContext {
        SessionContext(session:Session(serverUrl:"http://127.0.0.1:24680/proxy",serverName:"Fixture",userId:"fixture",userName:"Fixture",accessToken:"synthetic-secret",deviceId:"fixture"),transport:DeliveryUnusedTransport(),subtitleRoot:FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    }
    private func choice(_ container:String="mp4",_ path:String="http://127.0.0.1:24680/video?api_key=synthetic-secret",_ method:String="Direct Play") -> PlaybackChoice {
        PlaybackChoice(item:MediaItem(["Id":"fixture","Type":"Movie","Name":"Synthetic"]),source:MediaSource(["Id":"source","Container":container]),url:URL(string:path)!,method:method,audioIndex:nil,playSessionID:"fixture-report")
    }
    func testCompileTimeRouteIsExplicit() {
#if PAKFLIX_SECURE_MEDIA_GATEWAY
        XCTAssertTrue(PlaybackDeliveryBuild.secure)
#else
        XCTAssertFalse(PlaybackDeliveryBuild.secure)
#endif
    }
    func testThirdVariantNamespacesAreDisjoint() {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let envs:[AppEnvironment]=[.production,.qa,.gatewayTest].map { AppEnvironment(variant:$0,bundleID:$0 == .gatewayTest ? AppEnvironment.gatewayBundleID : ($0 == .qa ? AppEnvironment.qaBundleID : AppEnvironment.previewBundleID),home:root,caches:root,temporary:root) }
        for key in [\AppEnvironment.keychainService,\.defaultsDomain,\.journalURL.path,\.metadataRoot.path,\.artworkRoot.path,\.subtitleRoot.path,\.logsRoot.path] { XCTAssertEqual(Set(envs.map { $0[keyPath:key] }).count,3) }
        XCTAssertNil(envs[2].legacyURL); XCTAssertNil(envs[2].legacyAudioDefaultsDomain)
    }
    func testThirdVariantFailsWhenFlagOrIdentityMissing() {
        let env=AppEnvironment(variant:.gatewayTest,bundleID:AppEnvironment.gatewayBundleID)
        XCTAssertThrowsError(try env.validateLaunch(info:[:]))
        let info:[String:Any]=["CFBundleExecutable":"PAKFLIXGatewayTest","PAKFLIXVariant":"gatewayTest","PAKFLIXSecureGateway":true]
#if PAKFLIX_SECURE_MEDIA_GATEWAY
        XCTAssertNoThrow(try env.validateLaunch(info:info))
#else
        XCTAssertThrowsError(try env.validateLaunch(info:info))
#endif
    }
    func testDescriptorRemovesCredentialWithoutSelectingCodecs() throws {
        let c=context();defer{c.invalidate()}
        let d=try PlaybackMediaDescriptor(choice:choice(),owner:c)
        XCTAssertFalse(d.address.absoluteString.contains("synthetic-secret")); XCTAssertEqual(d.demuxer,"mov");XCTAssertEqual(d.kind,.media)
    }
    func testHLSDescriptorCoversDirectStreamAndTranscode() throws {
        let c=context();defer{c.invalidate()}
        for method in ["Direct Stream","Transcode"] {
            let d=try PlaybackMediaDescriptor(choice:choice("mp4","http://127.0.0.1:24680/hls/main.m3u8",method),owner:c)
            XCTAssertEqual(d.kind,.playlist);XCTAssertEqual(d.demuxer,"hls")
        }
    }
    func testUnsupportedSourceAndExternalOriginFailBeforeNativeLoad() {
        let c=context();defer{c.invalidate()}
        XCTAssertThrowsError(try PlaybackMediaDescriptor(choice:choice("pls"),owner:c))
        XCTAssertThrowsError(try PlaybackMediaDescriptor(choice:choice("mp4","http://127.0.0.1:24681/video"),owner:c))
        XCTAssertThrowsError(try PlaybackMediaDescriptor(choice:choice("mp4","http://127.0.0.1:24680/file.mp4","Transcode"),owner:c))
    }
    func testNativeRejectsNonCapabilityURLs() {
        for value in ["https://server.invalid/video?api_key=secret","http://localhost:123/abc/x","file:///tmp/video","edl://http://server.invalid/file","http://127.0.0.1:123/a/b"] { XCTAssertFalse(PFIsGatewayURL(value)) }
        XCTAssertTrue(PFIsGatewayURL("http://127.0.0.1:123/"+String(repeating:"a",count:64)+"/opaque.mp4"))
    }
    func testOwnerPreparationDoesNotRetireCurrentUntilActivation() async throws {
        let c=context(),o=PlaybackDeliveryOwner();defer{o.stop();c.invalidate()}
        let d=try PlaybackMediaDescriptor(choice:choice(),owner:c)
        let (_,a)=try await o.prepare(d,owner:c);try o.activate(a,owner:c);let first=try XCTUnwrap(o.current)
        let (_,b)=try await o.prepare(d,owner:c);XCTAssertTrue(first === o.current);try first.renew()
        try o.activate(b,owner:c);XCTAssertNotEqual(first.playbackID,o.current?.playbackID);XCTAssertThrowsError(try first.renew())
    }
    func testCancelledCandidateCannotCommitAndCurrentSurvives() async throws {
        let c=context(),o=PlaybackDeliveryOwner();defer{o.stop();c.invalidate()};let d=try PlaybackMediaDescriptor(choice:choice(),owner:c)
        let (_,a)=try await o.prepare(d,owner:c);try o.activate(a,owner:c);let old=o.current
        let (_,b)=try await o.prepare(d,owner:c);o.cancelPreparation();XCTAssertThrowsError(try o.activate(b,owner:c));XCTAssertTrue(old === o.current);try o.renewNow()
    }
    func testOwnerTwoAndSixHourRenewalIncludingLongPausePolicy() async throws {
        let c=context(),clock=GatewayTestClock(),o=PlaybackDeliveryOwner(clock:clock);defer{o.stop();c.invalidate()};let d=try PlaybackMediaDescriptor(choice:choice(),owner:c)
        let (_,a)=try await o.prepare(d,owner:c);try o.activate(a,owner:c)
        for _ in 0..<720 { clock.advance(30);try o.renewNow() }
        XCTAssertNotNil(o.current)
    }
    func testAbsoluteExpiryCannotReviveOwner() async throws {
        let c=context(),clock=GatewayTestClock(),o=PlaybackDeliveryOwner(clock:clock);defer{o.stop();c.invalidate()};let d=try PlaybackMediaDescriptor(choice:choice(),owner:c)
        let (_,a)=try await o.prepare(d,owner:c);try o.activate(a,owner:c)
        for _ in 0..<1439 {clock.advance(30);try o.renewNow()}
        clock.advance(30);XCTAssertThrowsError(try o.renewNow());XCTAssertNil(o.current)
    }
    func testStopAndSessionReplacementInvalidateRegistration() async throws {
        let c=context(),o=PlaybackDeliveryOwner();defer{o.stop();c.invalidate()};let d=try PlaybackMediaDescriptor(choice:choice(),owner:c)
        let (_,a)=try await o.prepare(d,owner:c);try o.activate(a,owner:c);let old=try XCTUnwrap(o.current)
        c.invalidate();XCTAssertThrowsError(try old.renew());o.stop();o.stop();XCTAssertNil(o.current)
    }
}

#if PAKFLIX_SECURE_MEDIA_GATEWAY
@MainActor
final class SecurePlayerFailureTests: XCTestCase {
    func testGatewayStartupFailureCannotLoadOriginalURL() async throws {
        var config=GatewayConfiguration();config.maximumClients=0
        let player=PlayerHost(deliveryOwner:PlaybackDeliveryOwner(configuration:config))
        let c=SessionContext(session:Session(serverUrl:"http://127.0.0.1:24680",serverName:"Fixture",userId:"f",userName:"f",accessToken:"synthetic-secret",deviceId:"fixture"),transport:DeliveryUnusedTransport(),subtitleRoot:FileManager.default.temporaryDirectory)
        defer{player.stop();c.invalidate()}
        let choice=PlaybackChoice(item:MediaItem(["Id":"f","Name":"Synthetic","Type":"Movie"]),source:MediaSource(["Id":"s","Container":"mp4"]),url:URL(string:"http://127.0.0.1:24680/file?api_key=synthetic-secret")!,method:"Direct Play",audioIndex:nil,playSessionID:nil)
        do{try await player.load(choice,owner:c,start:0);XCTFail("Expected startup rejection")}catch{}
        XCTAssertFalse(player.mediaOpened);XCTAssertNil(player.delivery.current)
        XCTAssertEqual(player.view.mediaSecurityDiagnostics()["pathIsGateway"] as? Bool,false)
    }
    func testLegacyLoadCannotBypassIntegratedOwnership() {
        let player=PlayerHost();player.load(URL(string:"http://server.invalid/file?api_key=synthetic-secret")!,start:0)
        XCTAssertFalse(player.mediaOpened);XCTAssertFalse(player.error.contains("synthetic-secret"));XCTAssertFalse(player.error.isEmpty)
        player.stop()
    }
}
#endif
