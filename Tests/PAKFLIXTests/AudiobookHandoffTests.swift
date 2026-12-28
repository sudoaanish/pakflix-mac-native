import Foundation
import XCTest
@testable import PAKFLIX

private actor HandoffServer: SessionTransport {
    private var position: Int64 = 0
    private var finished = false
    private var disconnected = false
    private let duration: Int64 = 36_000_000_000

    func setDisconnected(_ value: Bool) { disconnected = value }
    nonisolated func cancel() {}

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        guard !disconnected else { throw URLError(.notConnectedToInternet) }
        let payload: [String: Any]
        if url.path.hasPrefix("/Sessions/Playing") {
            let body = try JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any]
            position = try XCTUnwrap((body?["PositionTicks"] as? NSNumber)?.int64Value)
            finished = url.path.hasSuffix("/Stopped") && position == duration
            if finished { position = 0 }
            payload = [:]
        } else {
            payload = ["Id": "book", "Name": "Fixture", "Type": "AudioBook", "RunTimeTicks": duration,
                       "UserData": ["PlaybackPositionTicks": position, "Played": finished]]
        }
        return (try JSONSerialization.data(withJSONObject: payload), try XCTUnwrap(
            HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
    }
}

@MainActor
final class AudiobookHandoffTests: XCTestCase {
    func testPlaybackReportsRoundTripBetweenClientsAndKeepIntentionalRewind() async throws {
        let server = HandoffServer()
        let user = UUID().uuidString
        func client(_ device: String) -> JellyfinAPI {
            JellyfinAPI(session: Session(serverUrl: "http://127.0.0.1:18765", serverName: "Fixture",
                userId: user, userName: "Fixture", accessToken: "fixture", deviceId: device),
                transportFactory: { server })
        }
        let mac = client("mac")
        let other = client("phone")
        defer { mac.retire(); other.retire() }
        let book = try await mac.details("book")
        let source = MediaSource(["Id": "source", "Container": "m4b"])
        let choice = PlaybackChoice(item: book, source: source, url: try XCTUnwrap(URL(string: "http://127.0.0.1/fixture")),
                                    method: "Direct Play", audioIndex: nil, playSessionID: "fixture")
        let save = await mac.report("progress", choice: choice, ticks: 1_000_000_000, paused: true, owner: mac.context)
        XCTAssertNil(save)
        let handoff = try await other.details("book")
        XCTAssertEqual(handoff.resumeTicks, 1_000_000_000)

        let rewind = await other.report("stop", choice: choice, ticks: 100_000_000, owner: other.context)
        XCTAssertNil(rewind)
        await server.setDisconnected(true)
        let offline = await mac.report("progress", choice: choice, ticks: 1_500_000_000, owner: mac.context)
        XCTAssertNotNil(offline)
        await server.setDisconnected(false)
        let relaunched = client("mac-relaunched")
        defer { relaunched.retire() }
        let rewound = try await relaunched.details("book")
        XCTAssertEqual(rewound.resumeTicks, 100_000_000)

        let reset = await relaunched.report("start", choice: choice, ticks: 0, owner: relaunched.context)
        XCTAssertNil(reset)
        let restarted = try await other.details("book")
        XCTAssertEqual(restarted.resumeTicks, 0)

        let stop = await other.report("stop", choice: choice, ticks: book.runtimeTicks, owner: other.context)
        XCTAssertNil(stop)
        let completed = try await relaunched.details("book")
        XCTAssertTrue(completed.isPlayed)
        XCTAssertEqual(completed.resumeTicks, 0)
    }
}
