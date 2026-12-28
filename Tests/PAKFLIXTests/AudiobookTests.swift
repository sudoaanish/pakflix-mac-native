import XCTest
@testable import PAKFLIX

final class AudiobookTests: XCTestCase {
    func testEmbeddedChaptersAreSortedDeduplicatedAndNamed() {
        let chapters = AudiobookChapters.embedded([
            ["time": 15.25, "title": "Second"],
            ["time": -1, "title": "Invalid"],
            ["time": 0, "title": ""],
            ["time": 15.25, "title": "Duplicate"],
            ["time": Double.infinity]
        ])
        XCTAssertEqual(chapters.map(\.start), [0, 15.25])
        XCTAssertEqual(chapters.map(\.name), ["Chapter 3", "Second"])
    }

    func testEditionNamesOnlyReplaceGenericLabelsWhenOffsetsMatch() throws {
        let chapters = AudiobookChapters.embedded([
            ["time": 0, "title": "Chapter 001 - 00:01:03"],
            ["time": 63, "title": "Original title"]
        ])
        XCTAssertEqual(chapters.first?.name, "Chapter 1")
        let matched = Data(#"{"title":"Recording","chapters":[{"title":"Opening","startOffsetMs":0},{"title":"Provider title","startOffsetMs":63000}]}"#.utf8)
        let edition = try JSONDecoder().decode(AudiobookMetadata.self, from: matched)
        let restored = try JSONDecoder().decode(AudiobookMetadata.self, from: JSONEncoder().encode(edition))
        XCTAssertEqual(AudiobookChapters.named(chapters, using: restored).map(\.name), ["Opening", "Original title"])
        let different = AudiobookChapters.embedded([["time": 0], ["time": 72]])
        XCTAssertEqual(AudiobookChapters.named(different, using: restored), different)
    }

    func testResumeCheckpointPreservesDeliberateRewindOnlyWhenServerAgrees() throws {
        let rewind = AudiobookCheckpoint(position: 40, serverTicks: 750_000_000, reportedTicks: 400_000_000)
        XCTAssertTrue(rewind.agrees(with: 750_000_000))
        XCTAssertTrue(rewind.agrees(with: 400_000_000))
        XCTAssertFalse(rewind.agrees(with: 1_200_000_000))
        let legacy = Data(#"{"position":40,"serverTicks":750000000}"#.utf8)
        XCTAssertTrue(try JSONDecoder().decode(AudiobookCheckpoint.self, from: legacy).agrees(with: 750_000_000))
    }

    func testEditionCoverAllowsOnlyTheKnownHTTPSImageHost() {
        let approved = URL(string: "https://m.media-amazon.com/images/I/cover.jpg")
        XCTAssertEqual(AudiobookMetadata.approvedCover(approved), approved)
        XCTAssertNil(AudiobookMetadata.approvedCover(URL(string: "https://m.media-amazon.com.invalid/images/I/cover.jpg")))
        XCTAssertNil(AudiobookMetadata.approvedCover(URL(string: "https://m.media-amazon.com/images/I/cover.jpg?secret=1")))
    }

    func testBooksWithoutGroupingMetadataRemainReachable() {
        let book = MediaItem(["Id": "book", "Type": "AudioBook", "Artists": ["Author"], "ParentId": "folder"])
        let untagged = MediaItem(["Id": "other", "Type": "AudioBook"])
        let groups = AudiobookGrouping.sections([book, untagged], by: .folder,
                                               folders: ["folder": "Shelf"], collections: [:])
        XCTAssertEqual(groups.map(\.name), ["Shelf", "Ungrouped"])
        XCTAssertEqual(groups.flatMap(\.items).map(\.id), ["book", "other"])
    }

    func testAudiobookMetadataSurvivesTheCatalogCache() {
        let item = MediaItem(["Id": "book", "Type": "AudioBook", "Name": "Book", "Artists": ["Credit"],
                              "UserData": ["PlaybackPositionTicks": 77_000_000]])
        let cached = MediaItem(item.cacheJSON)
        XCTAssertEqual(uniqueItems([cached, cached], includeAudiobooks: true).map(\.id), ["book"])
        XCTAssertTrue(cached.isPlayable)
        XCTAssertEqual(cached.artists, ["Credit"])
        XCTAssertEqual(cached.resumeTicks, 77_000_000)
        XCTAssertFalse(VideoContentPolicy.permits(cached))
    }
}

@MainActor
final class AudiobookPlaybackSmokeTests: XCTestCase {
    func testChapteredAudioStartsWithoutVideoOnTheGateway() async throws {
        try await verifyChapteredAudio(preferNative: false)
    }

    func testAVPlayerStartsAtResumeAndReadsChaptersOnTheGateway() async throws {
        try await verifyChapteredAudio(preferNative: true)
    }

    func testAVPlayerMeasuresStereoAndPreservesPlaybackWithEffects() async throws {
        guard let address = ProcessInfo.processInfo.environment["PAKFLIX_AUDIO_EFFECTS_FIXTURE_URL"],
              let url = URL(string: address),
              var origin = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw XCTSkip("Set PAKFLIX_AUDIO_EFFECTS_FIXTURE_URL to the synthetic stereo M4B.")
        }
        origin.path = ""
        let api = JellyfinAPI(session: Session(serverUrl: try XCTUnwrap(origin.string), serverName: "Fixture",
            userId: "audio-effects", userName: "Fixture", accessToken: "fixture-only", deviceId: "fixture"))
        let owner = try XCTUnwrap(api.context)
        let player = PlayerHost()
        defer { player.stop(); api.retire() }
        let item = MediaItem(["Id": "book", "Name": "Stereo test", "Type": "AudioBook"])
        let source = MediaSource(["Id": "source", "Container": "m4b", "MediaStreams": [["Type": "Audio", "Codec": "aac"]]])
        let choice = PlaybackChoice(item: item, source: source, url: url, method: "Direct Play", audioIndex: nil, playSessionID: nil)
        player.configureAudiobookEffects(lighting: true, leveling: false)
        let start = Date()
        try await player.load(choice, owner: owner, start: 1)
        let deadline = Date().addingTimeInterval(12)
        while (player.audiobookAudioLevels?.left ?? 0) < 0.015, player.error.isEmpty, Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        let levels = try XCTUnwrap(player.audiobookAudioLevels, player.error)
        print("Stereo audiobook levels available after \(Date().timeIntervalSince(start)) seconds")
        XCTAssertGreaterThan(levels.left, levels.right * 2)
        XCTAssertTrue(player.usesNativeAudiobook)
        player.configureAudiobookEffects(lighting: true, leveling: true)
        player.setSpeed(1.5)
        player.seek(6)
        try await Task.sleep(for: .milliseconds(650))
        XCTAssertTrue(player.isPlaying)
        XCTAssertGreaterThanOrEqual(player.position, 6)
        player.toggle()
        try await Task.sleep(for: .milliseconds(250))
        let paused = player.audiobookAudioLevels
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(player.audiobookAudioLevels, paused)
    }

    private func verifyChapteredAudio(preferNative: Bool) async throws {
        guard let address = ProcessInfo.processInfo.environment["PAKFLIX_AUDIOBOOK_FIXTURE_URL"],
              let url = URL(string: address),
              var origin = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw XCTSkip("Set PAKFLIX_AUDIOBOOK_FIXTURE_URL to a loopback server serving the generated M4B fixture.")
        }
        origin.path = ""
        let session = Session(serverUrl: try XCTUnwrap(origin.string), serverName: "Fixture", userId: "fixture",
                              userName: "Fixture", accessToken: "fixture-only", deviceId: "fixture")
        let api = JellyfinAPI(session: session)
        let owner = try XCTUnwrap(api.context)
        let player = PlayerHost()
        defer { player.stop(); api.retire() }
        let item = MediaItem(["Id": "book", "Name": "Fixture", "Type": "AudioBook"])
        let source = MediaSource(["Id": "source", "Container": "m4b", "MediaStreams": [["Type": "Audio", "Codec": "aac"]]])
        let choice = PlaybackChoice(item: item, source: source, url: url, method: "Direct Play",
                                    audioIndex: nil, playSessionID: nil)
        try await player.load(choice, owner: owner, start: 1, preferNativeAudiobook: preferNative)
        let deadline = Date().addingTimeInterval(8)
        while (!player.audioStarted || player.embeddedChapters.isEmpty || player.position < 0.98)
                && player.error.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(player.audioStarted, player.error)
        XCTAssertEqual(player.usesNativeAudiobook, preferNative)
        XCTAssertGreaterThanOrEqual(player.position, 0.98)
        XCTAssertFalse(player.firstFrame)
        XCTAssertEqual(player.embeddedChapters.map(\.name), ["Opening", "Second chapter"])
        XCTAssertFalse(player.power.isHoldingAssertion)
        if preferNative {
            player.toggle()
            player.setSpeed(1.5)
            player.seek(4)
            try await Task.sleep(for: .milliseconds(250))
            XCTAssertTrue(player.isPaused)
            XCTAssertEqual(player.position, 4, accuracy: 0.1)
            XCTAssertEqual(player.speed, 1.5)
            player.toggle()
        } else { player.seek(4) }
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertGreaterThanOrEqual(player.position, 3.99)
    }
}

#if PAKFLIX_LOCAL_COVER_OVERRIDE
@MainActor
final class AudiobookLocalCoverTests: XCTestCase {
    func testImportedCoverPersistsIsolatedByAccountAndCanBeReset() throws {
        let id = UUID().uuidString
        let first = Session(serverUrl: "http://127.0.0.1:18765", serverName: "Fixture",
                            userId: id, userName: "Fixture", accessToken: "fixture-only", deviceId: "fixture")
        let second = Session(serverUrl: first.serverUrl, serverName: first.serverName,
                             userId: UUID().uuidString, userName: first.userName,
                             accessToken: first.accessToken, deviceId: first.deviceId)
        let book = MediaItem(["Id": id, "Type": "AudioBook", "Name": "Fixture Book"])
        let api = JellyfinAPI(session: first)
        let model = AppModel(api: api, startBackgroundTasks: false)
        let logo = try XCTUnwrap(ResourceBundle.current.url(forResource: "app_logo", withExtension: "png"))
        defer { try? model.resetAudiobookCover(book); api.retire() }

        XCTAssertNil(model.audiobookLocalCoverURL(book))
        try model.importAudiobookCover(logo, item: book)
        let stored = try XCTUnwrap(model.audiobookLocalCoverURL(book))
        XCTAssertTrue(FileManager.default.fileExists(atPath: stored.path))

        let reopened = AppModel(api: JellyfinAPI(session: first), startBackgroundTasks: false)
        XCTAssertEqual(reopened.audiobookLocalCoverURL(book), stored)
        let unrelated = AppModel(api: JellyfinAPI(session: second), startBackgroundTasks: false)
        XCTAssertNil(unrelated.audiobookLocalCoverURL(book))

        try model.resetAudiobookCover(book)
        XCTAssertNil(reopened.audiobookLocalCoverURL(book))
    }
}
#endif
