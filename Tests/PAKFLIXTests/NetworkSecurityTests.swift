import XCTest
@testable import PAKFLIX

private final class SecurityFixtureRoot {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("pakflix-security-tests-" + UUID().uuidString)
    deinit { try? FileManager.default.removeItem(at: url) }
}
private actor SecurityTransport: SessionTransport {
    var data: Data
    let status: Int
    let error: URLError?
    var requests: [URLRequest] = []
    init(data: Data, status: Int, error: URLError?) {
        self.data = data; self.status = status; self.error = error
    }
    nonisolated func cancel() { }
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request); if let error { throw error }
        return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
    func replaceResponse(_ data: Data) { self.data = data }
    func count() -> Int { requests.count }
    func last() -> URLRequest? { requests.last }
}
private func securityTransport(_ json: Any = ["Items": [], "TotalRecordCount": 0], status: Int = 200, error: URLError? = nil) -> SecurityTransport {
    SecurityTransport(data: (try? JSONSerialization.data(withJSONObject: json)) ?? Data(), status: status, error: error)
}
private func securitySession(_ server: String = "https://media.example.test/jellyfin") -> Session {
    Session(serverUrl: server, serverName: "Fixture", userId: "fixture", userName: "Fixture", accessToken: "security-synthetic-token", deviceId: "fixture")
}

final class NetworkOriginTests: XCTestCase {
    private func allowed(_ base: String, _ raw: String) throws { XCTAssertNoThrow(try NetworkPolicy(server:base).resolve(raw)) }
    private func denied(_ base: String, _ raw: String) throws { XCTAssertThrowsError(try NetworkPolicy(server:base).resolve(raw)) }
    func testSameHTTPS() throws { try allowed("https://media.example.test", "https://media.example.test/image") }
    func testSameLANHTTP() throws { try allowed("http://192.168.1.9:8096", "http://192.168.1.9:8096/image") }
    func testEffectiveDefaultPorts() throws { try allowed("https://media.example.test:443", "https://media.example.test/image"); try allowed("http://media.example.test", "http://media.example.test:80/image") }
    func testCaseNormalizedHostAndScheme() throws { try allowed("HTTPS://MEDIA.EXAMPLE.TEST", "https://media.example.test/image") }
    func testIPv4() throws { try allowed("http://127.0.0.1:8096", "/image") }
    func testIPv6CanonicalLiteral() throws { try allowed("http://[::1]:8096", "http://[0:0:0:0:0:0:0:1]:8096/image") }
    func testDifferentHostRejected() throws { try denied("https://media.example.test", "https://other.example.test/image") }
    func testDifferentPortRejected() throws { try denied("https://media.example.test", "https://media.example.test:8443/image") }
    func testDifferentSchemeRejectedBothWays() throws { try denied("https://media.example.test", "http://media.example.test/image"); try denied("http://media.example.test", "https://media.example.test/image") }
    func testHostnamePrefixAttack() throws { try denied("https://media.example.test", "https://media.example.test.attacker.invalid/image") }
    func testUserinfoRejected() throws { try denied("https://media.example.test", "https://media.example.test@attacker.invalid/image"); XCTAssertThrowsError(try NetworkPolicy(server:"https://user:pw@media.example.test")) }
    func testMalformedUnsupportedAndLongURLs() throws {
        for raw in ["", "https:/broken", "file:///etc/passwd", "data:text/plain,test", "javascript:alert(1)", "https://media.example.test/%ZZ", "https://media.example.test/space here", "https://media.example.test/" + String(repeating:"a",count:16_384)] { try denied("https://media.example.test",raw) }
    }
    func testRelativeURLQueryAndEncoding() throws {
        let policy=try NetworkPolicy(server:"https://media.example.test")
        XCTAssertEqual(try policy.resolve("Videos/item?name=a%20b").path,"/Videos/item")
        XCTAssertEqual(URLComponents(url:try policy.resolve("/Videos/item?name=a%20b"),resolvingAgainstBaseURL:false)?.queryItems?.first?.value,"a b")
    }
    func testReverseProxyPrefixAndAlreadyPrefixedPath() throws {
        let policy=try NetworkPolicy(server:"https://media.example.test/jellyfin/")
        XCTAssertEqual(try policy.resolve("/Videos/item").path,"/jellyfin/Videos/item")
        XCTAssertEqual(try policy.resolve("/jellyfin/Videos/item").path,"/jellyfin/Videos/item")
        XCTAssertEqual(try policy.resolve("https://media.example.test/root").path,"/root")
    }
    func testIDNAndTrailingDotCanonicalization() throws {
        try allowed("https://bücher.example", "https://xn--bcher-kva.example/image")
        try allowed("https://media.example.test.", "https://media.example.test/image")
    }
    func testEncodedHostnameBackslashFragmentsAndBaseQueriesRejected() throws {
        for raw in ["https://%6dedia.example.test/image", "https://media.example.test\\@attacker.invalid/image", "https://media.example.test/image#fragment", "//attacker.invalid/image"] { try denied("https://media.example.test",raw) }
        XCTAssertThrowsError(try NetworkPolicy(server:"https://media.example.test?api_key=synthetic"))
        XCTAssertThrowsError(try NetworkPolicy(server:"https://media.example.test:999999999999999999999"))
    }
    func testCredentialInsertedOnlyAfterApprovalAndDeduplicated() throws {
        let p=try NetworkPolicy(server:"https://media.example.test")
        XCTAssertThrowsError(try p.authenticatedURL("https://other.invalid/video?api_key=existing",token:"secret"))
        let url=try p.authenticatedURL("/video?API_KEY=old&apiKey=older&quality=original",token:"new token+&")
        let items=URLComponents(url:url,resolvingAgainstBaseURL:false)!.queryItems!
        XCTAssertEqual(items.filter{ NetworkPolicy.isCredentialQuery($0.name) }.count,1)
        XCTAssertEqual(items.first{$0.name=="api_key"}?.value,"new token+&")
    }
    func testSanitizedErrorsAndImageKeysOmitCredentialsAndSignatures() throws {
        let a=URL(string:"https://media.example.test/image?maxWidth=320&api_key=secret&X-Amz-Signature=signed")!
        let b=URL(string:"https://media.example.test/image?maxWidth=320&api_key=other")!
        XCTAssertEqual(NetworkPolicy.cacheIdentity(a),NetworkPolicy.cacheIdentity(b))
        XCTAssertFalse(NetworkPolicy.cacheIdentity(a).contains("secret")); XCTAssertFalse(NetworkPolicy.cacheIdentity(a).contains("signed"))
        let error=NetworkPolicy.safeError(URLError(.timedOut,userInfo:[NSURLErrorFailingURLStringErrorKey:a.absoluteString]))
        XCTAssertFalse(error.localizedDescription.contains("secret")); XCTAssertTrue((error as NSError).userInfo[NSURLErrorFailingURLStringErrorKey]==nil)
        XCTAssertFalse(NetworkPolicyError.unapprovedOrigin.localizedDescription.contains("http"))
    }
    func testPublicProviderLinksCannotCarryAuthOrUnsafeSchemes() {
        XCTAssertNil(ProviderLink(["Name":"Unsafe","Url":"https://external.invalid?api_key=secret"]))
        XCTAssertNil(ProviderLink(["Name":"Unsafe","Url":"https://user:pw@external.invalid/"]))
        XCTAssertNil(ProviderLink(["Name":"Unsafe","Url":"file:///etc/passwd"]))
        XCTAssertNotNil(ProviderLink(["Name":"Public","Url":"https://www.themoviedb.org/movie/123"]))
    }
}

@MainActor
final class NetworkRequestSecurityTests: XCTestCase {
    private let root=SecurityFixtureRoot()
    private func api(_ transport: SecurityTransport, server: String = "https://media.example.test/jellyfin") -> JellyfinAPI {
        JellyfinAPI(session:securitySession(server),metadataRoot:root.url.appendingPathComponent("metadata"),subtitleRoot:root.url.appendingPathComponent("subtitles"),transportFactory:{transport})
    }
    private var movie: MediaItem { MediaItem(["Id":"movie","Name":"Fixture","Type":"Movie"]) }
    private func source(direct: Bool=false, directURL: String?=nil, transcode: String?=nil) -> [String:Any] {
        var row:[String:Any]=["Id":"source","SupportsDirectPlay":direct,"Container":"mkv","MediaStreams":[]]
        if let directURL { row["DirectStreamUrl"]=directURL }; if let transcode { row["TranscodingUrl"]=transcode }
        return ["MediaSources":[row]]
    }
    func testCatalogApprovedRequestHasAuthAndProxyPrefix() async throws {
        let t=securityTransport(),a=api(t); _=try await a.catalog(kind:"Movie",start:0,limit:10)
        let request=await t.last();XCTAssertTrue(request?.value(forHTTPHeaderField:"Authorization")?.contains("security-synthetic-token")==true)
        XCTAssertEqual(request?.url?.path,"/jellyfin/Users/fixture/Items")
    }
    func testUnapprovedInitialSubtitleFailsBeforeNetworkAndNoFile() async throws {
        let t=securityTransport(),a=api(t)
        let stream=MediaStream(["Index":1,"Type":"Subtitle","DeliveryUrl":"https://other.invalid/sub?api_key=synthetic"])
        do { _=try await a.downloadSubtitle(stream,cacheKey:"subtitle");XCTFail("Accepted external subtitle") } catch { XCTAssertTrue(error is NetworkPolicyError) }
        let count=await t.count();XCTAssertEqual(count,0);XCTAssertFalse(FileManager.default.fileExists(atPath:a.subtitleRoot.path))
    }
    func testApprovedSubtitleRetainsCompatibleQueryAndHeaderAuthentication() async throws {
        let t=securityTransport(["fixture":true]),a=api(t)
        let stream=MediaStream(["Index":1,"Type":"Subtitle","Codec":"subrip","DeliveryUrl":"/Videos/movie/Subtitles/1.srt"])
        let file=try await a.downloadSubtitle(stream,cacheKey:"subtitle")
        let request=await t.last();XCTAssertEqual(request?.value(forHTTPHeaderField:"X-Emby-Token"),"security-synthetic-token")
        XCTAssertEqual(URLComponents(url:request!.url!,resolvingAgainstBaseURL:false)?.queryItems?.first{$0.name=="api_key"}?.value,"security-synthetic-token")
        XCTAssertTrue(file.path.hasPrefix(a.context!.subtitleFolder.path + "/"))
    }
    func testArtworkProfileChapterAndTrickplayRequestsAuthenticated() async throws {
        let a=api(securityTransport())
        let portrait=try XCTUnwrap(a.artworkRequest(item:nil,type:"Primary",width:128,userID:"fixture"))
        let poster=try XCTUnwrap(a.artworkRequest(item:movie,type:"Primary",width:320))
        XCTAssertNotNil(portrait.value(forHTTPHeaderField:"Authorization"));XCTAssertNotNil(poster.value(forHTTPHeaderField:"Authorization"))
        for path in ["/Items/movie/Images/Chapter/0?maxWidth=320","/Videos/movie/Trickplay/320/0.jpg"] {
            let request=try XCTUnwrap(a.imageRequest(path:path));XCTAssertEqual(request.value(forHTTPHeaderField:"X-Emby-Token"),"security-synthetic-token")
        }
        XCTAssertNil(a.imageRequest(path:"https://other.invalid/image"))
    }
    func testBitmapCapabilitiesAreLimitedToOriginalMatroska() async throws {
        let t=securityTransport(source(direct:true)), a=api(t)
        _=try await a.playback(for:movie,subtitleIndex:4)
        let request=await t.last()
        let body=try XCTUnwrap(JSONSerialization.jsonObject(with:try XCTUnwrap(request?.httpBody)) as? [String:Any])
        let profile=try XCTUnwrap(body["DeviceProfile"] as? [String:Any])
        let subtitles=try XCTUnwrap(profile["SubtitleProfiles"] as? [[String:Any]])
        for codec in ["pgssub","dvdsub"] {
            let entry=try XCTUnwrap(subtitles.first { $0["Format"] as? String == codec })
            XCTAssertEqual(entry["Method"] as? String,"Embed")
            XCTAssertEqual(entry["Container"] as? String,"mkv")
        }
        XCTAssertEqual(body["SubtitleStreamIndex"] as? Int,4)
    }
    func testAudiobookNegotiatesAudioAndUsesTheAudioEndpoint() async throws {
        let transport = securityTransport(["MediaSources": [["Id": "source", "SupportsDirectPlay": true, "Container": "m4b"]]])
        let client = api(transport)
        let book = MediaItem(["Id": "book", "Name": "Fixture", "Type": "AudioBook"])
        let choice = try await client.playback(for: book)
        XCTAssertEqual(choice.url.path, "/jellyfin/Audio/book/stream")
        let request = await transport.last()
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request?.httpBody)) as? [String: Any])
        let profile = try XCTUnwrap(body["DeviceProfile"] as? [String: Any])
        let directPlay = try XCTUnwrap(profile["DirectPlayProfiles"] as? [[String: String]])
        XCTAssertEqual(directPlay.first?["Type"], "Audio")
        XCTAssertTrue((profile["SubtitleProfiles"] as? [Any])?.isEmpty == true)
        let descriptor = try PlaybackMediaDescriptor(choice: choice, owner: XCTUnwrap(client.context))
        XCTAssertEqual(descriptor.demuxer, "mov")
        XCTAssertFalse(descriptor.address.absoluteString.contains("security-synthetic-token"))
    }

    func testDirectPlayInitiationUsesApprovedURL() async throws {
        let a=api(securityTransport(source(direct:true)));let choice=try await a.playback(for:movie)
        XCTAssertEqual(choice.method,"Direct Play");XCTAssertEqual(choice.url.path,"/jellyfin/Videos/movie/stream")
#if PAKFLIX_SECURE_MEDIA_GATEWAY
        XCTAssertTrue((URLComponents(url:choice.url,resolvingAgainstBaseURL:false)?.queryItems ?? []).allSatisfy { !NetworkPolicy.isCredentialQuery($0.name) })
#else
        XCTAssertEqual(URLComponents(url:choice.url,resolvingAgainstBaseURL:false)?.queryItems?.filter{NetworkPolicy.isCredentialQuery($0.name)}.count,1)
#endif
    }
    func testDirectStreamCrossOriginRejected() async throws {
        let a=api(securityTransport(source(directURL:"https://other.invalid/video?api_key=server-value")))
        do { _=try await a.playback(for:movie);XCTFail("Accepted external media") } catch { XCTAssertEqual(error as? NetworkPolicyError,.unapprovedOrigin) }
    }
    func testApprovedDirectStreamAndTranscodePaths() async throws {
        let direct=api(securityTransport(source(directURL:"/Videos/movie/stream?api_key=old")))
        let directChoice = try await direct.playback(for:movie)
        XCTAssertEqual(directChoice.method,"Direct Stream")
        let transcode=api(securityTransport(source(transcode:"/jellyfin/Videos/movie/master.m3u8?api_key=old")))
        let result=try await transcode.playback(for:movie,maxBitrate:5_000_000)
        XCTAssertEqual(result.method,"Transcode");XCTAssertEqual(result.url.path,"/jellyfin/Videos/movie/master.m3u8")
#if PAKFLIX_SECURE_MEDIA_GATEWAY
        XCTAssertTrue((URLComponents(url:result.url,resolvingAgainstBaseURL:false)?.queryItems ?? []).allSatisfy { !NetworkPolicy.isCredentialQuery($0.name) })
#else
        XCTAssertEqual(URLComponents(url:result.url,resolvingAgainstBaseURL:false)?.queryItems?.filter{NetworkPolicy.isCredentialQuery($0.name)}.count,1)
#endif
    }
    func testCrossOriginTranscodeAndMediaProbeFailBeforeFetch() async throws {
        let t=securityTransport(source(transcode:"http://media.example.test/jellyfin/master.m3u8")),a=api(t)
        do { _=try await a.playback(for:movie,maxBitrate:1000);XCTFail("Accepted downgrade") } catch { XCTAssertTrue(error is NetworkPolicyError) }
        let before=await t.count()
        do { try await a.firstMediaByte(URL(string:"https://other.invalid/media?api_key=secret")!,timeout:1);XCTFail("Probed external origin") } catch { XCTAssertTrue(error is NetworkPolicyError) }
        let after=await t.count();XCTAssertEqual(before,after)
    }
    func testMalformedPageCannotReplaceValidCachedPage() async throws {
        let t=securityTransport(["Items":[["Id":"movie","Name":"Fixture","Type":"Movie"]],"TotalRecordCount":1]),a=api(t)
        let first=try await a.catalog(kind:"Movie",start:0,limit:10);XCTAssertEqual(first.items.first?.id,"movie")
        let files=(FileManager.default.enumerator(at:a.metadataRoot!,includingPropertiesForKeys:nil)?.allObjects as? [URL] ?? []).filter{$0.pathExtension=="json"}
        XCTAssertFalse(files.isEmpty)
        let previous=try files.map { try Data(contentsOf:$0) }
        await t.replaceResponse(try JSONSerialization.data(withJSONObject:["unexpected":"payload"]))
        do { _=try await a.catalog(kind:"Movie",start:0,limit:10);XCTFail("Malformed payload became empty success") } catch { XCTAssertTrue(error is APIError) }
        XCTAssertEqual(try files.map { try Data(contentsOf:$0) },previous)
    }
    func testMalformedIdentityAndInvalidTotalsFail() throws {
        for row in [["Name":"missing"],["Id":"item"],["Id":"","Type":"Movie"]] {
            XCTAssertThrowsError(try ValidatedPayload.media(row))
        }
        let totals: [Any] = [-1, true, 1.5, "0"]
        for total in totals { XCTAssertThrowsError(try ValidatedPayload.page(["Items":[],"TotalRecordCount":total])) }
        XCTAssertThrowsError(try ValidatedPayload.page(["Items":"not-array","TotalRecordCount":0]))
        XCTAssertEqual(try ValidatedPayload.page(["Items":[],"TotalRecordCount":0]).total,0)
    }
    func testNetworkFailureIsSanitizedAndDoesNotExpireSession() async throws {
        let t=securityTransport(error:URLError(.timedOut,userInfo:[NSURLErrorFailingURLStringErrorKey:"https://fixture.invalid/?api_key=secret"])),a=api(t)
        var rejected=false;a.onUnauthorized={_ in rejected=true}
        do { _=try await a.catalog(kind:"Movie",start:0,limit:10);XCTFail("Expected timeout") } catch { XCTAssertFalse(error.localizedDescription.contains("secret"));XCTAssertEqual((error as? URLError)?.code,.timedOut) }
        XCTAssertFalse(rejected);XCTAssertNotNil(a.session)
    }
    func testUnauthorizedAndForbiddenRemainDistinct() async throws {
        for code in [401,403] {
            let a=api(securityTransport(status:code));var rejected=false;a.onUnauthorized={_ in rejected=true}
            do { _=try await a.catalog(kind:"Movie",start:0,limit:10);XCTFail("Expected server error") } catch { }
            XCTAssertEqual(rejected,code==401)
        }
    }
    func testUnsafeLoginBaseRejectsPasswordBeforeTransport() async throws {
        let t=securityTransport(),a=api(t)
        for server in ["file:///tmp/session","https://user:pw@media.example.test","https://media.example.test?api_key=secret"] {
            do { _=try await a.signIn(server:server,username:"fixture",password:"synthetic");XCTFail("Invalid login accepted") } catch { XCTAssertTrue(error is NetworkPolicyError) }
        }
        let count=await t.count();XCTAssertEqual(count,0)
    }
    func testRejectedImageCannotWriteOrPopulateCache() async throws {
        let t=securityTransport(),a=api(t),cache=ArtworkCache(root:root.url.appendingPathComponent("artwork"))
        var request=URLRequest(url:URL(string:"https://other.invalid/image?api_key=secret")!);request.setValue("secret",forHTTPHeaderField:"X-Emby-Token")
        do { _=try await cache.data(for:request,namespace:a.cacheNamespace!,context:a.context);XCTFail("Accepted external image") } catch { XCTAssertTrue(error is NetworkPolicyError) }
        let count=await t.count();XCTAssertEqual(count,0);XCTAssertFalse(FileManager.default.fileExists(atPath:root.url.appendingPathComponent("artwork").path))
    }
    func testTrickplayUsesApprovedContextAndRejectsExternalBeforeFetch() async throws {
        let t=securityTransport(),a=api(t)
        let png=Data(base64Encoded:"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a/RsAAAAASUVORK5CYII=")!
        await t.replaceResponse(png)
        let cache=TrickplayCache(client:URLSession(configuration:.ephemeral))
        let request=try XCTUnwrap(a.imageRequest(path:"/Videos/movie/Trickplay/320/0.jpg"))
        let image=try await cache.sprite(request:request,key:"approved",context:a.context)
        XCTAssertEqual(image.width,1)
        let before=await t.count()
        let external=URLRequest(url:URL(string:"https://other.invalid/sprite?api_key=secret")!)
        do { _=try await cache.sprite(request:external,key:"rejected",context:a.context);XCTFail("External sprite accepted") } catch { XCTAssertTrue(error is NetworkPolicyError) }
        let after=await t.count();XCTAssertEqual(before,after)
    }
    func testRetiredContextCannotStartAuthenticatedWork() async throws {
        let t=securityTransport(),a=api(t),owner=a.context!
        let request=try owner.policy.request("/image",session:owner.session)
        a.retire()
        do { _=try await owner.data(for:request);XCTFail("Retired request sent") } catch { XCTAssertTrue(error is CancellationError) }
        let count=await t.count();XCTAssertEqual(count,0)
    }
}

private final class RedirectServer: @unchecked Sendable {
    let process=Process()
    private let input=Pipe(),output=Pipe()
    private let lock=NSLock()
    let source: String
    let sink: String
    init() throws {
        let script=URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("security/redirect_fixture.py")
        process.executableURL=URL(fileURLWithPath:"/usr/bin/python3");process.arguments=[script.path]
        process.standardInput=input;process.standardOutput=output;process.standardError=FileHandle.nullDevice
        try process.run()
        let info=try JSONSerialization.jsonObject(with:Self.line(output.fileHandleForReading)) as! [String:Int]
        source="http://127.0.0.1:\(info["source"]!)";sink="http://127.0.0.1:\(info["sink"]!)"
    }
    private static func line(_ file: FileHandle) throws -> Data {
        var data=Data()
        while data.count<65_536 {
            guard let byte=try file.read(upToCount:1),!byte.isEmpty else { throw URLError(.cannotParseResponse) }
            if byte.first==10 { return data };data.append(byte)
        }
        throw URLError(.cannotParseResponse)
    }
    private func exchange(_ command: String) throws -> Data {
        lock.lock();defer{lock.unlock()}
        try input.fileHandleForWriting.write(contentsOf:Data((command+"\n").utf8))
        return try Self.line(output.fileHandleForReading)
    }
    func message(_ command: String) async throws -> Data {
        try await Task.detached { try self.exchange(command) }.value
    }
    func stop() {
        if process.isRunning { try? input.fileHandleForWriting.write(contentsOf:Data("quit\n".utf8));process.waitUntilExit() }
    }
    deinit { stop() }
}
@MainActor
final class RedirectSecurityTests: XCTestCase {
    private func owner(_ server: RedirectServer) -> SessionContext {
        SessionContext(session:securitySession(server.source),transport:URLSessionTransport(configuration:.ephemeral),subtitleRoot:FileManager.default.temporaryDirectory.appendingPathComponent("security-never-written"))
    }
    private func stats(_ server: RedirectServer) async throws -> [String:[String:Any]] {
        try JSONSerialization.jsonObject(with:await server.message("stats")) as! [String:[String:Any]]
    }
    private func sinkRequests(_ stats: [String:[String:Any]]) -> Int { stats.filter{$0.key.hasPrefix("sink")}.values.reduce(0){$0+($1["requests"] as? Int ?? 0)} }
    func testActualSameOriginRedirectPreservesCustomAuth() async throws {
        let server=try RedirectServer();defer{server.stop()};let owner=owner(server)
        var request=try owner.policy.request("/redirect/same",session:owner.session)
        request.setValue(owner.session.accessToken,forHTTPHeaderField:"X-Emby-Token")
        let (data,_)=try await owner.data(for:request);XCTAssertEqual(String(decoding:data,as:UTF8.self),"fixture")
        let observed=try await stats(server);XCTAssertEqual(observed["source/final"]?["authorization"] as? Bool,true)
        XCTAssertEqual(observed["source/final"]?["custom_token"] as? Bool,true);XCTAssertEqual(sinkRequests(observed),0)
    }
    func testActualCrossOriginRedirectNeverReachesSink() async throws {
        let server=try RedirectServer();defer{server.stop()};let owner=owner(server)
        let request=try owner.policy.request("/redirect/cross",session:owner.session,tokenHeader:true,queryToken:true)
        do { _=try await owner.data(for:request);XCTFail("Followed cross origin") } catch { XCTAssertEqual(error as? NetworkPolicyError,.redirectDenied) }
        let observed=try await stats(server);XCTAssertEqual(sinkRequests(observed),0);XCTAssertTrue(owner.isValid)
        XCTAssertEqual(observed["source/redirect/cross"]?["custom_token"] as? Bool,true)
    }
    func testActualStreamingProbeStopsCrossOriginRedirect() async throws {
        let server=try RedirectServer();defer{server.stop()}
        let root=SecurityFixtureRoot()
        let api=JellyfinAPI(session:securitySession(server.source),metadataRoot:root.url,subtitleRoot:root.url.appendingPathComponent("subtitles"))
        let url=try api.context!.policy.authenticatedURL("/redirect/cross",token:api.session!.accessToken)
        do { try await api.firstMediaByte(url,timeout:3);XCTFail("Streaming probe followed external redirect") } catch { XCTAssertEqual(error as? NetworkPolicyError,.redirectDenied) }
        let observed=try await stats(server);XCTAssertEqual(sinkRequests(observed),0);XCTAssertNotNil(api.session)
    }
    func testActualStreamingProbeAcceptsSameOriginRedirect() async throws {
        let server=try RedirectServer();defer{server.stop()}
        let root=SecurityFixtureRoot()
        let api=JellyfinAPI(session:securitySession(server.source),metadataRoot:root.url,subtitleRoot:root.url.appendingPathComponent("subtitles"))
        let url=try api.context!.policy.authenticatedURL("/redirect/same",token:api.session!.accessToken)
        try await api.firstMediaByte(url,timeout:3)
        let observed=try await stats(server);XCTAssertEqual(observed["source/final"]?["custom_token"] as? Bool,true)
    }
    func testSchemeAndPortRedirectDecisionRejectsBeforeForwarding() throws {
        let original=URLRequest(url:URL(string:"https://media.example.test/path?api_key=synthetic")!)
        for target in ["http://media.example.test/path","https://media.example.test:8443/path","https://other.invalid/path"] {
            let delegate=try AuthenticatedRedirectDelegate(request:original)
            XCTAssertNil(delegate.redirected(URLRequest(url:URL(string:target)!)))
            XCTAssertEqual(delegate.failure,.redirectDenied)
        }
    }
    func testActualMultipleSameOriginHopsSucceed() async throws {
        let server=try RedirectServer();defer{server.stop()};let owner=owner(server)
        let request=try owner.policy.request("/redirect/chain/0",session:owner.session)
        _=try await owner.data(for:request)
        let observed=try await stats(server);XCTAssertEqual(observed["source/final"]?["authorization"] as? Bool,true)
        XCTAssertEqual(sinkRequests(observed),0)
    }
    func testActualRedirectLoopStopsWithoutRetryStorm() async throws {
        let server=try RedirectServer();defer{server.stop()};let owner=owner(server)
        let request=try owner.policy.request("/redirect/loop",session:owner.session,queryToken:true)
        do { _=try await owner.data(for:request);XCTFail("Infinite redirect accepted") } catch {
            XCTAssertTrue(error is NetworkPolicyError || (error as? URLError)?.code == .httpTooManyRedirects)
            XCTAssertFalse(error.localizedDescription.contains("security-synthetic-token"))
        }
        let observed=try await stats(server);XCTAssertLessThanOrEqual(observed["source/redirect/loop"]?["requests"] as? Int ?? 100,10)
    }
    func testActualPOSTRedirectDoesNotLeakLoginPassword() async throws {
        let server=try RedirectServer();defer{server.stop()}
        let transport=URLSessionTransport(configuration:.ephemeral);defer{transport.cancel()}
        var request=URLRequest(url:URL(string:server.source+"/redirect/cross")!)
        request.httpMethod="POST";request.httpBody=Data("{\"Pw\":\"synthetic\"}".utf8)
        do { _=try await transport.data(for:request);XCTFail("Forwarded password") } catch { XCTAssertEqual(error as? NetworkPolicyError,.redirectDenied) }
        let observed=try await stats(server);XCTAssertEqual(sinkRequests(observed),0)
        XCTAssertEqual(observed["source/redirect/cross"]?["password_body"] as? Bool,true)
    }
    func testRetirementDuringActualRequestBlocksLateRedirect() async throws {
        let server=try RedirectServer();defer{server.stop()};let owner=owner(server)
        let request=try owner.policy.request("/hold",session:owner.session,queryToken:true)
        let pending=Task { try await owner.data(for:request) }
        let arrived=try JSONSerialization.jsonObject(with:await server.message("await-hold")) as! [String:Bool]
        XCTAssertEqual(arrived["arrived"],true)
        owner.invalidate();_=try await server.message("release")
        do { _=try await pending.value;XCTFail("Retired result returned") } catch { XCTAssertTrue(error is CancellationError) }
        let observed=try await stats(server);XCTAssertEqual(sinkRequests(observed),0)
    }
    func testCancelledTaskDoesNotReturnNetworkResponse() async throws {
        let server=try RedirectServer();defer{server.stop()};let owner=owner(server)
        let request=try owner.policy.request("/hold",session:owner.session)
        let pending=Task { try await owner.data(for:request) }
        _=try await server.message("await-hold");pending.cancel();_=try await server.message("release")
        do { _=try await pending.value;XCTFail("Cancelled task completed") } catch { XCTAssertTrue(error is CancellationError || (error as? URLError)?.code == .cancelled) }
        let observed=try await stats(server);XCTAssertEqual(sinkRequests(observed),0)
    }
}
