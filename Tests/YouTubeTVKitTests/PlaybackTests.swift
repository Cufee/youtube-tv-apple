import Foundation
import XCTest
@testable import YouTubeTVKit

final class PlaybackTests: XCTestCase {
    private let visitor = ["responseContext": ["visitorData": "Vis-From-YouTube"]]
    private let tvPage = Data("""
    <html><script>ytcfg.set({"INNERTUBE_CLIENT_VERSION":"7.20261209.01.00","visitorData":"Vis-From-TV"});</script>
    <script src="/s/player/abc12345/tv-player-ias.vflset/tv-player-ias.js"></script></html>
    """.utf8)
    private let playerScript = Data("var config={signatureTimestamp:20788};".utf8)

    private var player: [String: Any] {
        [
            "playabilityStatus": ["status": "OK"],
            "videoDetails": ["videoId": "v1", "title": "A video", "lengthSeconds": "200"],
            "streamingData": [
                "expiresInSeconds": "21540",
                "hlsManifestUrl": World.manifestURL,
                "formats": [[
                    "itag": 18,
                    "url": "https://stream.example.invalid/progressive.mp4",
                    "mimeType": "video/mp4; codecs=\"avc1.42001E, mp4a.40.2\"",
                    "height": 360,
                    "fps": 30,
                ]],
            ],
            "captions": ["playerCaptionsTracklistRenderer": ["captionTracks": [[
                "baseUrl": "https://example.invalid/timedtext?lang=en&fmt=srv3",
                "languageCode": "en",
                "name": ["simpleText": "English"],
            ]]]],
            "playbackTracking": ["videostatsWatchtimeUrl": [
                "baseUrl": "https://s.youtube.com/api/stats/watchtime?ei=Event-1&vm=Monitor-1&of=Origin-1",
            ]],
        ]
    }

    private func stubTVApp(in world: World) {
        world.transport.stub("GET", path: "/tv") { _ in self.tvPage }
        world.transport.stub("GET", path: "tv-player-ias.vflset/tv-player-ias.js") { _ in self.playerScript }
    }

    func testAnonymousPlaybackUsesTheCorePlayerWithoutACredential() async throws {
        let world = World()
        let server = try RustHTTPServer(answers: [200, 200], bodies: [visitor, player])
        defer { withExtendedLifetime(server) {} }

        let playback = try await world.coreClient(server).playback(videoID: "v1")

        XCTAssertEqual(playback.hlsManifest?.url.absoluteString, World.manifestURL)
        XCTAssertEqual(playback.formats.map(\.id), ["18"])
        XCTAssertEqual(playback.requestHeaders, ["User-Agent": World.visionOSUserAgent])
        XCTAssertEqual(playback.captions.map(\.label), ["English"])
        XCTAssertEqual(playback.durationSeconds, 200)
        XCTAssertNil(playback.authorizedAccountID)
        XCTAssertEqual(server.paths, ["/youtubei/v1/visitor_id?prettyPrint=false", "/youtubei/v1/player?prettyPrint=false"])
        XCTAssertTrue(server.authorizations.allSatisfy { $0 == nil })
        let playerRequest = try XCTUnwrap(server.bodies.last)
        let client = try XCTUnwrap(playerRequest["context"] as? [String: Any])
        let clientDetails = try XCTUnwrap(client["client"] as? [String: Any])
        XCTAssertEqual(clientDetails["clientName"] as? String, "VISIONOS")
        XCTAssertEqual(clientDetails["visitorData"] as? String, "Vis-From-YouTube")
        XCTAssertTrue(world.transport.requests(method: "GET", path: "/tv").isEmpty)
    }

    func testAnonymousPlayerRenewsARefusedVisitor() async throws {
        let world = World()
        let refusal = ["playabilityStatus": ["status": "LOGIN_REQUIRED", "reason": "Sign in to confirm you're not a bot"]]
        let server = try RustHTTPServer(
            answers: [200, 200, 200, 200],
            bodies: [visitor, refusal, visitor, player]
        )
        defer { withExtendedLifetime(server) {} }

        let playback = try await world.coreClient(server).playback(videoID: "v1")

        XCTAssertEqual(playback.hlsManifest?.url.absoluteString, World.manifestURL)
        XCTAssertEqual(server.paths.filter { $0.contains("visitor_id") }.count, 2)
        XCTAssertEqual(server.paths.filter { $0.contains("player?") }.count, 2)
    }

    func testAuthenticatedPlaybackUsesTheCredentialAndSolvesStreamChallenges() async throws {
        let world = World()
        world.seed(expiresIn: 48 * 3600)
        stubTVApp(in: world)
        var authenticatedPlayer = try JSONSerialization.jsonObject(with: fixture("player_ok")) as! [String: Any]
        authenticatedPlayer["playbackTracking"] = ["videostatsWatchtimeUrl": [
            "baseUrl": "https://s.youtube.com/api/stats/watchtime?ei=Event-1&vm=Monitor-1&of=Origin-1",
        ]]
        let server = try RustHTTPServer(answers: [200], bodies: [authenticatedPlayer])
        defer { withExtendedLifetime(server) {} }
        var environment = world.coreEnvironment(server)
        environment.solveNSig = { challenges, _ in
            Dictionary(uniqueKeysWithValues: challenges.map { ($0, "solved") })
        }
        let client = TVClientCore(configuration: world.configuration, store: world.store, environment: environment)

        let playback = try await client.playback(videoID: "v1")

        XCTAssertEqual(playback.formats.map(\.id), ["140", "18", "137"])
        XCTAssertEqual(playback.authorizedAccountID, "page:jane")
        XCTAssertTrue(playback.formats.contains { $0.url.absoluteString.contains("n=solved") })
        XCTAssertEqual(server.authorizations, ["Bearer Access-1"])
        let request = try XCTUnwrap(server.bodies.first)
        let context = try XCTUnwrap(request["context"] as? [String: Any])
        let clientDetails = try XCTUnwrap(context["client"] as? [String: Any])
        XCTAssertEqual(clientDetails["clientName"] as? String, "TVHTML5")
        let playbackContext = try XCTUnwrap(request["playbackContext"] as? [String: Any])
        let contentContext = try XCTUnwrap(playbackContext["contentPlaybackContext"] as? [String: Any])
        XCTAssertEqual(contentContext["signatureTimestamp"] as? Int, 20788)
    }

    func testExpiredCredentialIsRenewedAndRetried() async throws {
        let world = World()
        world.seed(expiresIn: 48 * 3600)
        stubTVApp(in: world)
        world.transport.stub(path: "o/oauth2/token") { _ in jsonData([
            "access_token": "Access-2", "refresh_token": "Refresh-2", "expires_in": 3600,
        ]) }
        let authenticatedPlayer = try JSONSerialization.jsonObject(with: fixture("player_ok")) as! [String: Any]
        let server = try RustHTTPServer(answers: [401, 200], bodies: [[:], authenticatedPlayer])
        defer { withExtendedLifetime(server) {} }

        _ = try await world.coreClient(server).playback(videoID: "v1")

        XCTAssertEqual(world.store.loadSession(accountID: "page:jane")?.accessToken, "Access-2")
        XCTAssertEqual(server.authorizations, ["Bearer Access-1", "Bearer Access-2"])
    }

    func testFailedPrepareCanBeRetriedAfterRecovery() async throws {
        let world = World()
        let server = try RustHTTPServer(
            answers: [200, 500, 200, 200],
            bodies: [visitor, [:], visitor, player]
        )
        defer { withExtendedLifetime(server) {} }
        let client = world.coreClient(server)

        await client.prepare(videoID: "v1")
        do {
            _ = try await client.playback(videoID: "v1")
            XCTFail("The failed preparation should fail its first playback")
        } catch YouTubeTVError.requestFailed(let status, _) {
            XCTAssertEqual(status, 500)
        }

        let playback = try await client.playback(videoID: "v1")
        XCTAssertEqual(playback.hlsManifest?.url.absoluteString, World.manifestURL)
    }

    func testPreloadAndCacheShareOneCoreResolution() async throws {
        let world = World()
        let server = try RustHTTPServer(answers: [200, 200], bodies: [visitor, player])
        defer { withExtendedLifetime(server) {} }
        let client = world.coreClient(server)

        await client.prepare(videoID: "v1")
        _ = try await client.playback(videoID: "v1")
        _ = try await client.playback(videoID: "v1")

        XCTAssertEqual(server.paths.count, 2)
    }

    func testPersistentBotChallengeIsNotReportedAsAPerVideoSignInRequirement() async throws {
        let world = World()
        let refusal = ["playabilityStatus": ["status": "LOGIN_REQUIRED", "reason": "Sign in to confirm you're not a bot"]]
        let server = try RustHTTPServer(answers: [200, 200, 200, 200], bodies: [visitor, refusal, visitor, refusal])
        defer { withExtendedLifetime(server) {} }

        await assertFails(with: .playbackVerificationRequired) {
            _ = try await world.coreClient(server).playback(videoID: "v1")
        }
    }

    func testActualPerVideoRestrictionsArePreserved() async throws {
        let world = World()
        let accountGate = ["playabilityStatus": ["status": "LOGIN_REQUIRED", "reason": "Sign in to watch this video"]]
        let server = try RustHTTPServer(answers: [200, 200], bodies: [visitor, accountGate])
        defer { withExtendedLifetime(server) {} }
        await assertFails(with: .playbackBlocked(.requiresSignIn)) {
            _ = try await world.coreClient(server).playback(videoID: "v1")
        }
    }

    func testRejectedMediaIsNotReturned() async throws {
        let world = World()
        world.transport.stub("GET", path: "/hls.m3u8", status: 403) { _ in Data() }
        let server = try RustHTTPServer(answers: [200, 200], bodies: [visitor, player])
        defer { withExtendedLifetime(server) {} }

        await assertFails(with: .streamsUnavailable) {
            _ = try await world.coreClient(server).playback(videoID: "v1")
        }
    }

    func testProgressiveOnlyMediaDoesNotRequireGeneratedHLS() async throws {
        let world = World()
        var progressive = player
        progressive["streamingData"] = [
            "expiresInSeconds": "21540",
            "formats": [[
                "itag": 18,
                "url": "https://stream.example.invalid/progressive.mp4",
                "mimeType": "video/mp4; codecs=\"avc1.42001E, mp4a.40.2\"",
                "height": 360,
            ]],
        ]
        let server = try RustHTTPServer(answers: [200, 200], bodies: [visitor, progressive])
        defer { withExtendedLifetime(server) {} }
        var environment = world.coreEnvironment(server)
        environment.servesHLS = true
        let client = TVClientCore(configuration: world.configuration, store: world.store, environment: environment)

        let playback = try await client.playback(videoID: "v1")

        XCTAssertNil(playback.hlsManifest)
        XCTAssertEqual(playback.formats.map(\.id), ["18"])
    }

    func testCacheUsesRemainingMediaLifetime() async throws {
        let world = World()
        var expiring = player
        var streaming = try XCTUnwrap(expiring["streamingData"] as? [String: Any])
        streaming["expiresInSeconds"] = "300"
        expiring["streamingData"] = streaming
        let server = try RustHTTPServer(
            answers: [200, 200, 200, 200],
            bodies: [visitor, expiring, visitor, expiring]
        )
        defer { withExtendedLifetime(server) {} }
        let client = world.coreClient(server)

        _ = try await client.playback(videoID: "v1")
        world.clock.advance(200)
        _ = try await client.playback(videoID: "v1")

        XCTAssertEqual(server.paths.count, 4)
    }

    /// Runs against YouTube itself only when YOUTUBETV_LIVE_TESTS is set.
    func testLiveAnonymousPlaybackIsServed() async throws {
        guard ProcessInfo.processInfo.environment["YOUTUBETV_LIVE_TESTS"] != nil else {
            throw XCTSkip("Set YOUTUBETV_LIVE_TESTS to ask YouTube itself.")
        }
        let client = TVClientCore(
            configuration: YouTubeTVConfiguration.standard,
            store: InMemorySessionStore(),
            environment: ClientEnvironment(transport: URLSessionTransport(session: .shared))
        )

        for videoID in ["9cNmUNHSBac", "ZOfbixoufTU", "aqz-KE-bpKQ"] {
            let playback = try await client.playback(videoID: videoID)
            XCTAssertEqual(playback.videoID, videoID)
            XCTAssertNotNil(playback.hlsManifest, videoID)
            XCTAssertNil(playback.authorizedAccountID, videoID)
        }
    }
}
