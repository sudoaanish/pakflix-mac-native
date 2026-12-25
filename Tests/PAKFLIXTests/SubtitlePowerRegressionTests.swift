import XCTest
import IOKit.pwr_mgt
@testable import PAKFLIX

private func subtitle(_ method: Any? = nil, external: Bool = false, url: Any? = nil) -> MediaStream {
    var j: [String:Any] = ["Index":2,"Type":"Subtitle","Codec":"subrip","Language":"eng","IsExternal":external,"IsDefault":true,"IsForced":false]
    if let method { j["DeliveryMethod"] = method }; if let url { j["DeliveryUrl"] = url }
    return MediaStream(j)
}
private func media(_ stream: MediaStream, transcode: Bool = true, selected: Int? = nil) -> PlaybackChoice {
    PlaybackChoice(item:MediaItem(["Id":"same","Name":"Synthetic","Type":"Movie"]), source:MediaSource(["Id":"same-source","Container":"mkv"]),url:URL(string:transcode ? "http://127.0.0.1:24680/main.m3u8" : "http://127.0.0.1:24680/video")!,method:transcode ? "Transcode" : "Direct Play",audioIndex:nil,playSessionID:nil,subtitleIndex:selected)
}
final class SubtitleDeliveryRegressionTests: XCTestCase {
    func testEmbeddedOriginal() { let s=subtitle();XCTAssertEqual(SubtitleDeliveryRoute.resolve(s,choice:media(s,transcode:false)),.native) }
    func testEmbeddedBecomesExternal() { let s=subtitle("External",url:"/sub.srt");XCTAssertFalse(s.isExternal);XCTAssertEqual(SubtitleDeliveryRoute.resolve(s,choice:media(s)),.external) }
    func testExternalSource() { let s=subtitle("External",external:true,url:"/sub.srt");XCTAssertEqual(SubtitleDeliveryRoute.resolve(s,choice:media(s)),.external) }
    func testNativeHLSContract() { let s=subtitle("Hls");XCTAssertEqual(SubtitleDeliveryRoute.resolve(s,choice:media(s)),.native) }
    func testExplicitEmbed() { let s=subtitle("Embed");XCTAssertEqual(SubtitleDeliveryRoute.resolve(s,choice:media(s)),.native) }
    func testConfirmedBurnIn() { let s=subtitle("Encode");XCTAssertEqual(SubtitleDeliveryRoute.resolve(s,choice:media(s,selected:2)),.burnedIn) }
    func testUnselectedEncodeIsNotClaimedActive() { let s=subtitle("Encode");if case .unsupported = SubtitleDeliveryRoute.resolve(s,choice:media(s,selected:3)) {} else { XCTFail() } }
    func testOriginalEmbeddedTrackIgnoresTranscodeDeliveryPolicy() {
        let s=subtitle("Encode")
        XCTAssertEqual(SubtitleDeliveryRoute.resolve(s,choice:media(s,transcode:false,selected:2)),.native)
    }
    func testOriginalBitmapTracksRemainNative() {
        for codec in ["pgssub", "pgs", "hdmv_pgs_subtitle", "dvdsub", "dvd_subtitle"] {
            let s=MediaStream(["Index":4,"Type":"Subtitle","Codec":codec,"DeliveryMethod":"Encode","IsExternal":false])
            XCTAssertEqual(SubtitleDeliveryRoute.resolve(s,choice:media(s,transcode:false)),.native)
            if case .unsupported = SubtitleDeliveryRoute.resolve(s,choice:media(s)) {} else { XCTFail("Unselected bitmap incorrectly claimed burned in") }
        }
    }
    func testExternalBitmapIsNotMistakenForEmbeddedTrack() {
        let s=MediaStream(["Index":2,"Type":"Subtitle","Codec":"pgssub","DeliveryMethod":"External","IsExternal":true,"DeliveryUrl":"/subtitle.sup"])
        if case .unsupported = SubtitleDeliveryRoute.resolve(s,choice:media(s,transcode:false)) {} else { XCTFail() }
    }
    func testResponseSelectionOverridesRequestedBurnInAssumption() {
        let s=subtitle("Encode")
        let c=PlaybackChoice(item:media(s).item,source:MediaSource(["Id":"s","DefaultSubtitleStreamIndex":3]),url:media(s).url,method:"Transcode",audioIndex:nil,playSessionID:nil,subtitleIndex:2)
        if case .unsupported = SubtitleDeliveryRoute.resolve(s,choice:c) {} else { XCTFail("Server selected another track") }
    }
    func testMissingMethodOnHLSIsAccurateFailure() { let s=subtitle(url:"/sub.srt");if case .unsupported = SubtitleDeliveryRoute.resolve(s,choice:media(s)) {} else { XCTFail() } }
    func testMissingExternalURL() { let s=subtitle("External");if case .unsupported = SubtitleDeliveryRoute.resolve(s,choice:media(s)) {} else { XCTFail() } }
    func testMalformedURLMetadata() { let s=subtitle("External",url:42);XCTAssertTrue(s.malformedDeliveryURL);if case .unsupported = SubtitleDeliveryRoute.resolve(s,choice:media(s)) {} else { XCTFail() } }
    func testUnknownAndMalformedMethods() { for m:Any in ["FutureMethod",true,2.5,["x"]] { let s=subtitle(m,url:"/sub.srt");if case .unsupported = SubtitleDeliveryRoute.resolve(s,choice:media(s)) {} else { XCTFail() } } }
    func testNumericSchemaValues() { for (i,m): (Int,SubtitleDeliveryMethod) in [(0,.encode),(1,.embed),(2,.external),(3,.hls),(4,.drop)] { XCTAssertEqual(SubtitleDeliveryMethod(i),m) } }
    func testDropIsNotNativeFallback() { let s=subtitle("Drop");if case .unsupported = SubtitleDeliveryRoute.resolve(s,choice:media(s)) {} else { XCTFail() } }
    func testForcedAndDefaultPreferencePreserved() {
        let forced=MediaStream(["Index":3,"Type":"Subtitle","Language":"eng","IsForced":true,"IsDefault":true,"DeliveryMethod":"External","DeliveryUrl":"/f.srt"])
        XCTAssertTrue(forced.isForced);XCTAssertTrue(forced.isDefault);XCTAssertEqual(preferredEnglishSubtitle([subtitle(),forced]),2)
    }
    func testDeliveryDoesNotEnterCacheWithURL() { let s=subtitle("External",url:"/sub.srt?api_key=synthetic");XCTAssertNil(s.safeCacheJSON["DeliveryUrl"]) }
}

final class TransportRegressionTests: XCTestCase {
    func testResumeSeekAndBufferHold() {
        var p=PlaybackTransportPolicy()
        XCTAssertFalse(p.decision(requested:true,opened:false,frame:false,paused:false,idle:true,ended:false,failed:false,seeking:false,buffering:false,position:0,now:0).hold)
        for (n,seek,buf) in [(1.0,false,false),(2,true,false),(3,false,true)] {
            XCTAssertTrue(p.decision(requested:true,opened:true,frame:true,paused:false,idle:false,ended:false,failed:false,seeking:seek,buffering:buf,position:200+n,now:n).hold)
        }
    }
    func testReplacementRollbackAndPause() {
        var p=PlaybackTransportPolicy();_ = p.decision(requested:true,opened:true,frame:true,paused:false,idle:false,ended:false,failed:false,seeking:false,buffering:false,position:40,now:1)
        p.beginReplacement(now:2)
        XCTAssertTrue(p.decision(requested:true,opened:false,frame:false,paused:false,idle:true,ended:false,failed:false,seeking:false,buffering:true,position:0,now:3).hold)
        p.finishReplacement()
        XCTAssertTrue(p.decision(requested:true,opened:true,frame:true,paused:false,idle:false,ended:false,failed:false,seeking:false,buffering:false,position:41,now:4).hold)
        XCTAssertFalse(p.decision(requested:true,opened:true,frame:true,paused:true,idle:false,ended:false,failed:false,seeking:false,buffering:false,position:41,now:5).hold)
        XCTAssertTrue(p.decision(requested:true,opened:true,frame:true,paused:false,idle:false,ended:false,failed:false,seeking:false,buffering:false,position:42,now:6).hold)
    }
    func testTerminalStatesAndResetRejectStaleFrame() {
        var p=PlaybackTransportPolicy()
        for (requested,ended,failed) in [(false,false,false),(true,true,false),(true,false,true)] {
            XCTAssertFalse(p.decision(requested:requested,opened:true,frame:true,paused:false,idle:false,ended:ended,failed:failed,seeking:false,buffering:false,position:1,now:1).hold)
        }
        p.reset();XCTAssertFalse(p.activated)
        XCTAssertFalse(p.decision(requested:false,opened:true,frame:true,paused:false,idle:false,ended:false,failed:false,seeking:false,buffering:false,position:2,now:2).hold)
    }
    func testStallDeadlineIsBounded() {
        var p=PlaybackTransportPolicy();_ = p.decision(requested:true,opened:true,frame:true,paused:false,idle:false,ended:false,failed:false,seeking:false,buffering:false,position:1,now:1)
        XCTAssertFalse(p.decision(requested:true,opened:true,frame:true,paused:false,idle:false,ended:false,failed:false,seeking:false,buffering:true,position:1,now:122).hold)
    }
    func testDuplicateAndReorderedEventsCannotOverrideLiveState() {
        var p=PlaybackTransportPolicy()
        for i in 0..<20 { XCTAssertTrue(p.decision(requested:true,opened:true,frame:true,paused:false,idle:false,ended:false,failed:false,seeking:i%2==0,buffering:i%3==0,position:Double(i),now:Double(i)).hold) }
    }
}

private final class ReleaseCounter: @unchecked Sendable {
    private let lock=NSLock()
    private var stored=0
    var value:Int { lock.lock();defer {lock.unlock()};return stored }
    func add(_ amount:Int) {lock.lock();stored += amount;lock.unlock()}
}
@MainActor
final class PowerFailureRegressionTests: XCTestCase {
    func testAcquisitionFailureAndRecovery() {
        var fail=true,created=0;let released=ReleaseCounter()
        let p=PlaybackPowerController(acquire:{created += 1;return (fail ? kIOReturnError : kIOReturnSuccess,7)},release:{_ in released.add(1);return kIOReturnSuccess})
        p.update(playing:true);XCTAssertFalse(p.isHoldingAssertion);XCTAssertNotNil(p.error)
        fail=false;p.update(playing:true);XCTAssertTrue(p.isHoldingAssertion);XCTAssertNil(p.error)
        p.update(playing:true);XCTAssertEqual(created,2)
        p.release();p.release();XCTAssertEqual(released.value,1)
    }
    func testRapidStartStopAndShutdown() {
        let count=ReleaseCounter()
        var p:PlaybackPowerController?=PlaybackPowerController(acquire:{count.add(1);return(kIOReturnSuccess,1)},release:{_ in count.add(-1);return kIOReturnSuccess})
        for _ in 0..<20 {p!.update(playing:true);p!.update(playing:true);XCTAssertEqual(count.value,1);p!.update(playing:false);XCTAssertEqual(count.value,0)}
        p!.update(playing:true);p=nil;XCTAssertEqual(count.value,0)
    }
}

private actor LateSubtitleTransport: SessionTransport {
    private var pending: (URLRequest,CheckedContinuation<(Data,URLResponse),Error>)?
    private var ready: CheckedContinuation<Void,Never>?
    nonisolated func cancel() { } // Deliberately ignores cancellation.
    func data(for request: URLRequest) async throws -> (Data,URLResponse) {
        if request.url!.path.contains("sub.srt") {
            return try await withCheckedThrowingContinuation { pending=(request,$0);ready?.resume();ready=nil }
        }
        throw APIError.server(503)
    }
    func wait() async { if pending != nil {return};await withCheckedContinuation {ready=$0} }
    func complete(fail: Bool = false) {
        guard let (request,continuation)=pending else {return};pending=nil
        if fail {continuation.resume(throwing:URLError(.timedOut))}
        else {continuation.resume(returning:(Data("1\n00:00:00,000 --> 00:00:10,000\nSynthetic\n".utf8),HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!))}
    }
}
private final class SubtitleMemoryPersistence: SessionPersisting {
    var state: AuthenticationState = .neverAuthenticated
    func load() throws -> Session? {nil}
    func save(_ session:Session) throws { }
    func signOut() throws { }
    func expire() throws { }
}
@MainActor
final class SubtitleOwnershipRegressionTests: XCTestCase {
    private func scenario(_ action: String, fail: Bool = false) async throws {
        let t=LateSubtitleTransport(),root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let session=Session(serverUrl:"http://127.0.0.1:24680",serverName:"Fixture",userId:"same",userName:"Synthetic",accessToken:"synthetic-only",deviceId:"test")
        let api=JellyfinAPI(session:session,metadataRoot:root,subtitleRoot:root,transportFactory:{t})
        let model=AppModel(api:api,persistence:SubtitleMemoryPersistence(),startBackgroundTasks:false)
        let stream=subtitle("External",url:"/sub.srt")
        model.currentChoice=PlaybackChoice(item:MediaItem(["Id":"same","Name":"Synthetic","Type":"Movie"]),source:MediaSource(["Id":"same-source","Container":"mkv","MediaStreams":[["Index":2,"Type":"Subtitle","Codec":"subrip","DeliveryMethod":"External","DeliveryUrl":"/sub.srt"]]]),url:media(stream).url,method:"Transcode",audioIndex:nil,playSessionID:nil)
        model.screen = .player;model.selectSubtitleStream(2)
        await t.wait();let task=model.subtitleTask
        switch action {
        case "quality": model.changeQuality(2_000_000)
        case "session": api.activate(session) // Identical user and source, new identity.
        case "off": model.selectSubtitleStream(nil)
        default: model.stopPlayback(report:false)
        }
        model.subtitleStatus="Current generation marker"
        await t.complete(fail:fail);await task?.value
        XCTAssertEqual(model.subtitleStatus,"Current generation marker")
        XCTAssertNil(model.activeSubtitleIndex)
        model.stopPlayback(report:false);api.retire();try? FileManager.default.removeItem(at:root)
    }
    func testLateDownloadAfterQualityChangeSameSource() async throws {try await scenario("quality")}
    func testLateDownloadAfterIdenticalSessionReplacement() async throws {try await scenario("session")}
    func testCancelledSuccessCannotUndoOff() async throws {try await scenario("off")}
    func testOldFailureCannotReplaceCurrentStatus() async throws {try await scenario("off",fail:true)}
    func testStopDuringSubtitleAcquisition() async throws {try await scenario("stop")}
}

final class RepairIdentityRegressionTests: XCTestCase {
    func testRepairBuildCannotOpenOriginalGatewayIdentity() {
#if PAKFLIX_GATEWAY_REPAIR_TEST
        let old=AppEnvironment(variant:.gatewayTest,bundleID:"com.pakflix.mac.gatewaytest")
        XCTAssertThrowsError(try old.validateLaunch(info:["CFBundleExecutable":"PAKFLIXGatewayTest","PAKFLIXVariant":"gatewayTest","PAKFLIXSecureGateway":true]))
        let fresh=AppEnvironment(variant:.gatewayTest,bundleID:AppEnvironment.gatewayBundleID)
        XCTAssertNotEqual(fresh.keychainService,"com.pakflix.mac.gatewaytest.credentials.v1")
        XCTAssertNotEqual(fresh.defaultsDomain,"com.pakflix.mac.gatewaytest.preferences.v1")
        XCTAssertTrue(fresh.applicationSupport.path.hasSuffix("PAKFLIX-GatewayRepairTest"))
        XCTAssertNil(fresh.legacyURL)
#endif
    }
}

@MainActor
final class SubtitlePresentationRegressionTests: XCTestCase {
    private func model(method:String, selected:Int? = nil) -> AppModel {
        let session=Session(serverUrl:"http://127.0.0.1:24680",serverName:"Fixture",userId:"synthetic",userName:"Synthetic",accessToken:"synthetic-only",deviceId:"test")
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let api=JellyfinAPI(session:session,metadataRoot:root,subtitleRoot:root,transportFactory:{LateSubtitleTransport()})
        let model=AppModel(api:api,persistence:SubtitleMemoryPersistence(),startBackgroundTasks:false)
        model.screen = .player
        model.currentChoice=PlaybackChoice(item:MediaItem(["Id":"test","Name":"Synthetic","Type":"Movie"]),source:MediaSource(["Id":"source","Container":"mkv","MediaStreams":[["Index":2,"Type":"Subtitle","Codec":"subrip","DeliveryMethod":method]]]),url:URL(string:"http://127.0.0.1:24680/main.m3u8")!,method:"Transcode",audioIndex:nil,playSessionID:nil,subtitleIndex:selected)
        return model
    }
    func testBurnedSubtitleNeverCreatesDuplicateAttachment() {
        let m=model(method:"Encode",selected:2);m.selectSubtitleStream(2)
        XCTAssertEqual(m.activeSubtitleIndex,2);XCTAssertFalse(m.subtitleLoading);XCTAssertFalse(m.subtitleCanRetry);XCTAssertNil(m.subtitleTask)
        XCTAssertEqual(m.subtitleStatus, "", "Successful burn-in must not leave an overlay")
        m.stopPlayback(report:false);m.api.retire()
    }
    func testOffDoesNotClaimExistingBurnedPixelsWereRemoved() {
        let m=model(method:"Encode",selected:2);m.selectSubtitleStream(nil)
        XCTAssertNil(m.selectedSubtitleIndex);XCTAssertEqual(m.activeSubtitleIndex,2);XCTAssertTrue(m.subtitleStatus.contains("burned"))
        m.stopPlayback(report:false);m.api.retire()
    }
    func testRetryActivatesWhenNativeTrackListArrivesLate() async throws {
        let m=model(method:"Embed");m.selectSubtitleStream(2)
        await m.subtitleTask?.value
        XCTAssertTrue(m.subtitleStatus.contains("not discovered"));XCTAssertTrue(m.subtitleCanRetry)
        m.selectSubtitleStream(2);let retry=m.subtitleTask
        try await Task.sleep(nanoseconds:150_000_000)
        // Inject the published track-list event, exercising model activation and
        // backoff together; actual HLS rendition decoding is tested separately.
        m.player.subtitleTracks=[["id":NSNumber(value:1),"ff-index":NSNumber(value:2),"selected":NSNumber(value:true),"external":NSNumber(value:false)]]
        await retry?.value
        XCTAssertEqual(m.activeSubtitleIndex,2);XCTAssertFalse(m.subtitleLoading);XCTAssertFalse(m.subtitleCanRetry);XCTAssertEqual(m.subtitleStatus,"")
        m.stopPlayback(report:false);m.api.retire()
    }
    func testSelectionDuringReplacementWaitsForCommittedMetadata() {
        let m=model(method:"Embed")
        m.changeQuality(4_000_000);m.selectSubtitleStream(2)
#if PAKFLIX_SECURE_MEDIA_GATEWAY
        XCTAssertEqual(m.selectedSubtitleIndex,2);XCTAssertNil(m.subtitleTask)
        XCTAssertTrue(m.subtitleStatus.contains("Waiting for media change"))
#endif
        m.stopPlayback(report:false);m.api.retire()
    }
    func testUnsupportedContractHasNoFutileRetryLoop() {
        let m=model(method:"FutureMethod");m.selectSubtitleStream(2)
        XCTAssertFalse(m.subtitleCanRetry);XCTAssertFalse(m.subtitleLoading);XCTAssertNil(m.activeSubtitleIndex);XCTAssertNil(m.subtitleTask)
        m.stopPlayback(report:false);m.api.retire()
    }
}

private final class WebVTTTransport: SessionTransport {
    func cancel() { }
    func data(for request:URLRequest) async throws -> (Data,URLResponse) {
        (Data("WEBVTT\n\n00:00.000 --> 00:01.000\nSynthetic\n".utf8),HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
}
@MainActor
final class SubtitleAcquisitionFormatTests: XCTestCase {
    func testWebVTTKeepsCorrectLocalExtension() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let session=Session(serverUrl:"http://127.0.0.1:24680",serverName:"Fixture",userId:"synthetic",userName:"Synthetic",accessToken:"synthetic-only",deviceId:"test")
        let api=JellyfinAPI(session:session,metadataRoot:root,subtitleRoot:root,transportFactory:{WebVTTTransport()})
        defer {api.retire();try? FileManager.default.removeItem(at:root)}
        let file=try await api.downloadSubtitle(MediaStream(["Index":2,"Type":"Subtitle","Codec":"webvtt","DeliveryMethod":"External","DeliveryUrl":"/sub.vtt"]),cacheKey:"format")
        XCTAssertEqual(file.pathExtension,"vtt");XCTAssertTrue(try String(contentsOf:file).hasPrefix("WEBVTT"))
    }
}

private actor CountingSubtitleTransport: SessionTransport {
    private(set) var requests=0
    nonisolated func cancel() { }
    func data(for request:URLRequest) async throws -> (Data,URLResponse) {
        requests += 1
        return (Data("1\n00:00:00,000 --> 00:00:10,000\nSynthetic\n".utf8),HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
}
@MainActor
final class SubtitleRetryCacheRegressionTests: XCTestCase {
    func testFailedActivationEvictsOnlyOwnedFileAndRetryRefetches() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),transport=CountingSubtitleTransport()
        let session=Session(serverUrl:"http://127.0.0.1:24680",serverName:"Fixture",userId:"synthetic",userName:"Synthetic",accessToken:"synthetic-only",deviceId:"test")
        let api=JellyfinAPI(session:session,metadataRoot:root,subtitleRoot:root,transportFactory:{transport})
        let model=AppModel(api:api,persistence:SubtitleMemoryPersistence(),startBackgroundTasks:false)
        defer {model.stopPlayback(report:false);api.retire();try? FileManager.default.removeItem(at:root)}
        model.screen = .player
        model.currentChoice=PlaybackChoice(item:MediaItem(["Id":"test","Name":"Synthetic","Type":"Movie"]),source:MediaSource(["Id":"source","Container":"mkv","MediaStreams":[["Index":2,"Type":"Subtitle","Codec":"subrip","DeliveryMethod":"External","DeliveryUrl":"/sub.srt"]]]),url:URL(string:"http://127.0.0.1:24680/main.m3u8")!,method:"Transcode",audioIndex:nil,playSessionID:nil)
        // No native engine/window: attachment cannot activate, exercising its
        // real bounded failure/cleanup path rather than a preselected error flag.
        model.selectSubtitleStream(2);await model.subtitleTask?.value
        XCTAssertTrue(model.subtitleCanRetry);XCTAssertTrue(model.subtitleStatus.contains("did not activate"))
        let one=await transport.requests;XCTAssertEqual(one,1)
        let folder=try XCTUnwrap(api.context?.subtitleFolder)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil).isEmpty)
        model.selectSubtitleStream(2);await model.subtitleTask?.value
        let two=await transport.requests;XCTAssertEqual(two,2)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil).isEmpty)
    }
}


@MainActor
final class CursorLifecycleRegressionTests: XCTestCase {
    func testStopRestoresAndRejectsLatePlayerCallbacks() async throws {
        var changes: [Bool] = []
        let c = PlayerInteractionController(idleNanoseconds: 1_000_000, setCursorHidden: { changes.append($0) }, eligibleWindow: { true })
        c.canHide = { true }; c.start()
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(changes.last, true)
        c.stop(); let afterStop = changes.count
        c.activity(); c.menuTracking(false); c.flash("late")
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(changes.count, afterStop); XCTAssertEqual(changes.last, false)
        XCTAssertFalse(c.active); XCTAssertNil(c.feedback)
    }
    func testSuspendingCancelsPendingIdleHide() async throws {
        var hidden = false
        let c = PlayerInteractionController(idleNanoseconds: 10_000_000, setCursorHidden: { hidden = $0 }, eligibleWindow: { true })
        c.canHide = { true }; c.start(); c.suspend()
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertFalse(hidden); XCTAssertTrue(c.visible); c.stop()
    }
    func testPauseAndWindowEligibilityAreRecheckedAtDeadline() async throws {
        var hidden = false, playing = true, eligible = true
        let c = PlayerInteractionController(idleNanoseconds: 10_000_000, setCursorHidden: { hidden = $0 }, eligibleWindow: { eligible })
        c.canHide = { playing }; c.start(); playing = false
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertFalse(hidden)
        playing = true; c.activity(); eligible = false
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertFalse(hidden); c.stop()
    }
    func testMenuAndOverlayHoldPreventHiding() async throws {
        var hidden = false
        let c = PlayerInteractionController(idleNanoseconds: 1_000_000, setCursorHidden: { hidden = $0 }, eligibleWindow: { true })
        c.canHide = { true }; c.start(); c.menuTracking(true)
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(hidden)
        c.hold = true; c.menuTracking(false)
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(hidden); c.stop()
    }
}
