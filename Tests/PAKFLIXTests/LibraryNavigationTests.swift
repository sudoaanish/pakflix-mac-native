import XCTest
@testable import PAKFLIX

final class LibraryNavigationTests: XCTestCase {
    func testDefaultAndCustomizedOrderKeepHomePinnedAndLibraryIDsDistinct() throws {
        let home = NavigationTab(id: "home", screen: .home, name: "Home")
        let originals = NavigationTab(id: "originals", screen: .originals, name: "Originals")
        let collections = NavigationTab(id: "collections", screen: .collections, name: "Collections")
        let one = NavigationTab(id: "library|1", screen: .library("1"), name: "Movies")
        let two = NavigationTab(id: "library|2", screen: .library("2"), name: "Movies")
        let tabs = [home, collections, one, two, originals]
        let defaults = NavigationLayout()
        XCTAssertEqual(defaults.ordered(tabs).filter { defaults.visible($0.id) }, [home, collections, one, two])
        let layout = NavigationLayout(order: [two.id, "removed", originals.id, one.id],
                                      visibility: [one.id: false, originals.id: true, home.id: false])
        let saved = try JSONDecoder().decode(NavigationLayout.self, from: JSONEncoder().encode(layout))
        XCTAssertEqual(saved.ordered(tabs).filter { saved.visible($0.id) }, [home, two, originals, collections])
    }

    func testCollectionTitlesSortByReleaseYearThenPremiereDate() {
        let items = [
            MediaItem(["Id": "unknown", "Type": "Movie"]),
            MediaItem(["Id": "late", "Type": "Movie", "ProductionYear": 2016]),
            MediaItem(["Id": "november", "Type": "Movie", "ProductionYear": 2012, "PremiereDate": "2012-11-09T00:00:00Z"]),
            MediaItem(["Id": "year-only", "Type": "Series", "ProductionYear": 2012]),
            MediaItem(["Id": "june", "Type": "Movie", "ProductionYear": 2012, "PremiereDate": "2012-06-12T00:00:00Z"]),
            MediaItem(["Id": "early", "Type": "Movie", "PremiereDate": "2002-06-14T00:00:00Z"])
        ]
        XCTAssertEqual(collectionReleaseOrder(items).map(\.id),
                       ["early", "june", "november", "year-only", "late", "unknown"])
    }

    func testMediaStorageUsesSpecificPathsBeforeLibraryAssignments() throws {
        let drive = try XCTUnwrap(MediaStorageRules.pathKey(#"R:\"#))
        let remote = try XCTUnwrap(MediaStorageRules.pathKey(#"R:\Rclone"#))
        let rules = MediaStorageRules(paths: [drive: .server, remote: .cloud], libraries: ["movies": .server])
        XCTAssertEqual(rules.location(for: #"r:\RCLONE\movie.mkv"#), .cloud)
        XCTAssertEqual(rules.location(for: #"R:\Rclone Backup\movie.mkv"#), .server)
        XCTAssertNil(rules.location(for: #"T:\movie.mkv"#))
        XCTAssertNil(MediaStorageRules.pathKey("https://example.com/movie.mkv"))

        let mixed = MediaItem(["Id": "editions", "MediaSources": [
            ["Id": "one", "Path": #"R:\Rclone\movie.mkv"#],
            ["Id": "two", "Path": #"D:\movie.mkv"#]
        ]])
        XCTAssertTrue(rules.locations(for: mixed).isEmpty)
        XCTAssertEqual(rules.locations(for: mixed, ancestorIDs: ["movies"]), [.server, .cloud])
        let single = MediaItem(["Id": "single", "Path": #"R:\Rclone\movie.mkv"#])
        XCTAssertEqual(rules.locations(for: single, ancestorIDs: ["movies"]), [.cloud])
        XCTAssertNil(single.cacheJSON["Path"])
    }

    func testRecommendationRankingPrefersTagsAndExcludesWatchedAndExtras() {
        let seed = MediaItem(["Id": "seed", "Type": "Movie", "Genres": ["Horror"], "Tags": ["Time Loop"]])
        let genre = MediaItem(["Id": "genre", "Type": "Movie", "Genres": ["Horror"]])
        let tag = MediaItem(["Id": "tag", "Type": "Movie", "Tags": ["time loop"]])
        let watched = MediaItem(["Id": "watched", "Type": "Movie", "UserData": ["Played": true]])
        let trailer = MediaItem(["Id": "extra", "Type": "Video", "ExtraType": "Trailer"])
        XCTAssertEqual(WatchRecommendations.ranked([genre, watched, tag, seed, trailer, tag], for: seed).map(\.id),
                       ["tag", "genre"])
    }

    func testRemoteTrailerLinksOnlyAcceptSupportedHTTPSHosts() {
        let item = MediaItem(["RemoteTrailers": [
            ["Url": "https://www.youtube.com/watch?v=example"],
            ["Url": "https://www.youtube.com.example.org/watch?v=example"],
            ["Url": "http://youtu.be/example"],
            ["Url": "https://user@vimeo.com/123"]
        ]])
        XCTAssertEqual(item.trailerLinks.map(\.host), ["www.youtube.com"])
    }

    func testPersonalMediaCacheKeepsFoldersPhotosAndVideos() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = Session(serverUrl: "http://127.0.0.1", serverName: "Fixture", userId: "test",
                              userName: "Test", accessToken: "test", deviceId: "test")
        let cache = MetadataCache(session: session, root: root)
        let kinds = ["Folder", "PhotoAlbum", "Photo", "Video"]
        let items = kinds.map { MediaItem(["Id": $0, "Type": $0]) }
        let page = PagedItems(items: items, total: items.count, returned: items.count)
        cache.save(page, key: "personal|test")
        cache.save(page, key: "catalog|test")
        XCTAssertEqual(cache.load("personal|test")?.items.map(\.kind), kinds)
        XCTAssertEqual(cache.load("catalog|test")?.items.map(\.kind), ["Video"])
    }
}

private final class LibraryAvailabilityFixture: SessionTransport {
    func cancel() {}

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(query?.first(where: { $0.name == "IncludeItemTypes" })?.value, "AudioBook")
        let parent = query?.first(where: { $0.name == "ParentId" })?.value
        if parent == "unavailable" { throw URLError(.notConnectedToInternet) }
        let types = parent == "audio" ? ["AudioBook"] : ["Book"]
        let items = types.map { ["Id": $0, "Type": $0] }
        let data = try JSONSerialization.data(withJSONObject: ["Items": items, "TotalRecordCount": items.count])
        return (data, try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
    }
}

extension LibraryNavigationTests {
    @MainActor
    func testOnlyAccountLibrariesWithSupportedContentBecomeDestinations() async throws {
        let session = Session(serverUrl: "http://127.0.0.1", serverName: "Fixture", userId: UUID().uuidString,
                              userName: "Test", accessToken: "fixture", deviceId: "fixture")
        let api = JellyfinAPI(session: session, transportFactory: { LibraryAvailabilityFixture() })
        defer { api.retire() }
        let owner = try XCTUnwrap(api.context)
        let views = [
            LibraryView(["Id": "movies", "Name": "Movies", "CollectionType": "movies"]),
            LibraryView(["Id": "reading", "Name": "Comics", "CollectionType": "books"]),
            LibraryView(["Id": "audio", "Name": "Books", "CollectionType": "books"]),
            LibraryView(["Id": "unsupported", "Name": "Music", "CollectionType": "music"]),
            LibraryView(["Id": "unavailable", "Name": "More Audiobooks", "CollectionType": "books"])
        ]
        let confirmed = await api.supportedLibraryViews(views, previouslyConfirmed: [], owner: owner)
        XCTAssertEqual(confirmed.map(\.id), ["movies", "audio"])
        let refreshed = await api.supportedLibraryViews(views, previouslyConfirmed: ["unavailable", "removed"], owner: owner)
        XCTAssertEqual(refreshed.map(\.id), ["movies", "audio", "unavailable"])

        let model = AppModel(api: api, startBackgroundTasks: false)
        model.libraries = confirmed
        XCTAssertEqual(model.libraryDestinations.map(\.name), ["Movies", "Audiobooks"])
        XCTAssertEqual(model.navigationTabs.map(\.name), ["Home", "Movies", "Audiobooks"])
        XCTAssertEqual(model.availableNavigationTabs.dropFirst().map(\.name), ["Movies", "Audiobooks", "Originals"])
        model.setNavigationTab("library|audio", visible: false)
        defer { model.resetNavigationLayout() }
        XCTAssertEqual(model.navigationTabs.map(\.name), ["Home", "Movies"])
        XCTAssertEqual(model.availableNavigationTabs.dropFirst().map(\.name), ["Movies", "Audiobooks", "Originals"])
        XCTAssertEqual(model.libraryDestinations.map(\.name), ["Movies", "Audiobooks"])
    }
}

extension LibraryNavigationTests {
    @MainActor
    func testPersonalLibraryMergeIsLocalAndUsesAvailableMembers() throws {
        let session = Session(serverUrl: "http://127.0.0.1", serverName: "Fixture", userId: UUID().uuidString,
                              userName: "Test", accessToken: "fixture", deviceId: "fixture")
        let api = JellyfinAPI(session: session)
        let model = AppModel(api: api, startBackgroundTasks: false)
        defer { model.resetNavigationLayout(); api.retire() }
        let movies = LibraryView(["Id": "movies", "Name": "Movies", "CollectionType": "movies"])
        let media = LibraryView(["Id": "media", "Name": "Home Media", "CollectionType": "homevideos"])
        let photos = LibraryView(["Id": "photos", "Name": "Home Videos & Photos", "CollectionType": "photos"])
        model.libraries = [movies, media, photos]
        model.setPersonalLibraryGroup(PersonalLibraryGroup(name: " Personal ", libraryIDs: [media.id, photos.id, movies.id]))

        XCTAssertEqual(model.libraryDestinations.map(\.name), ["Movies", "Personal"])
        XCTAssertEqual(model.navigationTabs.map(\.name), ["Home", "Movies", "Personal"])
        XCTAssertEqual(model.mergedPersonalMembers.map(\.id), [media.id, photos.id])
        XCTAssertEqual(model.libraries.count, 3)
        model.screen = .personalFolder(libraryID: photos.id, folderID: "album", name: "Album")
        XCTAssertEqual(model.navigationSection, .mergedPersonalLibraries)

        let key = try XCTUnwrap(api.cacheNamespace)
        let data = try XCTUnwrap(AppEnvironment.current.preferences.data(forKey: "navigationLayout|" + key))
        let layout = try JSONDecoder().decode(NavigationLayout.self, from: data)
        XCTAssertEqual(layout.personalLibraryGroup?.libraryIDs, [media.id, photos.id])
        let prior = try JSONDecoder().decode(NavigationLayout.self, from: Data(#"{"order":[],"visibility":{}}"#.utf8))
        XCTAssertNil(prior.personalLibraryGroup)

        model.libraries = [movies, media]
        XCTAssertEqual(model.libraryDestinations.map(\.name), ["Movies", "Home Media"])
        model.libraries = [movies, media, photos]
        model.setPersonalLibraryGroup(nil)
        XCTAssertEqual(model.navigationTabs.map(\.name), ["Home", "Movies", "Home Media", "Home Videos & Photos"])
    }
}
