import Foundation
import os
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

    func testPlaybackRejectsAnAnswerForAnotherVideo() async throws {
        let world = World()
        let server = try RustHTTPServer(answers: [200, 200], bodies: [visitor, player])
        defer { withExtendedLifetime(server) {} }
        let client = world.coreClient(server)
        await assertFails(with: .invalidResponse) {
            _ = try await client.playback(videoID: "v2")
        }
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

    func testPublicPlaybackWithAnExpiredSessionSkipsRenewalScriptAndProbe() async throws {
        let world = World()
        world.seed(expiresIn: -1)
        let server = try RustHTTPServer(answers: [200, 200], bodies: [visitor, player])
        defer { withExtendedLifetime(server) {} }
        var environment = world.environment()
        environment.probe = { _ in
            XCTFail("The player opens public media directly")
            throw YouTubeTVError.streamsUnavailable
        }
        let client = world.coreClient(server, environment: environment)
        let playback = try await client.playback(videoID: "v1")
        let repeated = try await client.playback(videoID: "v1")
        XCTAssertEqual(repeated, playback)
        XCTAssertNil(playback.authorizedAccountID)
        XCTAssertNil(playback.watchTracking)
        XCTAssertEqual(server.authorizations, [nil, nil])
        XCTAssertTrue(world.transport.requests.isEmpty)
    }

    func testAuthenticatedPlaybackUsesTheCredentialAndSolvesStreamChallenges() async throws {
        let world = World()
        world.seed(expiresIn: 48 * 3600)
        stubTVApp(in: world)
        var authenticatedPlayer = try JSONSerialization.jsonObject(with: fixture("player_ok")) as! [String: Any]
        authenticatedPlayer["playbackTracking"] = ["videostatsWatchtimeUrl": [
            "baseUrl": "https://s.youtube.com/api/stats/watchtime?ei=Event-1&vm=Monitor-1&of=Origin-1",
        ]]
        let server = try RustHTTPServer(answers: [200], bodies: [authenticatedPlayer], gatedPlayback: true)
        defer { withExtendedLifetime(server) {} }
        var environment = world.environment()
        environment.solveNSig = { challenges, _ in
            Dictionary(uniqueKeysWithValues: challenges.map { ($0, "solved") })
        }
        let client = world.coreClient(server, environment: environment)

        let playback = try await client.playback(videoID: "aaaaaaaaaa1")

        let site = "http://127.0.0.1:\(server.port)"
        XCTAssertEqual(world.transport.requests.prefix(2).compactMap { $0.url?.absoluteString }, [
            "\(site)/tv", "\(site)/s/player/abc12345/tv-player-ias.vflset/tv-player-ias.js",
        ])
        XCTAssertEqual(playback.formats.map(\.id), ["140", "18", "137"])
        XCTAssertEqual(playback.authorizedAccountID, "page:jane")
        XCTAssertTrue(playback.formats.contains { $0.url.absoluteString.contains("n=solved") })
        XCTAssertEqual(server.authorizations.compactMap { $0 }, ["Bearer Access-1"])
        let request = try XCTUnwrap(server.bodies.last)
        let context = try XCTUnwrap(request["context"] as? [String: Any])
        let clientDetails = try XCTUnwrap(context["client"] as? [String: Any])
        XCTAssertEqual(clientDetails["clientName"] as? String, "TVHTML5")
        let playbackContext = try XCTUnwrap(request["playbackContext"] as? [String: Any])
        let contentContext = try XCTUnwrap(playbackContext["contentPlaybackContext"] as? [String: Any])
        XCTAssertEqual(contentContext["signatureTimestamp"] as? Int, 20788)
    }

    func testSignInGateKeepsAnAccountAnswerWithOnlyCipheredFormats() async throws {
        let world = World()
        world.seed()
        stubTVApp(in: world)
        var answer = player
        answer["streamingData"] = ["formats": [[
            "itag": 18, "mimeType": "video/mp4",
            "signatureCipher": "url=https%3A%2F%2Fstream.example.invalid%2Fvideo.mp4&sp=sig&s=challenge",
        ]]]
        let server = try RustHTTPServer(answers: [200], bodies: [answer], gatedPlayback: true)
        defer { withExtendedLifetime(server) {} }
        let playback = try await world.coreClient(server).playback(videoID: "v1")
        XCTAssertEqual(playback.authorizedAccountID, "page:jane")
        XCTAssertEqual(playback.formats.map(\.url.absoluteString), ["https://stream.example.invalid/video.mp4?sig=solved"])
        XCTAssertEqual(server.authorizations.compactMap { $0 }, ["Bearer Access-1"])
    }

    func testExpiredCredentialIsRenewedAndRetried() async throws {
        let world = World()
        world.seed(expiresIn: -1)
        stubTVApp(in: world)
        world.transport.stub(path: "o/oauth2/token") { _ in jsonData([
            "access_token": "Access-2", "refresh_token": "Refresh-2", "expires_in": 3600,
        ]) }
        let authenticatedPlayer = try JSONSerialization.jsonObject(with: fixture("player_ok")) as! [String: Any]
        let server = try RustHTTPServer(answers: [401, 200], bodies: [[:], authenticatedPlayer], gatedPlayback: true)
        defer { withExtendedLifetime(server) {} }

        _ = try await world.coreClient(server).playback(videoID: "aaaaaaaaaa1")

        XCTAssertEqual(world.store.loadSession(accountID: "page:jane")?.accessToken, "Access-2")
        XCTAssertEqual(server.authorizations.compactMap { $0 }, ["Bearer Access-1", "Bearer Access-2"])
        XCTAssertEqual(world.transport.requests(path: "o/oauth2/token").count, 1)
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
        let failures = OSAllocatedUnfairLock(initialState: [YouTubeTVPlaybackFailure]())
        do {
            _ = try await client.playback(videoID: "v1") { failure in
                failures.withLock { $0.append(failure) }
            }
            XCTFail("The failed preparation should fail its first playback")
        } catch YouTubeTVError.requestFailed(let status, _) {
            XCTAssertEqual(status, 500)
            let failure = try XCTUnwrap(failures.withLock { $0.first })
            XCTAssertEqual(failure.stage, .player)
            XCTAssertEqual(failure.category, .http)
            XCTAssertEqual(failure.coreCode, .requestFailed)
            XCTAssertEqual(failure.httpStatus, 500)
            XCTAssertNil(failure.authenticated)
            XCTAssertNil(failure.formatCount)
            XCTAssertNil(failure.hasHLS)
        }

        let playback = try await client.playback(videoID: "v1") { failure in
            failures.withLock { $0.append(failure) }
        }
        XCTAssertEqual(failures.withLock { $0.count }, 1)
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
            _ = try await world.coreClient(server).playback(videoID: "v1") { failure in
                XCTAssertEqual(failure.category, .challenge)
                XCTAssertEqual(failure.playability, .loginRequired)
            }
        }
    }

    func testActualPerVideoRestrictionsArePreserved() async throws {
        let world = World()
        let accountGate = ["playabilityStatus": ["status": "LOGIN_REQUIRED", "reason": "Sign in to watch this video"]]
        let server = try RustHTTPServer(answers: [200, 200], bodies: [visitor, accountGate])
        defer { withExtendedLifetime(server) {} }
        await assertFails(with: .playbackBlocked(.requiresSignIn)) {
            _ = try await world.coreClient(server).playback(videoID: "v1") { failure in
                XCTAssertEqual(failure.category, .signInRequired)
                XCTAssertEqual(failure.playability, .loginRequired)
            }
        }
    }

    func testRejectedMediaIsNotReturned() async throws {
        let world = World()
        world.seed()
        let media = try RustHTTPServer(answers: [404])
        defer { withExtendedLifetime(media) {} }
        var answer = player
        var streaming = try XCTUnwrap(answer["streamingData"] as? [String: Any])
        streaming["hlsManifestUrl"] = "http://127.0.0.1:\(media.port)/master.m3u8"
        answer["streamingData"] = streaming
        answer.removeValue(forKey: "playbackTracking")
        let server = try RustHTTPServer(answers: [200], bodies: [answer], gatedPlayback: true)
        defer { withExtendedLifetime(server) {} }

        var environment = world.environment()
        environment.probe = RustCore.probe
        let client: any YouTubeTVClient = world.coreClient(server, environment: environment)
        let failures = OSAllocatedUnfairLock(initialState: [YouTubeTVPlaybackFailure]())
        await assertFails(with: .streamsUnavailable) {
            _ = try await client.playback(videoID: "v1") { failure in
                failures.withLock { $0.append(failure) }
            }
        }
        XCTAssertEqual(media.paths, ["/master.m3u8"])
        let failure = try XCTUnwrap(failures.withLock { $0.first })
        XCTAssertEqual(failure.category, .mediaRejected)
        XCTAssertEqual(failure.stage, .mediaProbe)
        XCTAssertEqual(failure.httpStatus, 404)
        XCTAssertNil(failure.coreCode)
        XCTAssertEqual(failure.playability, .ok)
        XCTAssertEqual(failure.authenticated, true)
        XCTAssertEqual(failure.hasHLS, true)
        XCTAssertEqual(failure.formatCount, 1)
        XCTAssertEqual(failure.directCount, 1)
        XCTAssertEqual(failure.cipherOnlyCount, 0)
        XCTAssertEqual(failure.resolvedCount, 1)
    }

    func testTransportFailureIsReportedToEachCallerOfOneProbe() async throws {
        let world = World()
        world.seed()
        let server = try RustHTTPServer(answers: [200], bodies: [player], gatedPlayback: true)
        defer { withExtendedLifetime(server) {} }
        let (callers, arrivals) = AsyncStream<Int>.makeStream()
        var environment = world.environment()
        environment.probe = { _ in
            for await _ in callers.prefix(2) {}
            throw YouTubeTVError.network("Timed out")
        }
        let client = world.coreClient(server, environment: environment)
        let calls = OSAllocatedUnfairLock(initialState: [Int]())
        // Join on the client's actor so the probe can't complete before both calls attach.
        @Sendable func attempt(_ index: Int, on client: isolated TVClientCore) async {
            arrivals.yield(index)
            let playback = try? await client.playback(videoID: "v1") { failure in
                XCTAssertEqual(failure.stage, .mediaProbe)
                XCTAssertEqual(failure.category, .transport)
                XCTAssertNil(failure.httpStatus)
                calls.withLock { $0.append(index) }
            }
            XCTAssertNil(playback)
            XCTAssertTrue(calls.withLock { $0.contains(index) })
        }
        await client.prepare(videoID: "v1")
        async let first: Void = attempt(1, on: client)
        async let second: Void = attempt(2, on: client)
        _ = await (first, second)
        XCTAssertEqual(calls.withLock { $0.sorted() }, [1, 2])
        XCTAssertEqual(server.authorizations.compactMap { $0 }.count, 1)
    }

    func testAudioAloneReportsNoPlayableStreamWithoutARejection() async throws {
        var answer = player
        answer["streamingData"] = ["adaptiveFormats": [[
            "itag": 140, "mimeType": "audio/mp4", "url": "https://example.invalid/audio",
        ]]]
        let server = try RustHTTPServer(answers: [200, 200], bodies: [visitor, answer])
        defer { withExtendedLifetime(server) {} }
        let client = World().coreClient(server, environment: .live)
        let failures = OSAllocatedUnfairLock(initialState: [YouTubeTVPlaybackFailure]())
        await assertFails(with: .streamsUnavailable) {
            _ = try await client.playback(videoID: "v1") { failure in failures.withLock { $0.append(failure) } }
        }
        let failure = try XCTUnwrap(failures.withLock { $0.first })
        XCTAssertEqual(failure.stage, .resolution)
        XCTAssertEqual(failure.category, .noStreams)
        XCTAssertNil(failure.httpStatus)
    }

    func testFailureDistinguishesEmptyAndCipherOnlyAnswersWithoutLoggingServerText() async throws {
        for ciphered in [false, true] {
            let world = World()
            var response = player
            let formats = ciphered ? [["signatureCipher": "private-marker"]] : []
            response["streamingData"] = ["formats": formats]
            let server = try RustHTTPServer(answers: [200, 200, 200, 200], bodies: [visitor, response, visitor, response])
            defer { withExtendedLifetime(server) {} }
            let failures = OSAllocatedUnfairLock(initialState: [YouTubeTVPlaybackFailure]())
            await assertFails(with: .streamsUnavailable) {
                _ = try await world.coreClient(server).playback(videoID: "v1") { failure in
                    failures.withLock { $0.append(failure) }
                }
            }
            let failure = try XCTUnwrap(failures.withLock { $0.first })
            XCTAssertEqual(failure.category, ciphered ? .cipherOnly : .noStreams)
            XCTAssertEqual(failure.stage, .resolution)
            XCTAssertEqual(failure.hasHLS, false)
            XCTAssertEqual(failure.directCount, 0)
            XCTAssertEqual(failure.cipherOnlyCount, ciphered ? 1 : 0)
            XCTAssertEqual(failure.resolvedCount, 0)
            XCTAssertFalse(String(describing: failure).contains("private-marker"))
        }
    }

    func testCancelledCallerDoesNotReportSharedFailure() async throws {
        XCTAssertNil(YouTubeTVPlaybackFailure().classifying(URLError(.cancelled)))
        let world = World()
        let server = try RustHTTPServer(answers: [200, 500], bodies: [visitor, [:]])
        defer { withExtendedLifetime(server) {} }
        let client = world.coreClient(server)
        await client.prepare(videoID: "v1")
        let caller = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try await client.playback(videoID: "v1") { _ in XCTFail("Cancellation reported as a failure") }
        }
        do {
            try await caller.value
            XCTFail("Expected failure")
        } catch YouTubeTVError.requestFailed(let status, _) {
            XCTAssertEqual(status, 500)
        }
    }

    func testProgressiveOnlyMediaDoesNotRequireGeneratedHLS() async throws {
        let world = World()
        let media = try RustHTTPServer(answers: [206])
        defer { withExtendedLifetime(media) {} }
        var progressive = player
        progressive["streamingData"] = [
            "expiresInSeconds": "21540",
            "formats": [[
                "itag": 18,
                "url": "http://127.0.0.1:\(media.port)/progressive.mp4",
                "mimeType": "video/mp4; codecs=\"avc1.42001E, mp4a.40.2\"",
                "height": 360,
            ]],
        ]
        let server = try RustHTTPServer(answers: [200, 200], bodies: [visitor, progressive])
        defer { withExtendedLifetime(server) {} }
        let client = world.coreClient(server, environment: .live)

        let playback = try await client.playback(videoID: "v1")

        XCTAssertTrue(media.paths.isEmpty)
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
            answers: [200, 200, 200],
            bodies: [visitor, expiring, expiring]
        )
        defer { withExtendedLifetime(server) {} }
        let client = world.coreClient(server)

        _ = try await client.playback(videoID: "v1")
        world.clock.advance(200)
        _ = try await client.playback(videoID: "v1")

        XCTAssertEqual(server.paths.filter { $0.contains("player?") }.count, 2)
        XCTAssertEqual(server.paths.filter { $0.contains("visitor_id") }.count, 1)
        let request = try XCTUnwrap(server.bodies.last)
        let context = try XCTUnwrap(request["context"] as? [String: Any])
        let clientDetails = try XCTUnwrap(context["client"] as? [String: Any])
        XCTAssertEqual(clientDetails["visitorData"] as? String, "Vis-From-YouTube")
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
