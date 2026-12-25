import XCTest
import Security
@testable import PAKFLIX

/// Routes the actual production adapter's Security queries into separate fixture
/// entries; no SecItem operation or real credential is used by these tests.
private final class NamespacedSecurity: KeychainOperations {
    var entries: [String: Data] = [:]
    var touched: [String] = []
    func key(_ query: [String: Any]) -> String {
        let key = (query[kSecAttrService as String] as? String ?? "") + "|" + (query[kSecAttrAccount as String] as? String ?? "")
        touched.append(key); return key
    }
    func copy(_ query: [String: Any]) -> (OSStatus, Data?) {
        let data = entries[key(query)]; return (data == nil ? errSecItemNotFound : errSecSuccess, data)
    }
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        let key = key(query); guard entries[key] != nil else { return errSecItemNotFound }
        entries[key] = attributes[kSecValueData as String] as? Data; return errSecSuccess
    }
    func add(_ entry: [String: Any]) -> OSStatus {
        let key = key(entry); guard entries[key] == nil else { return errSecDuplicateItem }
        entries[key] = entry[kSecValueData as String] as? Data; return errSecSuccess
    }
    func delete(_ query: [String: Any]) -> OSStatus { entries.removeValue(forKey: key(query)); return errSecSuccess }
}
final class EnvironmentIsolationTests: XCTestCase {
    private var root: URL!
    private var production: AppEnvironment!
    private var qa: AppEnvironment!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("pakflix-environment-fixture-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        production = environment(.production); qa = environment(.qa)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }
    private func environment(_ variant: AppEnvironment.Variant) -> AppEnvironment {
        AppEnvironment(variant: variant, bundleID: variant == .qa ? AppEnvironment.qaBundleID : AppEnvironment.previewBundleID,
                       home: root.appendingPathComponent("home"), caches: root.appendingPathComponent("cache"), temporary: root.appendingPathComponent("temp"))
    }
    private var qaInfo: [String: Any] { ["PAKFLIXVariant": "qa", "CFBundleExecutable": "PAKFLIXQA"] }
    private func session(_ user: String) -> Session {
        Session(serverUrl: "https://fixture.invalid", serverName: "Fixture", userId: user, userName: user, accessToken: "synthetic", deviceId: "fixture")
    }
    func testBundleResolutionAndLaunchGateRejectMixedIdentity() throws {
        XCTAssertNotEqual(production.bundleID, qa.bundleID)
        XCTAssertNoThrow(try qa.validateLaunch(info: qaInfo))
        XCTAssertThrowsError(try production.validateLaunch(info: qaInfo))
        XCTAssertThrowsError(try qa.validateLaunch(info: [:]))
        let wrong = AppEnvironment(variant: .qa, bundleID: production.bundleID, home: root, caches: root, temporary: root)
        XCTAssertThrowsError(try wrong.validateLaunch(info: qaInfo))
    }
    func testPublicReleaseHasIndependentStorageAndNeverImportsPreviewCredentials() throws {
        let release = AppEnvironment(variant: .production, bundleID: AppEnvironment.releaseBundleID,
                                     home: root, caches: root, temporary: root)
        XCTAssertNoThrow(try release.validateLaunch(info: [:]))
        XCTAssertNil(release.legacyURL)
        XCTAssertNil(release.legacyAudioDefaultsDomain)
        XCTAssertNotEqual(release.keychainService, production.keychainService)
        XCTAssertNotEqual(release.journalURL, production.journalURL)
        XCTAssertNotEqual(release.cacheRoot, production.cacheRoot)
        XCTAssertNotEqual(release.subtitleRoot, production.subtitleRoot)
    }

    func testActualKeychainQueriesAreIndependent() throws {
        let security = NamespacedSecurity()
        try production.persistence(operations: security).save(session("production"))
        security.touched.removeAll()
        try qa.persistence(operations: security).save(session("qa"))
        XCTAssertTrue(security.touched.allSatisfy { $0 == qa.keychainService + "|" + qa.keychainAccount })
        XCTAssertEqual(security.entries.count, 2)
    }
    func testDefaultsResolutionAndNoQALegacyAudioFallback() throws {
        XCTAssertNotEqual(production.defaultsDomain, qa.defaultsDomain)
        XCTAssertNotEqual(qa.defaultsDomain, qa.bundleID, "NSUserDefaults rejects its own bundle ID as a named suite")
        let suite = "pakflix.fixture." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(qa.audioPreference(defaults: defaults, legacyDefaults: { _ in XCTFail("QA accessed preview fallback"); return nil }), "Automatic")
        defaults.set("CoreAudio", forKey: "audioOutput")
        XCTAssertEqual(qa.audioPreference(defaults: defaults), "CoreAudio")
    }
    func testJournalWritesStayUnderEnvironmentSupport() throws {
        let security = NamespacedSecurity()
        try qa.persistence(operations: security).save(session("qa"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: qa.journalURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: production.journalURL.path))
        XCTAssertNotEqual(qa.applicationSupport, production.applicationSupport)
    }
    func testPersistentMetadataWriteAndClearAreSeparate() throws {
        let s = session("same")
        let a = MetadataCache(session: s, root: production.metadataRoot), b = MetadataCache(session: s, root: qa.metadataRoot)
        a.save(PagedItems(items: [MediaItem(["Id":"production", "Type":"Movie", "Name":"Production"])], total:1, returned:1), key:"fixture")
        b.save(PagedItems(items: [MediaItem(["Id":"qa", "Type":"Movie", "Name":"QA"])], total:1, returned:1), key:"fixture")
        b.clear()
        XCTAssertNil(b.load("fixture")); XCTAssertEqual(a.load("fixture")?.items.first?.id, "production")
        XCTAssertNotEqual(qa.artworkRoot, production.artworkRoot)
    }
    func testQANeverReadsEvenCorruptProductionLegacyFixture() throws {
        let legacy = try XCTUnwrap(production.legacyURL)
        try FileManager.default.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = Data("intentionally corrupt production fixture".utf8); try data.write(to: legacy)
        XCTAssertNil(qa.legacyURL)
        XCTAssertNil(try qa.persistence(operations: NamespacedSecurity()).load())
        XCTAssertEqual(try Data(contentsOf: legacy), data)
        XCTAssertFalse(FileManager.default.fileExists(atPath: qa.journalURL.path))
    }
    func testQASignOutPreservesProductionCredentialAndJournal() throws {
        let security = NamespacedSecurity()
        let p = production.persistence(operations: security), q = qa.persistence(operations: security)
        try p.save(session("production")); try q.save(session("qa"))
        let before = try Data(contentsOf: production.journalURL)
        security.touched.removeAll(); try q.signOut()
        XCTAssertTrue(security.touched.allSatisfy { $0.hasPrefix(qa.keychainService + "|") })
        XCTAssertEqual(try Data(contentsOf: production.journalURL), before)
        XCTAssertEqual(try production.persistence(operations: security).load()?.userId, "production")
        XCTAssertNil(try qa.persistence(operations: security).load())
    }
    func testProductionRetainsExactPriorPathsAndMigrationPolicy() {
        XCTAssertEqual(production.keychainService, "com.pakflix.native.credentials.v1")
        XCTAssertEqual(production.journalURL, root.appendingPathComponent("home/Library/Application Support/PAKFLIX-Native/AuthState/v1/state.json"))
        XCTAssertEqual(production.metadataRoot, root.appendingPathComponent("cache/PAKFLIX/Metadata", isDirectory: true))
        XCTAssertEqual(production.artworkRoot, root.appendingPathComponent("cache/PAKFLIX/Artwork", isDirectory: true))
        XCTAssertEqual(production.subtitleRoot, root.appendingPathComponent("temp/PAKFLIX-Subtitles-v2", isDirectory: true))
        XCTAssertNotNil(production.legacyURL); XCTAssertEqual(production.legacyAudioDefaultsDomain, "com.pakflix.phase25.workspace.preview")
    }
    func testRepeatedConfigurationResolutionRetainsQAIdentity() {
        let again = environment(.qa)
        XCTAssertEqual(again.bundleID, qa.bundleID); XCTAssertEqual(again.keychainService, qa.keychainService)
        XCTAssertEqual(again.journalURL, qa.journalURL); XCTAssertEqual(again.defaultsDomain, qa.defaultsDomain)
        XCTAssertEqual(again.subtitleRoot, qa.subtitleRoot)
    }
    func testQARelaunchRestoresOnlyQAAndHonorsSignOut() throws {
        let security = NamespacedSecurity()
        try production.persistence(operations: security).save(session("production"))
        XCTAssertNil(try qa.persistence(operations: security).load())
        try qa.persistence(operations: security).save(session("qa"))
        XCTAssertEqual(try environment(.qa).persistence(operations: security).load()?.userId, "qa")
        try qa.persistence(operations: security).signOut()
        XCTAssertNil(try environment(.qa).persistence(operations: security).load())
    }
    func testSessionGenerationsRemainDistinctInsideQATempRoot() throws {
        let transport = URLSessionTransport(configuration: .ephemeral)
        let a = SessionContext(session: session("qa"), transport: transport, subtitleRoot: qa.subtitleRoot)
        let b = SessionContext(session: session("qa"), transport: URLSessionTransport(configuration:.ephemeral), subtitleRoot:qa.subtitleRoot)
        XCTAssertNotEqual(a.id,b.id); XCTAssertNotEqual(a.subtitleFolder,b.subtitleFolder)
        XCTAssertEqual(a.subtitleFolder.deletingLastPathComponent(),qa.subtitleRoot)
        a.invalidate(); XCTAssertThrowsError(try a.commit { XCTFail("Retired QA session committed") })
        XCTAssertTrue(b.isValid)
    }
    func testAllMutableFilesystemNamespacesAreDisjoint() {
        let p = [production.applicationSupport,production.cacheRoot,production.subtitleRoot,production.logsRoot]
        let q = [qa.applicationSupport,qa.cacheRoot,qa.subtitleRoot,qa.logsRoot]
        for a in p { for b in q { XCTAssertNotEqual(a,b); XCTAssertFalse(a.path.hasPrefix(b.path + "/")); XCTAssertFalse(b.path.hasPrefix(a.path + "/")) } }
    }
    func testQADiagnosticsContainOnlyAllowlistedEnvironmentData() throws {
        try qa.recordQADiagnostics(info: qaInfo.merging(["accessToken":"must-not-be-logged", "CFBundleVersion":"fixture"]) { _,new in new })
        let log = try Data(contentsOf: qa.logsRoot.appendingPathComponent("environment.json"))
        let text = String(decoding:log,as:UTF8.self)
        XCTAssertFalse(text.contains("must-not-be-logged")); XCTAssertFalse(text.contains("accessToken"))
        XCTAssertTrue(text.contains("disabled")); XCTAssertTrue(text.contains("com.pakflix.mac.qa"))
        try production.recordQADiagnostics(info: [:])
        XCTAssertFalse(FileManager.default.fileExists(atPath: production.logsRoot.path))
    }
}
