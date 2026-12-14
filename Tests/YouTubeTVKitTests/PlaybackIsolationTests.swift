import Foundation
import XCTest
@testable import YouTubeTVKit

private final class TestFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    var value: Bool { lock.withLock { stored } }
    func set() { lock.withLock { stored = true } }
}

final class PlaybackIsolationTests: XCTestCase {
    private func player(videoID: String, event: String, ciphered: Bool = false) -> [String: Any] {
        var streaming: [String: Any] = [
            "expiresInSeconds": "21540",
            "hlsManifestUrl": World.manifestURL,
        ]
        if ciphered {
            streaming = ["adaptiveFormats": [["itag": 137, "signatureCipher": "cipher"]]]
        }
        return [
            "playabilityStatus": ["status": "OK"],
            "videoDetails": ["videoId": videoID, "lengthSeconds": "200"],
            "streamingData": streaming,
            "playbackTracking": ["videostatsWatchtimeUrl": [
                "baseUrl": "https://s.youtube.com/api/stats/watchtime?ei=\(event)&vm=Monitor&of=Origin",
            ]],
        ]
    }

    private func stubTVApp(in world: World) {
        world.transport.stub("GET", path: "/tv") { _ in
            Data(#"<html><script src="/s/player/abc12345/tv-player-ias.vflset/tv-player-ias.js"></script></html>"#.utf8)
        }
        world.transport.stub("GET", path: "tv-player-ias.vflset/tv-player-ias.js") { _ in
            Data("signatureTimestamp:20788".utf8)
        }
    }

    func testOldAccountPlaybackCannotOverwriteOrClearTheNextAccountsResult() async throws {
        let world = World()
        world.seed(accountID: "page:jane", name: "Jane", accessToken: "Jane-Access")
        world.seed(accountID: "page:john", name: "John", accessToken: "John-Access", active: false)
        stubTVApp(in: world)
        let server = try RustHTTPServer(
            answers: [200, 200],
            bodies: [player(videoID: "v1", event: "Jane"), player(videoID: "v1", event: "John")]
        )
        defer { withExtendedLifetime(server) {} }
        let client = world.coreClient(server)
        let jane = YouTubeTVAccount(id: "page:jane", name: "Jane")
        let john = YouTubeTVAccount(id: "page:john", name: "John")
        try await client.selectAccount(jane)

        let oldStarted = DispatchSemaphore(value: 0)
        let releaseOld = DispatchSemaphore(value: 0)
        var mediaChecks = 0
        world.transport.rawRoute({ $0.httpMethod == "GET" && $0.url?.path.hasSuffix("/hls.m3u8") == true }) { _ in
            mediaChecks += 1
            if mediaChecks == 1 {
                oldStarted.signal()
                _ = releaseOld.wait(timeout: .now() + 5)
            }
            return HTTPResponse(statusCode: 206, body: Data(repeating: 0, count: 1024))
        }

        let oldTask = Task { try await client.playback(videoID: "v1") }
        XCTAssertEqual(oldStarted.wait(timeout: .now() + 5), .success)
        try await client.selectAccount(john)
        let newTask = Task { try await client.playback(videoID: "v1") }
        releaseOld.signal()

        let current = try await newTask.value
        XCTAssertEqual(current.authorizedAccountID, "page:john")
        await assertFails(with: .notSignedIn) { _ = try await oldTask.value }

        // A third call uses the new account's cache and needs no third server answer.
        let cached = try await client.playback(videoID: "v1")
        XCTAssertEqual(cached.authorizedAccountID, "page:john")
        XCTAssertEqual(server.authorizations, ["Bearer Jane-Access", "Bearer John-Access"])
    }

    func testAnonymousFallbackIsNotRememberedAsAccountTracking() async throws {
        let world = World()
        world.seed()
        let jane = YouTubeTVAccount(id: "page:jane", name: "Jane")
        stubTVApp(in: world)
        let visitor = ["responseContext": ["visitorData": "anonymous-visitor"]]
        let server = try RustHTTPServer(
            answers: [200, 200, 200],
            bodies: [
                player(videoID: "v1", event: "Anonymous", ciphered: true),
                visitor,
                player(videoID: "v1", event: "Anonymous"),
            ]
        )
        defer { withExtendedLifetime(server) {} }
        let client = world.coreClient(server)
        try await client.selectAccount(jane)

        let playback = try await client.playback(videoID: "v1")
        XCTAssertNil(playback.authorizedAccountID)
        XCTAssertNil(playback.watchTracking)

        world.transport.stub(path: "youtubei/v1/player") { _ in
            jsonData([
                "playabilityStatus": ["status": "OK"],
                "playbackTracking": ["videostatsWatchtimeUrl": [
                    "baseUrl": "https://s.youtube.com/api/stats/watchtime?ei=Account&vm=Monitor&of=Origin",
                ]],
            ])
        }
        let tracking = try await client.watchTracking(videoID: "v1", accountID: "page:jane")

        XCTAssertEqual(tracking?.eventID, "Account")
        XCTAssertEqual(tracking?.accountTurn, 1)
        XCTAssertEqual(world.transport.requests(path: "youtubei/v1/player").count, 1)
    }

    func testSwitchingAccountsDuringSolverCannotPublishTrackingForTheNextAccount() async throws {
        let world = World()
        world.seed(accountID: "page:jane", name: "Jane", accessToken: "Jane-Access")
        world.seed(accountID: "page:john", name: "John", accessToken: "John-Access", active: false)
        let jane = YouTubeTVAccount(id: "page:jane", name: "Jane")
        let john = YouTubeTVAccount(id: "page:john", name: "John")
        stubTVApp(in: world)
        var solverPlayer = try JSONSerialization.jsonObject(with: fixture("player_ok")) as! [String: Any]
        solverPlayer["playbackTracking"] = ["videostatsWatchtimeUrl": [
            "baseUrl": "https://s.youtube.com/api/stats/watchtime?ei=Jane&vm=Monitor&of=Origin",
        ]]
        let server = try RustHTTPServer(answers: [200], bodies: [solverPlayer])
        defer { withExtendedLifetime(server) {} }
        var environment = world.coreEnvironment(server)
        let solverStarted = DispatchSemaphore(value: 0)
        let releaseSolver = TestFlag()
        environment.solveNSig = { _, _ in
            solverStarted.signal()
            while !releaseSolver.value {
                try await Task.sleep(for: .milliseconds(10))
            }
            return ["abc": "solved"]
        }
        let client = TVClientCore(configuration: world.configuration, store: world.store, environment: environment)
        try await client.selectAccount(jane)

        let oldTask = Task { try await client.playback(videoID: "v1") }
        XCTAssertEqual(solverStarted.wait(timeout: .now() + 5), .success)
        try await client.selectAccount(john)
        releaseSolver.set()
        await assertFails(with: .notSignedIn) { _ = try await oldTask.value }

        world.transport.stub(path: "youtubei/v1/player") { _ in
            jsonData([
                "playabilityStatus": ["status": "OK"],
                "playbackTracking": ["videostatsWatchtimeUrl": [
                    "baseUrl": "https://s.youtube.com/api/stats/watchtime?ei=John&vm=Monitor&of=Origin",
                ]],
            ])
        }
        let tracking = try await client.watchTracking(videoID: "v1", accountID: "page:john")
        XCTAssertEqual(tracking?.eventID, "John")
        XCTAssertEqual(tracking?.accountTurn, 2)
        XCTAssertEqual(world.transport.requests(path: "youtubei/v1/player").count, 1)
    }

    func testPlaybackTrackingCanBeReportedDirectlyInItsCapturedTurn() async throws {
        let world = World()
        world.seed()
        let jane = YouTubeTVAccount(id: "page:jane", name: "Jane")
        stubTVApp(in: world)
        let server = try RustHTTPServer(
            answers: [200, 204],
            bodies: [player(videoID: "v1", event: "Account"), [:]]
        )
        defer { withExtendedLifetime(server) {} }
        let client = world.coreClient(server)
        try await client.selectAccount(jane)

        let playback = try await client.playback(videoID: "v1")
        let tracking = try XCTUnwrap(playback.watchTracking)
        XCTAssertEqual(tracking.accountTurn, 1)
        try await client.report(YouTubeTVWatchPing(
            tracking: tracking,
            playbackNonce: "Nonce",
            durationSeconds: 200,
            kind: .started(atSeconds: 0)
        ), accountID: "page:jane")

        XCTAssertEqual(server.paths.count, 2)
        XCTAssertTrue(server.paths[1].hasPrefix("/api/stats/playback?"))
    }
}
