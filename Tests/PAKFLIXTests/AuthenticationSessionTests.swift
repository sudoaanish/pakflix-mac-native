import XCTest
import Security
@testable import PAKFLIX

private func fixture(_ user: String = "a") -> Session {
    Session(serverUrl: "https://\(user).pakflix-test.invalid", serverName: "Fixture", userId: user, userName: user, accessToken: "synthetic-\(user)", deviceId: "fixture-device")
}
private final class MemoryCredentials: CredentialStore {
    var data: Data?
    var readError: Error?, writeError: Error?, deleteError: Error?
    var writes = 0, deletes = 0
    func read() throws -> Data? { if let readError { throw readError }; return data }
    func write(_ data: Data) throws { writes += 1; if let writeError { throw writeError }; self.data = data }
    func delete() throws { deletes += 1; if let deleteError { throw deleteError }; data = nil }
}
private final class MemoryJournal: SessionJournal {
    var record: SessionJournalRecord?
    var failedState: SessionJournalRecord.State?
    var unavailable = false
    func read() throws -> SessionJournalRecord? { if unavailable { throw CredentialFailure.journal }; return record }
    func write(_ record: SessionJournalRecord) throws {
        if unavailable || failedState == record.state { throw CredentialFailure.journal }
        self.record = record
    }
}
private final class KeychainStub: KeychainOperations {
    var stored: Data? = Data("previous".utf8)
    var updateStatuses: [OSStatus] = [errSecSuccess]
    var addStatus = errSecSuccess, readStatus = errSecSuccess, deleteStatus = errSecSuccess
    var updates = 0, adds = 0, deletes = 0
    func copy(_ query: [String: Any]) -> (OSStatus, Data?) { (readStatus, stored) }
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        let status = updateStatuses[min(updates, updateStatuses.count - 1)]; updates += 1
        if status == errSecSuccess { stored = attributes[kSecValueData as String] as? Data }
        return status
    }
    func add(_ entry: [String: Any]) -> OSStatus { adds += 1; if addStatus == errSecSuccess { stored = entry[kSecValueData as String] as? Data }; return addStatus }
    func delete(_ query: [String: Any]) -> OSStatus { deletes += 1; if deleteStatus == errSecSuccess { stored = nil }; return deleteStatus }
}

final class CredentialLifecycleTests: XCTestCase {
    func testFirstLoginAndPersistedRestore() throws {
        let credentials = MemoryCredentials(), journal = MemoryJournal()
        let store = SessionPersistence(credentials: credentials, journal: journal, legacy: { nil })
        XCTAssertNil(try store.load()); XCTAssertEqual(store.state, .neverAuthenticated)
        try store.save(fixture()); XCTAssertEqual(store.state, .active)
        let reopened = SessionPersistence(credentials: credentials, journal: journal, legacy: { XCTFail("Unexpected import"); return nil })
        XCTAssertEqual(try reopened.load()?.userId, "a")
    }
    func testKeychainUpdatesWithoutDeleteOrAdd() throws {
        let stub = KeychainStub(); let store = KeychainCredentialStore(operations: stub)
        let new = Data("replacement".utf8); try store.write(new)
        XCTAssertEqual(stub.stored, new); XCTAssertEqual(stub.updates, 1); XCTAssertEqual(stub.adds, 0); XCTAssertEqual(stub.deletes, 0)
    }
    func testKeychainAddsOnlyMissingItem() throws {
        let stub = KeychainStub(); stub.updateStatuses = [errSecItemNotFound]
        try KeychainCredentialStore(operations: stub).write(Data("replacement".utf8))
        XCTAssertEqual(stub.adds, 1); XCTAssertEqual(stub.deletes, 0)
    }
    func testKeychainDuplicateAddRaceRetriesUpdate() throws {
        let stub = KeychainStub(); stub.updateStatuses = [errSecItemNotFound, errSecSuccess]; stub.addStatus = errSecDuplicateItem
        try KeychainCredentialStore(operations: stub).write(Data("replacement".utf8))
        XCTAssertEqual(stub.updates, 2); XCTAssertEqual(stub.adds, 1); XCTAssertEqual(stub.deletes, 0)
    }
    func testFailedUpdatePreservesPreviousAndPropagatesStatus() {
        for status in [errSecAuthFailed, errSecInteractionNotAllowed, errSecParam] {
            let stub = KeychainStub(); stub.updateStatuses = [status]
            XCTAssertThrowsError(try KeychainCredentialStore(operations: stub).write(Data("new".utf8)))
            XCTAssertEqual(stub.stored, Data("previous".utf8)); XCTAssertEqual(stub.deletes, 0); XCTAssertEqual(stub.adds, 0)
        }
    }
    func testFailedAddIsNotSuccess() {
        let stub = KeychainStub(); stub.updateStatuses = [errSecItemNotFound]; stub.addStatus = errSecAuthFailed
        XCTAssertThrowsError(try KeychainCredentialStore(operations: stub).write(Data()))
        XCTAssertEqual(stub.deletes, 0)
    }
    func testKeychainReadDeniedIsNotMissing() {
        let stub = KeychainStub(); stub.readStatus = errSecInteractionNotAllowed
        XCTAssertThrowsError(try KeychainCredentialStore(operations: stub).read())
        stub.readStatus = errSecItemNotFound; XCTAssertNil(try KeychainCredentialStore(operations: stub).read())
    }
    func testKeychainDeleteFailurePropagates() {
        let stub = KeychainStub(); stub.deleteStatus = errSecAuthFailed
        XCTAssertThrowsError(try KeychainCredentialStore(operations: stub).delete())
        XCTAssertNotNil(stub.stored)
        stub.deleteStatus = errSecItemNotFound; XCTAssertNoThrow(try KeychainCredentialStore(operations: stub).delete())
    }
    func testCorruptPayloadDoesNotFallBackToLegacy() {
        let c = MemoryCredentials(), j = MemoryJournal(); c.data = Data("broken".utf8)
        let store = SessionPersistence(credentials: c, journal: j, legacy: { XCTFail("Corrupt item must not trigger legacy import"); return fixture() })
        XCTAssertThrowsError(try store.load()); XCTAssertEqual(store.state, .persistenceFailure); XCTAssertEqual(c.writes, 0)
    }
    func testUnavailableKeychainDoesNotImportOrDiscardCredential() throws {
        let c = MemoryCredentials(), j = MemoryJournal(); c.data = try JSONEncoder().encode(fixture()); c.readError = CredentialFailure.keychain("read", errSecAuthFailed)
        let store = SessionPersistence(credentials: c, journal: j, legacy: { XCTFail("Denied is not missing"); return fixture("b") })
        XCTAssertThrowsError(try store.load()); XCTAssertEqual(c.deletes, 0); XCTAssertEqual(c.writes, 0)
    }
    func testFailedReplacementLeavesLastGoodCredentialAndJournal() throws {
        let c = MemoryCredentials(), j = MemoryJournal(); let store = SessionPersistence(credentials: c, journal: j, legacy: { nil })
        try store.save(fixture()); c.writeError = CredentialFailure.keychain("save", errSecAuthFailed)
        XCTAssertThrowsError(try store.save(fixture("b"))); XCTAssertEqual(store.state, .persistenceFailure)
        XCTAssertEqual(try store.load()?.userId, "a"); XCTAssertEqual(c.deletes, 0)
    }
    func testFailedJournalCommitDoesNotSilentlyRestoreFailedLogin() throws {
        let c = MemoryCredentials(), j = MemoryJournal(); let store = SessionPersistence(credentials: c, journal: j, legacy: { nil })
        try store.save(fixture()); j.failedState = .active
        XCTAssertThrowsError(try store.save(fixture("b")))
        XCTAssertEqual(j.record?.state, .pendingSave)
        XCTAssertThrowsError(try store.load())
        j.failedState = nil; try store.save(fixture("b")); XCTAssertEqual(try store.load()?.userId, "b")
    }
    func testLegacyMigratesOnlyOnce() throws {
        let c = MemoryCredentials(), j = MemoryJournal(); var imports = 0
        let store = SessionPersistence(credentials: c, journal: j, legacy: { imports += 1; return fixture() })
        XCTAssertEqual(try store.load()?.userId, "a"); XCTAssertEqual(store.state, .migrated)
        XCTAssertEqual(try store.load()?.userId, "a"); XCTAssertEqual(imports, 1); XCTAssertEqual(c.writes, 1)
    }
    func testFailedMigrationCanRetryWithoutFalseCompletion() throws {
        let c = MemoryCredentials(), j = MemoryJournal(); c.writeError = CredentialFailure.keychain("save", errSecAuthFailed)
        let store = SessionPersistence(credentials: c, journal: j, legacy: { fixture() })
        XCTAssertThrowsError(try store.load()); XCTAssertNil(j.record)
        c.writeError = nil; XCTAssertEqual(try store.load()?.userId, "a"); XCTAssertEqual(j.record?.state, .active)
    }
    func testInterruptedMigrationFinishesFromKeychainWithoutReimport() throws {
        let c = MemoryCredentials(), j = MemoryJournal(); j.failedState = .active; var imports = 0
        let store = SessionPersistence(credentials: c, journal: j, legacy: { imports += 1; return fixture() })
        XCTAssertThrowsError(try store.load()); XCTAssertNotNil(c.data); XCTAssertNil(j.record)
        j.failedState = nil; XCTAssertEqual(try store.load()?.userId, "a"); XCTAssertEqual(imports, 1); XCTAssertEqual(c.writes, 1)
    }
    func testSignedOutNeverRestoresRetainedLegacyAcrossInstances() throws {
        let c = MemoryCredentials(), j = MemoryJournal()
        let store = SessionPersistence(credentials: c, journal: j, legacy: { fixture() })
        _ = try store.load(); try store.signOut()
        for _ in 0..<3 {
            let reopened = SessionPersistence(credentials: c, journal: j, legacy: { XCTFail("Sign-out must be authoritative"); return fixture() })
            XCTAssertNil(try reopened.load()); XCTAssertEqual(reopened.state, .signedOut)
        }
    }
    func testDeleteFailureStillBlocksCredentialAndLegacyRestoration() throws {
        let c = MemoryCredentials(), j = MemoryJournal(); c.data = try JSONEncoder().encode(fixture()); c.deleteError = CredentialFailure.keychain("remove", errSecAuthFailed)
        let store = SessionPersistence(credentials: c, journal: j, legacy: { XCTFail("Unexpected import"); return fixture() })
        XCTAssertThrowsError(try store.signOut()); XCTAssertNotNil(c.data)
        XCTAssertNil(try store.load()); XCTAssertEqual(j.record?.state, .signedOut)
    }
    func testFailedSignOutMarkerIsReportedAndDoesNotDeleteGoodCredential() throws {
        let c = MemoryCredentials(), j = MemoryJournal(); c.data = try JSONEncoder().encode(fixture()); j.failedState = .signedOut
        let store = SessionPersistence(credentials: c, journal: j, legacy: { nil })
        XCTAssertThrowsError(try store.signOut()); XCTAssertEqual(store.state, .persistenceFailure); XCTAssertEqual(c.deletes, 0)
    }
    func testMissingMigratedItemDoesNotReimport() {
        let c = MemoryCredentials(), j = MemoryJournal(); j.record = SessionJournalRecord(.active)
        XCTAssertThrowsError(try SessionPersistence(credentials: c, journal: j, legacy: { XCTFail("Unexpected reimport"); return fixture() }).load())
    }
    func testExpiredMarkerBlocksBothStoresUntilExplicitLogin() throws {
        let c = MemoryCredentials(), j = MemoryJournal(); let store = SessionPersistence(credentials: c, journal: j, legacy: { fixture() })
        _ = try store.load(); try store.expire(); XCTAssertNil(try store.load()); XCTAssertEqual(store.state, .expired)
        try store.save(fixture("b")); XCTAssertEqual(try store.load()?.userId, "b")
    }
    func testUnreadableLegacyHasExplicitRecovery() {
        let store = SessionPersistence(credentials: MemoryCredentials(), journal: MemoryJournal(), legacy: { throw CredentialFailure.unreadableLegacy })
        XCTAssertThrowsError(try store.load()); XCTAssertEqual(store.state, .persistenceFailure)
    }
    func testFileJournalAndLegacySurviveSignOutWithoutPlaintextCopy() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: root) }
        let legacy = root.appendingPathComponent("session.json"), journalURL = root.appendingPathComponent("native/state.json")
        let bytes = try JSONEncoder().encode(fixture()); try bytes.write(to: legacy)
        let c = MemoryCredentials(); let store = SessionPersistence(credentials: c, journal: FileSessionJournal(url: journalURL), legacy: { try LegacySessionFile.read(legacy) })
        _ = try store.load(); try store.signOut()
        XCTAssertEqual(try Data(contentsOf: legacy), bytes)
        let journalText = try String(contentsOf: journalURL)
        XCTAssertFalse(journalText.contains("synthetic")); XCTAssertFalse(journalText.contains("userId"))
        XCTAssertNil(try SessionPersistence(credentials: c, journal: FileSessionJournal(url: journalURL), legacy: { try LegacySessionFile.read(legacy) }).load())
    }
    func testExplicitLoginCanRepairCorruptJournal() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("state.json"); try Data("broken".utf8).write(to: url)
        let store = SessionPersistence(credentials: MemoryCredentials(), journal: FileSessionJournal(url: url), legacy: { XCTFail("No legacy fallback"); return nil })
        XCTAssertThrowsError(try store.load()); try store.save(fixture("b")); XCTAssertEqual(try store.load()?.userId, "b")
    }

    func testCorruptOrUnknownJournalFailsClosed() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("state.json")
        for data in [Data("bad".utf8), Data("{\"version\":99,\"state\":\"active\"}".utf8)] {
            try data.write(to: url)
            XCTAssertThrowsError(try SessionPersistence(credentials: MemoryCredentials(), journal: FileSessionJournal(url: url), legacy: { XCTFail("Unexpected import"); return fixture() }).load())
        }
    }
}

/// Deliberately ignores cancel(). Completion is controlled by continuation,
/// so tests exercise the ownership boundary rather than cooperative cancellation.
private actor ControlledTransport: SessionTransport {
    enum FixtureFailure: Error { case missingTicket(Int) }
    struct Pending { let request: URLRequest; let continuation: CheckedContinuation<(Data, URLResponse), Error> }
    private var pending: [Int: Pending] = [:]
    private var history: [URLRequest] = []
    private var waiters: [(String, Bool, CheckedContinuation<Int, Never>)] = []
    private let hold: @Sendable (URLRequest) -> Bool
    init(hold: @escaping @Sendable (URLRequest) -> Bool = { _ in false }) { self.hold = hold }
    nonisolated func cancel() { }
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let index = history.count; history.append(request)
        if hold(request) {
            return try await withCheckedThrowingContinuation { continuation in
                pending[index] = Pending(request: request, continuation: continuation)
                let ready = waiters.filter { matches(request, $0.0, exactPath: $0.1) }
                waiters.removeAll { matches(request, $0.0, exactPath: $0.1) }
                ready.forEach { $0.2.resume(returning: index) }
            }
        }
        return try response(request: request, json: automatic(request))
    }
    private func matches(_ request: URLRequest, _ fragment: String, exactPath: Bool) -> Bool {
        exactPath ? request.url!.path.hasSuffix(fragment) : request.url!.absoluteString.contains(fragment)
    }
    func waitFor(_ fragment: String, exactPath: Bool = false) async -> Int {
        if let existing = pending.first(where: { matches($0.value.request, fragment, exactPath: exactPath) }) { return existing.key }
        return await withCheckedContinuation { waiters.append((fragment, exactPath, $0)) }
    }
    func finish(_ index: Int, json: [String: Any] = ["Items": [], "TotalRecordCount": 0], status: Int = 200) throws {
        guard let entry = pending.removeValue(forKey: index) else { throw FixtureFailure.missingTicket(index) }
        entry.continuation.resume(returning: try response(request: entry.request, json: json, status: status))
    }
    func fail(_ index: Int, error: Error) { pending.removeValue(forKey: index)!.continuation.resume(throwing: error) }
    func requestCount() -> Int { history.count }
    func paths() -> [String] { history.compactMap { $0.url?.path } }
    private func response(request: URLRequest, json: [String: Any], status: Int = 200) throws -> (Data, URLResponse) {
        (try JSONSerialization.data(withJSONObject: json), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
    private func automatic(_ request: URLRequest) -> [String: Any] {
        if request.url!.path.contains("AuthenticateByName") { return ["AccessToken": "synthetic-b", "User": ["Id": "b", "Name": "b"]] }
        if request.url!.path.contains("PlaybackInfo") { return ["PlaySessionId": "fixture-play", "MediaSources": [["Id": "source", "Container": "mkv", "SupportsDirectPlay": true, "MediaStreams": []]]] }
        return ["Items": [], "TotalRecordCount": 0]
    }
}

private final class TestRoots: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    func append(_ url: URL) { lock.lock(); urls.append(url); lock.unlock() }
    func clear() {
        lock.lock(); let owned = urls; urls = []; lock.unlock()
        owned.forEach { try? FileManager.default.removeItem(at: $0) }
    }
    deinit { clear() }
}

@MainActor
final class SessionIsolationTests: XCTestCase {
    private let roots = TestRoots()
    override func tearDown() { roots.clear(); super.tearDown() }
    private func setup(_ transport: ControlledTransport, initial: Session? = fixture()) throws -> (AppModel, JellyfinAPI, SessionPersistence, MemoryCredentials, MemoryJournal) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pakflix-auth-tests-" + UUID().uuidString); roots.append(root)
        let c = MemoryCredentials(), j = MemoryJournal(); let store = SessionPersistence(credentials: c, journal: j, legacy: { nil })
        if let initial { try store.save(initial) }
        let api = JellyfinAPI(session: initial, metadataRoot: root.appendingPathComponent("metadata"), subtitleRoot: root.appendingPathComponent("subtitles"), transportFactory: { transport })
        return (AppModel(api: api, persistence: store, startBackgroundTasks: false), api, store, c, j)
    }
    private func loginB(_ model: AppModel) async { await model.signIn(server: "https://b.pakflix-test.invalid", username: "b", password: "synthetic") }
    func testActualLoginPersistsBeforeActivatingAndRestores() async throws {
        let (model, api, store, _, _) = try setup(ControlledTransport(), initial: nil)
        await loginB(model); XCTAssertEqual(model.session?.userId, "b"); XCTAssertEqual(try store.load()?.userId, "b"); XCTAssertTrue(api.owns(api.context))
    }
    func testPersistenceFailureDoesNotPublishSuccessfulLogin() async throws {
        let (model, _, _, c, _) = try setup(ControlledTransport(), initial: nil); c.writeError = CredentialFailure.keychain("save", errSecAuthFailed)
        await loginB(model); XCTAssertNil(model.session); XCTAssertFalse(model.authLoading); XCTAssertNotNil(model.errorMessage)
    }
    func testLateLibraryResponseCannotReplaceNewUserLibraries() async throws {
        let transport = ControlledTransport { $0.url!.host!.hasPrefix("a.") && $0.url!.path.hasSuffix("/Views") }
        let (model, _, _, _, _) = try setup(transport)
        let work = Task { await model.loadLibraries() }; let ticket = await transport.waitFor("/Views")
        await loginB(model)
        try await transport.finish(ticket, json: ["Items": [["Id": "a-private", "Name": "Private", "CollectionType": "movies"]]])
        await work.value; XCTAssertEqual(model.session?.userId, "b"); XCTAssertFalse(model.libraries.contains { $0.id == "a-private" })
    }
    func testHomeResponseAfterSignOutDoesNotRepopulateRows() async throws {
        let transport = ControlledTransport { $0.url!.path.hasSuffix("/Resume") }
        let (model, _, _, _, _) = try setup(transport)
        let work = Task { await model.refreshHome() }; let ticket = await transport.waitFor("/Resume")
        model.signOut(); try await transport.finish(ticket, json: ["Items": [["Id": "private", "Type": "Movie"]], "TotalRecordCount": 1]); await work.value
        XCTAssertTrue(model.resume.isEmpty); XCTAssertEqual(model.homePhase, .idle); XCTAssertNil(model.session)
    }
    func testSameAccountReloginStillRejectsPreviousGeneration() async throws {
        let transport = ControlledTransport { $0.url!.path.hasSuffix("/Views") }
        let (_, api, _, _, _) = try setup(transport); let old = api.context!
        let work = Task { try await api.libraryViews() }; let ticket = await transport.waitFor("/Views")
        api.retire(); await api.finishRetirement(); api.activate(fixture())
        XCTAssertNotEqual(old.id, api.context!.id)
        try await transport.finish(ticket, json: ["Items": [["Id": "old", "CollectionType": "movies"]]])
        do { _ = try await work.value; XCTFail("Obsolete operation accepted") } catch { XCTAssertTrue(error is CancellationError) }
    }
    func testLateSearchResultDoesNotFillNewSessionCatalog() async throws {
        let transport = ControlledTransport { $0.url!.host!.hasPrefix("a.") && $0.url!.absoluteString.contains("SearchTerm") }
        let (model, _, _, _, _) = try setup(transport); model.searchTerm = "private"
        model.loadCatalog(.search, reset: true, pageSize: 12); let work = model.catalogTasks[.search]!
        let ticket = await transport.waitFor("SearchTerm"); await loginB(model)
        try await transport.finish(ticket, json: ["Items": [["Id": "private", "Type": "Movie"]], "TotalRecordCount": 1]); await work.value
        XCTAssertNil(model.catalogs[.search]); XCTAssertEqual(model.searchTerm, "")
    }
    func testCancelledDetailReturnsButCannotChangeNewSession() async throws {
        let transport = ControlledTransport { $0.url!.path.hasSuffix("/Items/private") }
        let (model, _, _, _, _) = try setup(transport)
        model.openDetails(MediaItem(["Id": "private", "Type": "Series"])); let work = model.detailTask!
        let ticket = await transport.waitFor("/Items/private"); await loginB(model)
        try await transport.finish(ticket, json: ["Id": "private", "Type": "Series", "Name": "Old private title"]); await work.value
        XCTAssertNil(model.selectedItem); XCTAssertTrue(model.seasons.isEmpty); XCTAssertTrue(model.specialFeatures.isEmpty); XCTAssertNil(model.errorMessage)
    }
    func testLateSeasonAndExtrasCannotChangeNewSession() async throws {
        let transport = ControlledTransport { $0.url!.host!.hasPrefix("a.") && ($0.url!.path.contains("/Episodes") || $0.url!.path.hasSuffix("/SpecialFeatures") || $0.url!.path.hasSuffix("/Items/season")) }
        let (model, _, _, _, _) = try setup(transport)
        let work = Task { await model.showEpisodes(MediaItem(["Id": "season", "Type": "Season", "SeriesId": "series"])) }
        let ep = await transport.waitFor("/Episodes"), season = await transport.waitFor("/Items/season", exactPath: true), extra = await transport.waitFor("/SpecialFeatures")
        await loginB(model)
        try await transport.finish(ep, json: ["Items": [["Id": "private", "Type": "Episode"]]])
        try await transport.finish(season, json: ["Id": "season", "Type": "Season"])
        try await transport.finish(extra, json: ["Items": [["Id": "extra", "Type": "Video"]]])
        await work.value; XCTAssertTrue(model.episodes.isEmpty); XCTAssertNil(model.selectedSeasonDetails); XCTAssertTrue(model.specialFeatures.isEmpty)
    }
    func testExtrasLateResponseCannotReplaceCurrentSeason() async throws {
        let transport = ControlledTransport { $0.url!.path.hasSuffix("/SpecialFeatures") }
        let (model, api, _, _, _) = try setup(transport)
        let seasonA = MediaItem(["Id": "season-a", "Type": "Season", "SeriesId": "series"])
        let seasonB = MediaItem(["Id": "season-b", "Type": "Season", "SeriesId": "series"])
        let first = Task { await model.showEpisodes(seasonA) }
        let a = await transport.waitFor("/season-a/SpecialFeatures")
        let second = Task { await model.showEpisodes(seasonB) }
        let b = await transport.waitFor("/season-b/SpecialFeatures")
        try await transport.finish(b, json: ["Items": [["Id": "clip-b", "Type": "Video", "ExtraType": "Clip"]]])
        await second.value
        try await transport.finish(a, json: ["Items": [["Id": "clip-a", "Type": "Video", "ExtraType": "Clip"]]])
        await first.value
        XCTAssertEqual(model.selectedSeasonID, "season-b")
        XCTAssertEqual(model.specialFeatures.map(\.id), ["clip-b"])
        XCTAssertNil(api.cachedPage("detail-extras|season-a"))
    }

    func testExtrasPlaybackBackRestoresOriginGridAndSelectedSeason() async throws {
        let (model, api, _, _, _) = try setup(ControlledTransport())
        let series = MediaItem(["Id": "series", "Name": "Lost", "Type": "Series"])
        let season1 = MediaItem(["Id": "season-1", "Name": "Season 1", "Type": "Season"])
        let season2 = MediaItem(["Id": "season-2", "Name": "Season 2", "Type": "Season"])
        let clip = MediaItem(["Id": "clip", "Name": "Bonus", "Type": "Video", "ExtraType": "Clip"])
        api.cacheSnapshot([season1, season2], key: "detail-seasons|series")
        api.cacheSnapshot([clip], key: "detail-extras|season-2")
        model.screen = .details
        model.selectedItem = series
        model.selectedSeasonID = season2.id
        let origin = ExtraOrigin(ownerID: season2.id, label: "Lost · Season 2")
        let grid = ExtrasGrid(origin: origin, category: .clips, items: [clip])
        model.focusBookmarks[model.bookmarkKey] = grid.key + "|see-all"
        model.openExtrasGrid(grid)
        model.focusBookmarks[grid.key] = grid.key + "|clip"
        model.playExtra(clip)
        XCTAssertEqual(model.screen, .player)
        XCTAssertEqual(model.requestedItem?.id, clip.id)
        XCTAssertEqual(model.selectedItem?.id, series.id)
        model.back()
        XCTAssertEqual(model.screen, .extrasGrid(grid))
        XCTAssertEqual(model.focusBookmarks[model.bookmarkKey], grid.key + "|clip")
        model.back()
        XCTAssertEqual(model.selectedItem?.id, series.id)
        XCTAssertEqual(model.selectedSeasonID, season2.id)
        XCTAssertEqual(model.specialFeatures.map(\.id), ["clip"])
        XCTAssertEqual(model.focusBookmarks[model.bookmarkKey], grid.key + "|see-all")
        await model.detailTask?.value
    }

    func testLateFavoriteAndWatchedFailuresCannotRollbackNewUser() async throws {
        let transport = ControlledTransport { $0.url!.path.contains("FavoriteItems") || $0.url!.path.contains("PlayedItems") }
        let (model, _, _, _, _) = try setup(transport); let item = MediaItem(["Id": "shared", "Type": "Movie"])
        model.toggleFavorite(item); model.togglePlayed(item); let work = Array(model.mutationTasks.values)
        let favorite = await transport.waitFor("FavoriteItems"), played = await transport.waitFor("PlayedItems")
        await loginB(model)
        try await transport.finish(favorite, status: 500); try await transport.finish(played, status: 500)
        for task in work { await task.value }
        XCTAssertTrue(model.favorites.isEmpty); XCTAssertTrue(model.played.isEmpty); XCTAssertNil(model.errorMessage)
    }
    func testStaleProfileAndArtworkCannotRecreateClearedCache() async throws {
        let transport = ControlledTransport { $0.url!.path.contains("/Images/") }
        let (_, api, _, _, _) = try setup(transport); let owner = api.context!
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString); roots.append(root)
        let cache = ArtworkCache(root: root)
        let request = api.artworkRequest(item: nil, type: "Primary", width: 128, userID: "a")!
        let work = Task { try await cache.data(for: request, namespace: owner.namespace, context: owner) }
        let ticket = await transport.waitFor("/Images/"); api.retire(); await cache.clear(namespace: owner.namespace)
        try await transport.finish(ticket)
        do { _ = try await work.value; XCTFail("Old profile accepted") } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }
    func testLateSubtitleCannotWriteAfterRetirement() async throws {
        let transport = ControlledTransport { $0.url!.path.hasSuffix("subtitle.srt") }
        let (_, api, _, _, _) = try setup(transport); let folder = api.context!.subtitleFolder
        let stream = MediaStream(["Index": 2, "Type": "Subtitle", "Codec": "srt", "DeliveryUrl": "/subtitle.srt"])
        let work = Task { try await api.downloadSubtitle(stream, cacheKey: "fixture") }; let ticket = await transport.waitFor("subtitle.srt")
        api.retire(); try await transport.finish(ticket)
        do { _ = try await work.value; XCTFail("Old subtitle accepted") } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }
    func testPendingPlaybackMetadataAndProbeCannotRestartAfterSignOut() async throws {
        let transport = ControlledTransport { $0.url!.path.hasSuffix("/Items/movie") || $0.url!.path.hasSuffix("/stream") }
        let (model, _, _, _, _) = try setup(transport)
        model.play(MediaItem(["Id": "movie", "Type": "Movie"]))
        let detail = await transport.waitFor("/Items/movie"), stream = await transport.waitFor("/stream")
        let play = model.playbackTask!, presentation = model.presentationTask!
        model.signOut(); try await transport.finish(detail, json: ["Id": "movie", "Type": "Movie", "Name": "Old metadata"]); try await transport.finish(stream)
        await play.value; await presentation.value
        XCTAssertNil(model.currentChoice); XCTAssertNil(model.requestedItem); XCTAssertFalse(model.playbackLoading); XCTAssertEqual(model.presentationStatus, ""); XCTAssertFalse(model.player.power.isHoldingAssertion)
    }
    func testPendingAuthenticationCannotPersistAfterSignOut() async throws {
        let transport = ControlledTransport { $0.url!.path.contains("AuthenticateByName") }
        let (model, _, store, c, _) = try setup(transport, initial: nil)
        let work = Task { await loginB(model) }; let ticket = await transport.waitFor("AuthenticateByName")
        model.signOut(); try await transport.finish(ticket, json: ["AccessToken": "synthetic-b", "User": ["Id": "b", "Name": "b"]]); await work.value
        XCTAssertNil(model.session); XCTAssertEqual(c.writes, 0); XCTAssertNil(try store.load())
    }
    func testNetworkOutagePreservesValidCredential() async throws {
        let transport = ControlledTransport { $0.url!.path.hasSuffix("/Views") }
        let (model, _, store, _, _) = try setup(transport); let work = Task { await model.loadLibraries() }; let ticket = await transport.waitFor("/Views")
        await transport.fail(ticket, error: URLError(.secureConnectionFailed)); await work.value
        XCTAssertEqual(model.session?.userId, "a"); XCTAssertEqual(try store.load()?.userId, "a")
        if case .failed = model.librariesPhase { } else { XCTFail("Expected recoverable network error") }
    }
    func testRejectedTokenStopsSessionAndPreventsLegacyRecovery() async throws {
        let transport = ControlledTransport { $0.url!.path.hasSuffix("/Views") }
        let (model, api, store, c, j) = try setup(transport); let work = Task { await model.loadLibraries() }; let ticket = await transport.waitFor("/Views")
        try await transport.finish(ticket, status: 401); await work.value
        XCTAssertNil(model.session); XCTAssertNil(api.context); XCTAssertNil(try store.load()); XCTAssertEqual(j.record?.state, .expired); XCTAssertNotNil(c.data)
        XCTAssertTrue(model.authenticationNotice.contains("expired")); XCTAssertEqual(model.librariesPhase, .idle)
    }
    func testRapidSignOutClearsAllUserOverlaysAndStopsPlaybackPower() async throws {
        let transport = ControlledTransport(); let (model, api, store, _, _) = try setup(transport)
        model.favorites = ["private": true]; model.played = ["private": true]; model.searchTerm = "private"; model.seasons = [MediaItem(["Id": "s", "Type": "Season"])]
        model.screen = .player; model.currentChoice = PlaybackChoice(item: MediaItem(["Id": "movie", "Type": "Movie"]), source: MediaSource(["Id": "source"]), url: URL(string: "https://a.pakflix-test.invalid/media")!, method: "Direct Play", audioIndex: nil, playSessionID: "old")
        model.player.power.update(playing: true)
        XCTAssertTrue(model.player.power.isHoldingAssertion)
        model.player.videoCodec = "old-private-codec"; model.player.audioTracks = [["title": "old-private-track"]]
        for _ in 0..<4 { model.signOut() }
        await api.finishRetirement()
        XCTAssertNil(model.session); XCTAssertNil(model.currentChoice); XCTAssertFalse(model.player.power.isHoldingAssertion); XCTAssertTrue(model.favorites.isEmpty); XCTAssertTrue(model.played.isEmpty); XCTAssertTrue(model.seasons.isEmpty); XCTAssertEqual(model.searchTerm, ""); XCTAssertNil(try store.load())
        model.player.refresh()
        XCTAssertTrue(model.player.audioTracks.isEmpty); XCTAssertEqual(model.player.videoCodec, ""); XCTAssertFalse(model.player.power.isHoldingAssertion)
        let paths = await transport.paths(); XCTAssertFalse(paths.contains { $0.contains("Sessions/Playing") })
    }
    func testDisconnectedDetailsPreservesAuthenticationAndReportsRecoverableFailure() async throws {
        let transport = ControlledTransport { $0.url!.path.hasSuffix("/Items/movie") }
        let (model, _, store, _, _) = try setup(transport)
        model.openDetails(MediaItem(["Id": "movie", "Type": "Movie"])); let work = model.detailTask!
        let ticket = await transport.waitFor("/Items/movie")
        await transport.fail(ticket, error: URLError(.networkConnectionLost)); await work.value
        XCTAssertEqual(model.session?.userId, "a"); XCTAssertEqual(try store.load()?.userId, "a")
        if case .failed = model.detailPhase { } else { XCTFail("Expected recoverable failure") }
    }
    func testFailedIdentityReplacementKeepsCurrentUserAndGoodCredential() async throws {
        let (model, api, store, c, _) = try setup(ControlledTransport()); let original = api.context!.id
        model.favorites = ["private": true]; c.writeError = CredentialFailure.keychain("save", errSecAuthFailed)
        await loginB(model)
        XCTAssertEqual(model.session?.userId, "a"); XCTAssertEqual(api.context?.id, original)
        XCTAssertEqual(try store.load()?.userId, "a"); XCTAssertEqual(model.favorites["private"], true); XCTAssertNotNil(model.errorMessage)
    }
    func testLateUnauthorizedResponseDoesNotExpireNewLogin() async throws {
        let transport = ControlledTransport { $0.url!.host!.hasPrefix("a.") && $0.url!.path.hasSuffix("/Views") }
        let (model, _, store, _, _) = try setup(transport)
        let work = Task { await model.loadLibraries() }; let ticket = await transport.waitFor("/Views")
        await loginB(model); try await transport.finish(ticket, status: 401); await work.value
        XCTAssertEqual(model.session?.userId, "b"); XCTAssertEqual(try store.load()?.userId, "b"); XCTAssertEqual(model.authenticationNotice, "")
    }
    func testSameAccountLogoutLoginRejectsCancelledCatalog() async throws {
        let transport = ControlledTransport { $0.url!.absoluteString.contains("SearchTerm") }
        let (model, api, _, _, _) = try setup(transport, initial: fixture("b")); let original = api.context!.id
        model.searchTerm = "private"; model.loadCatalog(.search, reset: true, pageSize: 12)
        let work = model.catalogTasks[.search]!, ticket = await transport.waitFor("SearchTerm")
        model.signOut(); await loginB(model)
        XCTAssertNotEqual(original, api.context!.id)
        try await transport.finish(ticket, json: ["Items": [["Id": "private", "Type": "Movie"]], "TotalRecordCount": 1]); await work.value
        XCTAssertNil(model.catalogs[.search]); XCTAssertEqual(model.session?.userId, "b")
    }
    func testReportCannotUseNextLoginForRetiredPlaybackOwner() async throws {
        let transport = ControlledTransport(); let (_, api, _, _, _) = try setup(transport); let owner = api.context!
        let choice = PlaybackChoice(item: MediaItem(["Id": "movie", "Type": "Movie"]), source: MediaSource(["Id": "source"]), url: URL(string: "https://a.pakflix-test.invalid/media")!, method: "Direct Play", audioIndex: nil, playSessionID: "old")
        api.retire(); await api.finishRetirement(); api.activate(fixture("b"))
        _ = await api.report("stop", choice: choice, ticks: 1, owner: owner)
        let paths = await transport.paths(); XCTAssertTrue(paths.isEmpty)
    }
    func testQueuedReadWithRetiredOwnerCannotStartUsingNewToken() async throws {
        let transport = ControlledTransport(); let (_, api, _, _, _) = try setup(transport); let old = api.context!
        api.retire(); await api.finishRetirement(); api.activate(fixture("b"))
        do { _ = try await api.details("private", owner: old); XCTFail("Retired read accepted") } catch { }
        do { _ = try await api.resumePage(start: 0, limit: 25, owner: old); XCTFail("Retired child accepted") } catch { }
        let paths = await transport.paths(); XCTAssertTrue(paths.isEmpty)
    }
    func testFailedSignOutJournalIsNotReportedAsSuccessInUI() throws {
        let (model, _, _, c, j) = try setup(ControlledTransport()); j.failedState = .signedOut
        model.signOut(); XCTAssertNil(model.session); XCTAssertNotNil(model.errorMessage); XCTAssertEqual(model.sessionRecovery, .signOut)
        XCTAssertEqual(c.deletes, 0)
    }

    func testFailedDeleteKeepsUIUnauthenticatedAndOffersRetry() throws {
        let (model, _, store, c, _) = try setup(ControlledTransport()); c.deleteError = CredentialFailure.keychain("remove", errSecAuthFailed)
        model.signOut(); XCTAssertNil(model.session); XCTAssertEqual(model.sessionRecovery, .signOut); XCTAssertNil(try store.load())
        c.deleteError = nil; model.retrySessionRecovery(); XCTAssertNil(model.sessionRecovery)
    }
}
