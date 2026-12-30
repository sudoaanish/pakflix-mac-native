import XCTest
@testable import PAKFLIX

@MainActor
final class ContentAndSubtitleTests: XCTestCase {
    func item(_ id: String, _ name: String = "Title") -> MediaItem { MediaItem(["Id": id, "Name": name, "Type": "Movie"]) }
    func sub(_ index: Int, language: String = "eng", sdh: Bool = false, forced: Bool = false) -> MediaStream {
        MediaStream(["Index": index, "Type": "Subtitle", "Language": language, "IsHearingImpaired": sdh, "IsForced": forced])
    }
    func testUnsupportedCachedResumeAndArtworkInheritance() {
        let movie = item("movie")
        let audio = MediaItem(["Id":"audio","Type":"AudioBook"])
        XCTAssertEqual(uniqueItems([audio,movie]).map(\.id),["movie"])
        let season = MediaItem(["Id":"season","Type":"Season","ParentBackdropItemId":"series","ParentLogoItemId":"series","ChildCount":10,"UserData":["UnplayedItemCount":7]])
        let restored = MediaItem(season.cacheJSON)
        XCTAssertTrue(restored.hasBackdrop); XCTAssertTrue(restored.hasLogo)
        XCTAssertEqual(restored.childCount,10); XCTAssertEqual(restored.unplayedCount,7)
    }
    func testWideArtworkPrefersJellyfinThumbAndKeepsFallbacks() {
        let wide = MediaItem(["Id": "movie", "Type": "Movie", "ImageTags": ["Thumb": "thumb", "Primary": "poster"],
                              "BackdropImageTags": ["backdrop"]])
        XCTAssertEqual(wide.wideArtworkOrder, ["Thumb", "Backdrop", "Primary"])
        let inherited = MediaItem(["Id": "movie", "Type": "Movie", "ParentThumbItemId": "parent"])
        XCTAssertEqual(inherited.wideArtworkOrder, ["Thumb", "Primary"])
        XCTAssertEqual(MediaItem(["Id": "movie", "Type": "Movie"]).wideArtworkOrder, ["Primary"])
    }

    func testGuestStarsAreNotCrewAndChapterIndicesSurviveCache() {
        let episode = MediaItem(["Id":"e","Type":"Episode","People":[["Id":"a","Type":"Actor"],["Id":"g","Type":"GuestStar"],["Id":"w","Type":"Writer"]],"Chapters":[["Name":"One","StartPositionTicks":0],["Name":"Two","StartPositionTicks":85080000]]])
        XCTAssertEqual(episode.guestStars.map(\.id),["g"]); XCTAssertEqual(episode.crew.map(\.id),["w"])
        XCTAssertEqual(MediaItem(episode.cacheJSON).chapters.map(\.index),[0,1])
    }
    func testTrickplaySheetBoundariesAndVariableAspect() {
        let info = TrickplayInfo(["Width":320,"Height":132,"TileWidth":10,"TileHeight":10,"ThumbnailCount":870,"Interval":10000])
        XCTAssertEqual(info.location(seconds:999)?.sheet,0); XCTAssertEqual(info.location(seconds:1000)?.sheet,1)
        XCTAssertEqual(info.location(seconds:1000)?.row,0); XCTAssertEqual(info.location(seconds:1000)?.column,0)
        XCTAssertEqual(info.location(seconds:99999)?.sheet,8); XCTAssertEqual(info.location(seconds:99999)?.row,6); XCTAssertEqual(info.location(seconds:99999)?.column,9)
        XCTAssertNil(info.location(seconds:.nan)); XCTAssertNil(TrickplayInfo([:]).location(seconds:0))
    }
    @MainActor func testPreviewIgnoresStaleCardEntryAndSmallGeometryUpdates() async throws {
        let preview = HoverPreview(); preview.anchors = ["a":CGRect(x:100,y:100,width:300,height:170)]
        preview.enter(item("a"),anchor:"a",keyboard:true)
        try await Task.sleep(nanoseconds:10_000_000)
        preview.enter(item("b"),anchor:"b")
        XCTAssertEqual(preview.item?.id,"a")
        preview.updateAnchors(["a":CGRect(x:100.1,y:100,width:300,height:170)])
        XCTAssertEqual(preview.item?.id,"a")
        preview.dismiss(); XCTAssertNil(preview.item)
    }
    func testTrickplayConcurrentSheetRequestsAreCoalesced() async throws {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [SpriteProtocol.self]
        let cache = TrickplayCache(client:URLSession(configuration:config))
        SpriteProtocol.count = 0
        let request = URLRequest(url:URL(string:"https://pakflix-sprite-test.invalid/0.jpg")!)
        async let first = cache.sprite(request:request,key:"sheet")
        async let second = cache.sprite(request:request,key:"sheet")
        let (a,b) = try await (first,second)
        XCTAssertEqual(a.width,1); XCTAssertEqual(b.width,1); XCTAssertEqual(SpriteProtocol.count,1)
        _ = try await cache.sprite(request:request,key:"sheet")
        XCTAssertEqual(SpriteProtocol.count,1)
        await cache.clear()
        _ = try await cache.sprite(request:request,key:"sheet")
        XCTAssertEqual(SpriteProtocol.count,2)
    }
    @MainActor func testTimelineHoverDoesNotSeekAndReleaseClearsPreview() {
        let slider = TimelineSlider(frame:NSRect(x:0,y:0,width:300,height:28)); slider.maxValue = 100; slider.doubleValue = 12
        var commits:[Double] = []; var previews:[Double?] = []
        slider.committed = { commits.append($0) }; slider.hovered = { previews.append($0) }
        let event = NSEvent.mouseEvent(with:.mouseMoved,location:NSPoint(x:150,y:14),modifierFlags:[],timestamp:0,windowNumber:0,context:nil,eventNumber:0,clickCount:0,pressure:0)!
        slider.mouseMoved(with:event)
        XCTAssertTrue(commits.isEmpty); XCTAssertEqual(previews.last!!,50,accuracy:2)
        slider.mouseExited(with:event); XCTAssertNil(previews.last!)
        slider.dragging = true; slider.doubleValue = 60; slider.valueChanged()
        XCTAssertEqual(previews.last!!,60); XCTAssertTrue(commits.isEmpty)
        slider.finishScrubbing()
        XCTAssertEqual(commits,[60]); XCTAssertFalse(slider.dragging); XCTAssertNil(previews.last!)
    }
    func testDuplicatesAndEmptyIdentitiesCannotBecomeRailSlots() {
        XCTAssertEqual(uniqueItems([item("a"), item("a"), item(""), item("b")]).map(\.id), ["a", "b"])
    }
    func testFreshCatalogRemovesDeletedItemsAndMovesNewTitlesToFront() {
        var bucket = CatalogBucket()
        bucket.append(PagedItems(items: [item("old"), item("removed")], total: 2, returned: 2), reset: true)
        bucket.append(PagedItems(items: [item("new"), item("old"), item("old")], total: 2, returned: 3), reset: true)
        XCTAssertEqual(bucket.items.map(\.id), ["new", "old"])
        XCTAssertEqual(bucket.nextIndex, 3) // Advance by server rows, independently of deduplication.
    }
    func testFullEnglishSDHWinsOverPlainAndForcedTracks() {
        XCTAssertEqual(preferredEnglishSubtitle([sub(2), sub(3, sdh: true), sub(1, sdh: true, forced: true)]), 3)
        XCTAssertEqual(preferredEnglishSubtitle([sub(2), sub(1, forced: true)]), 2)
        XCTAssertEqual(preferredEnglishSubtitle([sub(1, language: "fra")]), nil)
        XCTAssertEqual(preferredEnglishSubtitle([sub(5, language: "en-US")]), 5)
        let cc = MediaStream(["Index": 6, "Type": "Subtitle", "Language": "eng", "DisplayTitle": "English CC"])
        XCTAssertEqual(preferredEnglishSubtitle([sub(2), cc]), 6)
    }
    func testMetadataCacheRepairsLegacyDuplicateRows() {
        let session = Session(serverUrl: "https://pakflix-cache-test.invalid", serverName: "Test", userId: UUID().uuidString, userName: "Test", accessToken: "test", deviceId: "test")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pakflix-cache-test-" + UUID().uuidString)
        let cache = MetadataCache(session: session, root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        cache.save(PagedItems(items: [item("a"), item("a"), item("b")], total: 100, returned: 3), key: "row")
        // Write a legacy corrupt record directly: using save() alone would only test the write-side cleanup.
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)!.allObjects as! [URL]
        let file = files.first { $0.pathExtension == "json" }!
        let legacy: [String: Any] = ["Items": [item("a").cacheJSON, item("a").cacheJSON, item("b").cacheJSON], "Total": 100, "Returned": 3]
        try! JSONSerialization.data(withJSONObject: legacy).write(to: file)
        XCTAssertEqual(cache.load("row")?.items.map(\.id), ["a", "b"])
        XCTAssertEqual(cache.load("row")?.total, 100)
    }
    func testExternalSubtitleRetriesAndReusesSuccessfulDownload() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SubtitleProtocol.self]
        let session = Session(serverUrl: "https://pakflix-sub-test.invalid", serverName: "Test", userId: "test", userName: "Test", accessToken: "test", deviceId: "test")
        let api = JellyfinAPI(session: session, configuration: config)
        let stream = MediaStream(["Index": 2, "Type": "Subtitle", "Codec": "subrip", "DeliveryUrl": "/subtitle.srt"])
        SubtitleProtocol.count = 0
        let key = UUID().uuidString
        let first = try await api.downloadSubtitle(stream, cacheKey: key)
        defer { try? FileManager.default.removeItem(at: first) }
        let second = try await api.downloadSubtitle(stream, cacheKey: key)
        XCTAssertEqual(first, second)
        XCTAssertEqual(SubtitleProtocol.count, 2)
        XCTAssertTrue(try String(contentsOf: first).contains("English subtitle"))
    }
}

private final class SubtitleProtocol: URLProtocol {
    static var count = 0
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "pakflix-sub-test.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.count += 1
        let status = Self.count == 1 ? 503 : 200
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("1\n00:00:00,000 --> 00:00:01,000\nEnglish subtitle\n".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class SpriteProtocol: URLProtocol {
    static var count = 0
    override class func canInit(with request:URLRequest)->Bool { request.url?.host == "pakflix-sprite-test.invalid" }
    override class func canonicalRequest(for request:URLRequest)->URLRequest { request }
    override func startLoading() {
        Self.count += 1
        let response = HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!
        client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
        let data = Data(base64Encoded:"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+j2ioAAAAASUVORK5CYII=")!
        client?.urlProtocol(self,didLoad:data); client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

extension ContentAndSubtitleTests {
    func testTrickplayFallbackUsesItsOwnSourceAndSeparatesSheetsAndTitles() throws {
        let info: [String: Any] = ["Width": 160, "Height": 90, "TileWidth": 2, "TileHeight": 2,
                                   "ThumbnailCount": 12, "Interval": 1000]
        let item = MediaItem(["Id": "movie", "Type": "Movie", "Trickplay": ["movie": ["160": info]]])
        let choice = try XCTUnwrap(TrickplaySelection(item: item, selectedSourceID: "alternate"))
        XCTAssertEqual(choice.sourceID, "movie")
        XCTAssertEqual(choice.info.location(seconds: 3.9)?.sheet, 0)
        XCTAssertEqual(choice.info.location(seconds: 4)?.sheet, 1)
        XCTAssertNotEqual(choice.sheetKey(contextID: "account", itemID: "movie", sheet: 0),
                          choice.sheetKey(contextID: "account", itemID: "other", sheet: 0))
        let multi = MediaItem(["Id": "movie", "Type": "Movie",
                               "Trickplay": ["movie": ["160": info], "alternate": ["160": info]]])
        XCTAssertEqual(TrickplaySelection(item: multi, selectedSourceID: "alternate")?.sourceID, "alternate")
    }

    func testPlaybackTimeFormatsHourBoundary() {
        XCTAssertEqual(playbackTime(3599), "59:59")
        XCTAssertEqual(playbackTime(3600), "1:00:00")
        XCTAssertEqual(playbackTime(6167), "1:42:47")
        XCTAssertEqual(playbackTime(.infinity), "0:00")
    }
}
