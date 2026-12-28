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
