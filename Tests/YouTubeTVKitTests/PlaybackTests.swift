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
        let client = world.coreClient(server, environment: environment, playbackAccountPolicy: .anonymousFirst)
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

        XCTAssertTrue(world.transport.requests.isEmpty)
        XCTAssertEqual(server.paths.filter { !$0.hasPrefix("/youtubei/") }, [
            "/tv", "/s/player/abc12345/tv-player-ias.vflset/tv-player-ias.js",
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

    private func sabrAnswer(
        challenges: [String] = [], authenticated: Bool = true, files: [[String: Any]]? = nil,
        details: [String: Any]? = nil, script: [String: Any]? = nil,
        url: String = "http://127.0.0.1:54321/session/master.m3u8"
    ) -> Data {
        var answer = player
        if let details { answer["videoDetails"] = details }
        if let script {
            answer["script"] = script
            answer["signature_timestamp"] = script["signature_timestamp"]
        }
        answer["authenticated"] = authenticated
        answer["delivery_transport"] = "sabr"
        answer["delivery_manifest_url"] = url
        answer["delivery_max_height"] = 2160
        answer["delivery_max_fps"] = 60
        answer["delivery_expires_at"] = 1_800_000_620
        answer["delivery_n"] = challenges
        answer["delivery_formats"] = files
        answer["streamingData"] = [
            "hlsManifestUrl": url,
            "formats": [["itag": 18, "url": "https://example.invalid/movie?n=file"]],
            "adaptiveFormats": [["itag": 137, "signatureCipher": "url=https%3A%2F%2Fexample.invalid%2Fother&s=file"]],
        ]
        return jsonData(["ok": true, "result": answer])
    }

    private func anonymousAnswer(live: Bool = false, empty: Bool = false) -> Data {
        var answer = player
        answer["authenticated"] = false
        answer["videoDetails"] = ["videoId": "v1", "isLiveContent": live]
        if empty { answer["streamingData"] = [:] }
        return jsonData(["ok": true, "result": answer])
    }

    func testPlaybackAccountPolicyControlsCredentialAndRequestOrder() async throws {
        for policy in [YouTubeTVConfiguration.PlaybackAccountPolicy.accountFirst, .anonymousFirst, .anonymous] {
            let world = World()
            world.seed()
            var configuration = world.configuration
            configuration.playbackAccountPolicy = policy
            configuration.startupSelection = { _ in
                XCTFail("Direct playback must not request a SABR file selection")
                return nil
            }
            var signed = player
            signed["authenticated"] = true
            let answer = policy == .accountFirst ? jsonData(["ok": true, "result": signed]) : anonymousAnswer()
            var environment = world.environment()
            environment.playbackCall = { data in
                let request = JSON(data: data)
                XCTAssertEqual(request["type"].string, "player")
                XCTAssertTrue(request["anonymous_sabr"].isNull)
                XCTAssertEqual(request["credential"].isNull, policy == .anonymous)
                XCTAssertEqual(request["anonymous_first"].bool, policy == .anonymousFirst ? true : nil)
                XCTAssertEqual(request["signed_in"].bool, policy == .anonymousFirst ? nil : policy == .accountFirst)
                return answer
            }
            let client = TVClientCore(configuration: configuration, store: world.store, environment: environment)
            _ = try await client.playback(videoID: "v1")
        }
    }

    func testAccountPlaybackNeverAcceptsAnAnonymousResponse() async throws {
        let world = World()
        world.seed()
        let guest = anonymousAnswer()
        var environment = world.environment()
        environment.playbackCall = { data in
            XCTAssertEqual(JSON(data: data)["signed_in"].bool, true)
            return guest
        }
        let client = TVClientCore(configuration: world.configuration, store: world.store, environment: environment)
        await assertFails(with: .invalidResponse) {
            _ = try await client.playback(videoID: "v1")
        }
    }

    func testPreferredAnonymousSABRPreparesScriptAndFallsBackOnInvalidation() async throws {
        for hasAccount in [false, true] {
            let world = World()
            if hasAccount { world.seed() }
            var configuration = world.configuration
            configuration.preferAnonymousSABR = true
            if hasAccount { configuration.playbackAccountPolicy = .anonymous }
            let prepared = expectation(description: "Public player script warmed at init")
            let calls = OSAllocatedUnfairLock(initialState: [String]())
            let delivery = sabrAnswer(challenges: ["session"], authenticated: false)
            let direct = anonymousAnswer()
            var environment = world.environment()
            environment.prepareNSig = { _ in prepared.fulfill() }
            environment.solveNSig = { values, script in
                XCTAssertEqual(values, ["session"])
                XCTAssertEqual(script, "fixture")
                return ["session": "solved"]
            }
            environment.playbackCall = { data in
                let request = JSON(data: data)
                XCTAssertTrue(request["credential"].isNull)
                switch request["type"].string {
                case "player_script":
                    calls.withLock { $0.append("script") }
                    return jsonData(["ok": true, "result": ["source": "fixture"]])
                case "probe":
                    calls.withLock { $0.append("probe") }
                    XCTAssertEqual(request["n"]["session"].string, "solved")
                    return jsonData(["ok": true, "result": ["served": true, "attempts": 1]])
                default:
                    XCTAssertEqual(request["signed_in"].bool, false)
                    if request["anonymous_sabr"].bool == true {
                        calls.withLock { $0.append("sabr") }
                        XCTAssertEqual(request["sabr"].string, "host")
                        return delivery
                    }
                    calls.withLock { $0.append("direct") }
                    return direct
                }
            }
            let client = TVClientCore(configuration: configuration, store: world.store, environment: environment)
            await fulfillment(of: [prepared], timeout: 3)
            let first = try await client.playback(videoID: "v1")
            XCTAssertEqual(first.hlsManifest?.maxHeight, 2160)
            await client.invalidatePlayback(videoID: "v1")
            let second = try await client.playback(videoID: "v1")
            XCTAssertEqual(second.hlsManifest?.url.absoluteString, World.manifestURL)
            XCTAssertEqual(calls.withLock { $0 }, ["script", "sabr", "probe", "direct"])
        }
    }

    func testPreferredAnonymousSABRFallsBackOnlyForRecoverableFailures() async throws {
        enum Failure: CaseIterable { case live, network, media, rateLimit, auth, forbidden, verification, cancelled }
        for failure in Failure.allCases {
            let world = World()
            var configuration = world.configuration
            configuration.preferAnonymousSABR = true
            let direct = anonymousAnswer(live: failure == .live)
            let delivery = sabrAnswer(authenticated: false)
            let calls = OSAllocatedUnfairLock(initialState: 0)
            var environment = world.environment()
            environment.playbackCall = { data in
                let request = JSON(data: data)
                XCTAssertTrue(request["credential"].isNull)
                if request["type"].string == "probe" {
                    return jsonData(["ok": true, "result": ["served": false, "attempts": 1, "status": 503]])
                }
                calls.withLock { $0 += 1 }
                XCTAssertEqual(request["signed_in"].bool, false)
                if request["anonymous_sabr"].isNull { return direct }
                switch failure {
                case .live: return direct
                case .network: throw YouTubeTVError.network("Offline")
                case .media: return delivery
                case .rateLimit: throw YouTubeTVError.requestFailed(statusCode: 429, message: "")
                case .auth: throw YouTubeTVError.requestFailed(statusCode: 401, message: "")
                case .forbidden: throw YouTubeTVError.requestFailed(statusCode: 403, message: "")
                case .verification: throw YouTubeTVError.playbackVerificationRequired
                case .cancelled: throw CancellationError()
                }
            }
            let client = TVClientCore(configuration: configuration, store: world.store, environment: environment)
            let result = try? await client.playback(videoID: "v1")
            let recoverable = [.live, .network, .media].contains(failure)
            XCTAssertEqual(result != nil, recoverable, "\(failure)")
            XCTAssertEqual(calls.withLock { $0 }, recoverable ? 2 : 1, "\(failure)")
        }
    }

    func testAnonymousVODRecoversOnceWithoutAnAccountOrExtraDirectProbe() async throws {
        for empty in [false, true] {
            let world = World()
            world.seed()
            stubTVApp(in: world)
            let initial = anonymousAnswer(empty: empty)
            let delivery = sabrAnswer(challenges: ["session"], authenticated: false)
            let calls = OSAllocatedUnfairLock(initialState: [String]())
            var environment = world.environment()
            environment.probe = { _ in XCTFail("Direct media needs no probe"); throw YouTubeTVError.invalidResponse }
            environment.playbackCall = { data in
                let request = JSON(data: data)
                if request["type"].string == "probe" {
                    calls.withLock { $0.append("probe") }
                    XCTAssertEqual(request["n"].rawValue as? [String: String], ["session": "session"])
                    return jsonData(["ok": true, "result": ["served": true, "attempts": 1]])
                }
                if request["anonymous_sabr"].bool == true {
                    calls.withLock { $0.append("anonymous") }
                    XCTAssertTrue(request["credential"].isNull)
                    XCTAssertEqual(request["sabr"].string, "host")
                    XCTAssertEqual(request["signed_in"].bool, false)
                    return delivery
                }
                calls.withLock { $0.append("standard") }
                XCTAssertFalse(request["credential"].isNull)
                return initial
            }
            var configuration = world.configuration
            configuration.playbackAccountPolicy = .anonymousFirst
            let client: any YouTubeTVClient = TVClientCore(configuration: configuration, store: world.store, environment: environment)
            if !empty {
                _ = try await client.playback(videoID: "v1")
                XCTAssertEqual(calls.withLock { $0 }, ["standard"])
                await client.invalidatePlayback(videoID: "v1")
                await client.prepare(videoID: "v1")
            }
            let recovered = try await client.playback(videoID: "v1")
            XCTAssertNil(recovered.authorizedAccountID)
            XCTAssertNil(recovered.watchTracking)
            XCTAssertEqual(recovered.hlsManifest?.maxHeight, 2160)
            XCTAssertEqual(calls.withLock { $0 }, ["standard", "anonymous", "probe"])
            if !empty {
                await client.invalidatePlayback(videoID: "v1")
                _ = try await client.playback(videoID: "v1")
                XCTAssertEqual(calls.withLock { $0.last }, "standard")
            }
        }
    }

    func testInvalidatingSignedInSABRSelectsLegacyOnce() async throws {
        let world = World()
        world.seed()
        let sabr = sabrAnswer()
        var legacy = player
        legacy["authenticated"] = true
        let answer = jsonData(["ok": true, "result": legacy])
        let calls = OSAllocatedUnfairLock(initialState: [Bool]())
        var environment = world.environment()
        environment.playbackCall = { data in
            let request = JSON(data: data)
            if request["type"].string == "probe" {
                return jsonData(["ok": true, "result": ["served": true, "attempts": 1]])
            }
            let signed = request["sabr"].bool == false
            XCTAssertEqual(request["signed_in"].bool, true)
            calls.withLock { $0.append(signed) }
            XCTAssertFalse(request["credential"].isNull)
            if signed { XCTAssertEqual(request["sabr"].bool, false) }
            return signed ? answer : sabr
        }
        let client = TVClientCore(configuration: world.configuration, store: world.store, environment: environment)
        for _ in 0..<3 {
            _ = try await client.playback(videoID: "v1")
            await client.invalidatePlayback(videoID: "v1")
        }
        XCTAssertEqual(calls.withLock { $0 }, [false, true, false])
    }

    func testAnonymousRecoveryExcludesLiveAndDoesNotFollowAnAccountSwitch() async throws {
        for live in [false, true] {
            let world = World()
            world.seed()
            world.seed(accountID: "other", active: false)
            let answer = anonymousAnswer(live: live)
            let calls = OSAllocatedUnfairLock(initialState: 0)
            var environment = world.environment()
            environment.playbackCall = { data in
                calls.withLock { $0 += 1 }
                XCTAssertTrue(JSON(data: data)["anonymous_sabr"].isNull)
                return answer
            }
            var configuration = world.configuration
            configuration.playbackAccountPolicy = .anonymousFirst
            let client = TVClientCore(configuration: configuration, store: world.store, environment: environment)
            _ = try await client.playback(videoID: "v1")
            await client.invalidatePlayback(videoID: "v1")
            if !live { try await client.selectAccount(YouTubeTVAccount(id: "other", name: "Other")) }
            _ = try await client.playback(videoID: "v1")
            XCTAssertEqual(calls.withLock { $0 }, 2)
        }
    }

    func testInvalidatingAnInFlightRequestCannotReplaceTheNewAnswer() async throws {
        let world = World()
        let started = expectation(description: "First request")
        let (wait, release) = AsyncStream<Void>.makeStream()
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let answer = anonymousAnswer()
        var environment = world.environment()
        environment.playbackCall = { _ in
            if calls.withLock({ $0 += 1; return $0 }) == 1 {
                started.fulfill()
                for await _ in wait {}
            }
            return answer
        }
        let client = TVClientCore(configuration: world.configuration, store: world.store, environment: environment)
        let old = Task { try await client.playback(videoID: "v1") }
        await fulfillment(of: [started], timeout: 3)
        await client.invalidatePlayback(videoID: "v1")
        _ = try await client.playback(videoID: "v1")
        release.finish()
        do { _ = try await old.value; XCTFail("Invalidated playback returned") } catch is CancellationError {}
        _ = try await client.playback(videoID: "v1")
        XCTAssertEqual(calls.withLock { $0 }, 2)
    }

    func testAnonymousRecoveryDoesNotRenewOrRetryRefusedMedia() async throws {
        let empty = anonymousAnswer(empty: true)
        let delivery = sabrAnswer(authenticated: false)
        for status in [401, 429] {
            let world = World()
            world.seed()
            let calls = OSAllocatedUnfairLock(initialState: 0)
            var environment = world.environment()
            environment.playbackCall = { data in
                let request = JSON(data: data)
                calls.withLock { $0 += 1 }
                if request["type"].string == "probe" {
                    return jsonData(["ok": true, "result": ["served": false, "attempts": 1, "status": status]])
                }
                if request["anonymous_sabr"].bool == true {
                    XCTAssertTrue(request["credential"].isNull)
                    if status == 401 { return jsonData(["ok": false, "error": ["code": "auth_required", "status": 401]]) }
                    return delivery
                }
                return empty
            }
            var configuration = world.configuration
            configuration.playbackAccountPolicy = .anonymousFirst
            let client = TVClientCore(configuration: configuration, store: world.store, environment: environment)
            do {
                _ = try await client.playback(videoID: "v1")
                XCTFail("Refused playback should have failed")
            } catch {
                XCTAssertEqual(calls.withLock { $0 }, status == 401 ? 2 : 3)
                XCTAssertTrue(world.transport.requests.isEmpty)
            }
        }
    }

    func testGuestDoesNotPrepareAccountScript() async throws {
        let world = World()
        let answer = anonymousAnswer()
        var environment = world.environment()
        environment.prepareNSig = { _ in XCTFail("Guest prepared account script") }
        environment.playbackCall = { data in
            let request = JSON(data: data)
            XCTAssertEqual(request["type"].string, "player")
            XCTAssertTrue(request["credential"].isNull)
            return answer
        }
        let client = TVClientCore(configuration: world.configuration, store: world.store, environment: environment)
        _ = try await client.playback(videoID: "v1")
    }

    func testAccountScriptPreparedOnceWithoutCredentials() async throws {
        let world = World()
        world.seed()
        let prepared = expectation(description: "Prepared the public player script")
        let calls = OSAllocatedUnfairLock(initialState: 0)
        var environment = world.environment()
        environment.prepareNSig = { source in
            XCTAssertEqual(source, "fixture")
            prepared.fulfill()
        }
        environment.playbackCall = { data in
            let request = JSON(data: data)
            XCTAssertEqual(request["type"].string, "player_script")
            XCTAssertTrue(request["credential"].isNull)
            XCTAssertTrue(request["video_id"].isNull)
            calls.withLock { $0 += 1 }
            return jsonData(["ok": true, "result": ["source": "fixture"]])
        }
        let client = TVClientCore(configuration: world.configuration, store: world.store, environment: environment)
        await fulfillment(of: [prepared], timeout: 3)
        try await client.selectAccount(YouTubeTVAccount(id: "page:jane", name: "Jane"))
        XCTAssertEqual(calls.withLock { $0 }, 1)
    }

    func testSignedInPlaybackFollowsCorePlayerAcrossCacheExpiryAndRotation() async throws {
        let expired: TimeInterval = 6 * 3600 + 1
        for (age, selected, state) in [(30.0, "new-build", "changed"), (expired, "new-build", "changed"),
                                       (expired, "old-build", "expired")] {
            let world = World()
            world.seed(expiresIn: 48 * 3600)
            // A second TV page lookup sees the old deployment. The same timestamp
            // can belong to more than one player, so matching it alone is insufficient.
            stubTVApp(in: world)
            let prepared = expectation(description: "Previous player prepared")
            let scriptRequests = OSAllocatedUnfairLock(initialState: [String]())
            let states = OSAllocatedUnfairLock(initialState: [String]())
            let answer = sabrAnswer(challenges: ["session"], script: [
                "player_id": selected, "kind": "downgraded", "signature_timestamp": 20788,
            ])
            var environment = world.environment()
            environment.diagnostic = { message in
                if message.hasPrefix("player script: ") { states.withLock { $0.append(message) } }
            }
            environment.prepareNSig = { _ in prepared.fulfill() }
            environment.solveNSig = { _, source in ["session": source] }
            environment.playbackCall = { data in
                let request = JSON(data: data)
                switch request["type"].string {
                case "player_script":
                    XCTAssertTrue(request["credential"].isNull)
                    XCTAssertTrue(request["video_id"].isNull)
                    XCTAssertEqual(request["warm"].bool, false)
                    let id = request["player_id"].string ?? "old-build"
                    scriptRequests.withLock { $0.append(id) }
                    return jsonData(["ok": true, "result": [
                        "player_id": id, "kind": "downgraded", "signature_timestamp": 20788, "source": id,
                    ]])
                case "player":
                    XCTAssertEqual(request["signed_in"].bool, true)
                    return answer
                case "probe":
                    guard request["n"]["session"].string == selected else {
                        return jsonData(["ok": false, "error": ["code": "request_failed", "status": 403]])
                    }
                    return jsonData(["ok": true, "result": ["served": true, "attempts": 1]])
                default:
                    throw YouTubeTVError.invalidResponse
                }
            }
            let client = TVClientCore(configuration: world.configuration, store: world.store, environment: environment)
            await fulfillment(of: [prepared], timeout: 3)
            world.clock.advance(age)
            let playback = try await client.playback(videoID: "v1")
            XCTAssertEqual(playback.authorizedAccountID, "page:jane")
            world.clock.advance(601) // Another resolution with the new script still warm.
            _ = try await client.playback(videoID: "v1")
            XCTAssertEqual(scriptRequests.withLock { $0 }, ["old-build", selected])
            XCTAssertEqual(states.withLock { $0 }, ["player script: \(state)", "player script: cached"])
            XCTAssertTrue(world.transport.requests.isEmpty)
        }
    }

    func testWrongPlayerVersionNeverReachesMediaOrPoisonsTheNextLoad() async throws {
        let world = World()
        world.seed()
        let answer = sabrAnswer(challenges: ["session"], script: [
            "player_id": "expected", "kind": "downgraded", "signature_timestamp": 20788,
        ])
        let loads = OSAllocatedUnfairLock(initialState: 0)
        let probes = OSAllocatedUnfairLock(initialState: 0)
        var environment = world.environment()
        environment.playbackCall = { data in
            let request = JSON(data: data)
            switch request["type"].string {
            case "player": return answer
            case "player_script":
                XCTAssertEqual(request["player_id"].string, "expected")
                XCTAssertEqual(request["kind"].string, "downgraded")
                let count = loads.withLock { $0 += 1; return $0 }
                return jsonData(["ok": true, "result": [
                    "player_id": count == 1 ? "wrong" : "expected",
                    "kind": count == 2 ? "current" : "downgraded",
                    "signature_timestamp": count == 3 ? 20789 : 20788, "source": "fixture",
                ]])
            case "probe":
                probes.withLock { $0 += 1 }
                return jsonData(["ok": true, "result": ["served": true, "attempts": 1]])
            default: throw YouTubeTVError.invalidResponse
            }
        }
        let client = TVClientCore(configuration: world.configuration, store: world.store, environment: environment)
        for _ in 0..<3 {
            await assertFails(with: .invalidResponse) { _ = try await client.playback(videoID: "v1") }
        }
        XCTAssertEqual(probes.withLock { $0 }, 0)
        let result = try await client.playback(videoID: "v1")
        XCTAssertEqual(result.authorizedAccountID, "page:jane")
        XCTAssertEqual(loads.withLock { $0 }, 4)
        XCTAssertEqual(probes.withLock { $0 }, 1)
    }

    func testSharedScriptLoadSurvivesAccountChangeWithoutSharingTheOldPlayback() async throws {
        let world = World()
        world.seed(expiresIn: 48 * 3600)
        world.seed(accountID: "other", accessToken: "Other", expiresIn: 48 * 3600, active: false)
        let prepared = expectation(description: "Initial public script")
        let loading = expectation(description: "New script loading")
        let joined = expectation(description: "Both players selected the new version")
        joined.expectedFulfillmentCount = 2
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let calls = OSAllocatedUnfairLock(initialState: [String]())
        let answer = sabrAnswer(challenges: ["session"], script: [
            "player_id": "new", "kind": "downgraded", "signature_timestamp": 20789,
        ])
        var environment = world.environment()
        environment.diagnostic = { if $0 == "player script: changed" { joined.fulfill() } }
        environment.prepareNSig = { _ in prepared.fulfill() }
        environment.playbackCall = { data in
            let request = JSON(data: data)
            let type = request["type"].string ?? ""
            calls.withLock { $0.append(type) }
            switch type {
            case "player": return answer
            case "probe": return jsonData(["ok": true, "result": ["served": true, "attempts": 1]])
            case "player_script":
                XCTAssertTrue(request["credential"].isNull)
                let id = request["player_id"].string ?? "old"
                if id == "new" {
                    loading.fulfill()
                    for await _ in gate {}
                }
                return jsonData(["ok": true, "result": [
                    "player_id": id, "kind": "downgraded", "signature_timestamp": 20789, "source": id,
                ]])
            default: throw YouTubeTVError.invalidResponse
            }
        }
        let client = TVClientCore(configuration: world.configuration, store: world.store, environment: environment)
        await fulfillment(of: [prepared], timeout: 3)
        world.clock.advance(6 * 3600 + 1)
        let original = Task {
            try await client.playback(videoID: "v1") { _ in XCTFail("An obsolete account reported a failure") }
        }
        await fulfillment(of: [loading], timeout: 3)
        try await client.selectAccount(YouTubeTVAccount(id: "other", name: "Other"))
        let current = Task { try await client.playback(videoID: "v1") }
        await fulfillment(of: [joined], timeout: 3)
        release.finish()
        await assertFails(with: .notSignedIn) { _ = try await original.value }
        let result = try await current.value
        XCTAssertEqual(result.authorizedAccountID, "other")
        XCTAssertEqual(calls.withLock { $0 }, ["player_script", "player", "player_script", "player", "probe"])
    }

    func testScriptRefusalsKeepTheirStatusAndNeverRetryOrRenewAnAccount() async throws {
        for signed in [false, true] {
            for (code, status) in [("network", 403), ("invalid_response", 429), ("auth_required", 401)] {
                let world = World()
                if signed { world.seed() }
                var configuration = world.configuration
                configuration.preferAnonymousSABR = !signed
                let answer = sabrAnswer(challenges: ["session"], authenticated: signed, script: [
                    "player_id": "one", "kind": "downgraded", "signature_timestamp": 20788,
                ])
                let calls = OSAllocatedUnfairLock(initialState: [String]())
                var environment = world.environment()
                environment.playbackCall = { data in
                    let request = JSON(data: data)
                    let type = request["type"].string ?? ""
                    calls.withLock { $0.append(type) }
                    if type == "player" { return answer }
                    XCTAssertTrue(request["credential"].isNull)
                    return jsonData(["ok": false, "error": ["code": code, "status": status]])
                }
                let client = TVClientCore(configuration: configuration, store: world.store, environment: environment)
                let failures = OSAllocatedUnfairLock(initialState: [YouTubeTVPlaybackFailure]())
                let result = try? await client.playback(videoID: "v1") { report in
                    failures.withLock { $0.append(report) }
                }
                XCTAssertNil(result)
                XCTAssertEqual(failures.withLock { $0.map(\.httpStatus) }, [status])
                XCTAssertEqual(failures.withLock { $0.map(\.coreCode?.rawValue) }, [code])
                XCTAssertEqual(calls.withLock { $0 }, ["player", "player_script"])
                XCTAssertTrue(world.transport.requests.isEmpty)
            }
        }
    }

    func testAuthenticatedSABRProbesOnlyTheDeliveryAndKeepsTracking() async throws {
        let world = World()
        world.seed()
        stubTVApp(in: world)
        let answer = sabrAnswer(challenges: ["delivery"])
        var environment = world.environment()
        environment.solveNSig = { values, _ in
            XCTAssertEqual(values, ["delivery"])
            return ["delivery": "resolved"]
        }
        environment.solveSignature = { _, _ in
            XCTFail("The file signatures do not belong to the delivery")
            return [:]
        }
        environment.playbackCall = { request in
            let input = JSON(data: request)
            if input["type"].string == "player" {
                XCTAssertFalse(input["credential"].isNull)
                XCTAssertEqual(input["sabr"].string, "host")
                XCTAssertEqual(input["signed_in"].bool, true)
                return answer
            }
            XCTAssertEqual(input["type"].string, "probe")
            XCTAssertTrue(input["sabr_startup"].isNull)
            XCTAssertFalse(input.hasKey("sabr_start_ms"))
            XCTAssertEqual(input["n"].rawValue as? [String: String], ["delivery": "resolved"])
            XCTAssertEqual(input["playback"]["hls_manifest_url"].string, "http://127.0.0.1:54321/session/master.m3u8")
            XCTAssertTrue(input["playback"]["formats"].array.isEmpty)
            return jsonData(["ok": true, "result": ["served": true, "attempts": 1]])
        }
        let client = TVClientCore(configuration: world.configuration, store: world.store, environment: environment)
        let playback = try await client.playback(videoID: "v1")
        XCTAssertEqual(playback.hlsManifest?.maxHeight, 2160)
        XCTAssertEqual(playback.hlsManifest?.maxFPS, 60)
        XCTAssertEqual(playback.expiresAt, Date(timeIntervalSince1970: 1_800_000_620))
        XCTAssertTrue(playback.formats.isEmpty)
        XCTAssertEqual(playback.authorizedAccountID, "page:jane")
        XCTAssertNotNil(playback.watchTracking)
    }

    func testResumeHintOnlyPrimesSignedInSABRHLSInsideKnownDuration() async throws {
        let vod = sabrAnswer()
        let cases: [(TimeInterval, Data, Bool, Int?)] = [
            (12.3459, vod, true, 12_345),
            (0.5, vod, true, nil), (0, vod, true, nil), (-1, vod, true, nil),
            (199.5, vod, true, nil), (200, vod, true, nil), (201, vod, true, nil),
            (.nan, vod, true, nil), (.infinity, vod, true, nil), (.greatestFiniteMagnitude, vod, true, nil),
            (10, sabrAnswer(details: ["videoId": "v1"]), true, nil),
            (10, sabrAnswer(details: ["videoId": "v1", "lengthSeconds": "inf"]), true, nil),
            (1e18, sabrAnswer(details: ["videoId": "v1", "lengthSeconds": "1e20"]), true, nil),
            (10, sabrAnswer(details: ["videoId": "v1", "lengthSeconds": "200", "isLiveContent": true]), true, nil),
            (10, sabrAnswer(details: ["videoId": "v1", "lengthSeconds": "200", "isLive": true]), true, nil),
            (10, sabrAnswer(authenticated: false), false, nil),
        ]
        for (seconds, answer, signedIn, expected) in cases {
            let world = World()
            if signedIn { world.seed() }
            var configuration = world.configuration
            configuration.preferAnonymousSABR = true
            let calls = OSAllocatedUnfairLock(initialState: [String]())
            var environment = world.environment()
            environment.playbackCall = { data in
                let request = JSON(data: data)
                let type = try XCTUnwrap(request["type"].string)
                calls.withLock { $0.append(type) }
                if type == "player" {
                    XCTAssertFalse(request.hasKey("sabr_start_ms"))
                    return answer
                }
                XCTAssertEqual(request.hasKey("sabr_start_ms"), expected != nil)
                XCTAssertEqual(request["sabr_start_ms"].rawValue as? Int, expected)
                XCTAssertFalse(request["playback"].hasKey("sabr_start_ms"))
                return jsonData(["ok": true, "result": ["served": true, "attempts": 1]])
            }
            let client: any YouTubeTVPlaybackClient = TVClientCore(
                configuration: configuration, store: world.store, environment: environment
            )
            _ = try await client.playback(videoID: "v1", startingAt: seconds)
            XCTAssertEqual(calls.withLock { $0 }, ["player", "probe"])
        }
    }

    func testResumeHintBelongsToTheResolutionThatStartedIt() async throws {
        try await checkSharedResolution(files: false)
    }

    func testSABRFileSegmentBelongsToTheResolutionThatStartedIt() async throws {
        try await checkSharedResolution(files: true)
    }

    private func checkSharedResolution(files: Bool) async throws {
        let world = World()
        world.seed()
        world.seed(accountID: "another", accessToken: "Access-2", active: false)
        var configuration = world.configuration
        if files { configuration.startupSelection = { [startupVideo, startupAudio] _ in (startupVideo, startupAudio) } }
        let first = files ? startupAnswer : sabrAnswer()
        let second = sabrAnswer(details: ["videoId": "v2", "lengthSeconds": "200"])
        let started = expectation(description: "First resolution waiting on its player")
        let (wait, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let calls = OSAllocatedUnfairLock(initialState: [Data]())
        var environment = world.environment()
        environment.playbackCall = { data in
            calls.withLock { $0.append(data) }
            let request = JSON(data: data)
            if request["type"].string == "player" {
                if request["video_id"].string == "v2" { return second }
                if request["credential"]["access_token"].string == "Access-1" {
                    started.fulfill()
                    for await _ in wait {}
                }
                return first
            }
            return jsonData(["ok": true, "result": [
                "served": true, "attempts": 1, "kind": "sabr", "itag": "313",
                "sabr_video_segment": ["start_ms": 10_000, "end_ms": 15_000],
                "sabr_file_segment": ["itag": "313", "start_ms": 10_000, "end_ms": 15_000],
            ]])
        }
        let client = TVClientCore(configuration: configuration, store: world.store, environment: environment)
        let original = Task { try await client.playback(videoID: "v1", startingAt: 11) }
        await fulfillment(of: [started], timeout: 3)
        _ = try await client.playback(videoID: "v2", startingAt: 22)
        // Join on the actor before the released player can resume there.
        func join(_ client: isolated TVClientCore) async throws -> YouTubeTVPlayback {
            release.finish()
            return try await client.playback(videoID: "v1", startingAt: 33, onFailure: { _ in })
        }
        let joined = try await join(client)
        var result = try await original.value
        XCTAssertEqual(result.sabrVideoSegment, files ? nil : 10..<15)
        XCTAssertEqual(result.sabrFileSegment, files ? 10..<15 : nil)
        XCTAssertNil(joined.sabrVideoSegment)
        XCTAssertNil(joined.sabrFileSegment)
        XCTAssertNotEqual(joined, result)
        result.sabrVideoSegment = nil
        result.sabrFileSegment = nil
        XCTAssertEqual(joined, result)
        let cached = try await client.playback(videoID: "v1", startingAt: 11)
        XCTAssertNil(cached.sabrVideoSegment)
        XCTAssertNil(cached.sabrFileSegment)
        try await client.selectAccount(YouTubeTVAccount(id: "another", name: "Other"))
        await client.prepare(videoID: "v1")
        let prepared = try await client.playback(videoID: "v1", startingAt: 55)
        XCTAssertEqual(prepared.authorizedAccountID, "another")
        XCTAssertNil(prepared.sabrVideoSegment)
        XCTAssertNil(prepared.sabrFileSegment)
        let requests = calls.withLock { $0 }.map(JSON.init(data:))
        XCTAssertEqual(requests.compactMap { $0["type"].string }, ["player", "player", "probe", "probe", "player", "probe"])
        let probes = requests.filter { $0["type"].string == "probe" }
        XCTAssertEqual(probes.map { $0["playback"]["video_id"].string }, ["v2", "v1", "v1"])
        XCTAssertEqual(probes.map { $0["sabr_start_ms"].int }, [22_000, files ? nil : 11_000, nil])
        XCTAssertEqual(probes.map { $0["sabr_file_start_ms"].int }, [nil, files ? 11_000 : nil, nil])
    }

    func testResumeHintDefaultsToExistingClientFailureReporting() async {
        struct IndependentClient: YouTubeTVPlaybackClient {
            func playback(videoID: String) async throws -> YouTubeTVPlayback {
                throw YouTubeTVError.streamsUnavailable
            }
            func prepare(videoID: String) async {}
        }
        let client: any YouTubeTVPlaybackClient = IndependentClient()
        let reports = OSAllocatedUnfairLock(initialState: [YouTubeTVPlaybackFailure.Category]())
        await assertFails(with: .streamsUnavailable) {
            _ = try await client.playback(videoID: "v1", startingAt: 10) { report in
                reports.withLock { $0.append(report.category) }
            }
        }
        XCTAssertEqual(reports.withLock { $0 }, [.noStreams])
    }

    private let startupVideo = URL(string: "http://127.0.0.1:54321/session/files/0")!
    private let startupAudio = URL(string: "http://127.0.0.1:54321/session/files/1")!

    private var startupAnswer: Data {
        sabrAnswer(files: [
            ["itag": 313, "url": startupVideo.absoluteString, "mimeType": "video/webm", "height": 2160],
            ["itag": 140, "url": startupAudio.absoluteString, "mimeType": "audio/mp4"],
        ])
    }

    func testStartupSelectionOnlyProbesMatchingSABRFiles() async throws {
        let video = startupVideo, audio = startupAudio
        let unknown = video.deletingLastPathComponent().appendingPathComponent("2")
        let answer = startupAnswer
        var legacy = player
        legacy["authenticated"] = true
        let fallback = jsonData(["ok": true, "result": legacy])
        let cases: [((URL, URL)?, String?, Any?)] = [
            ((video, audio), "sabr", "313"), ((audio, video), "sabr", "313"),
            ((unknown, audio), "sabr", "313"), ((video, unknown), "sabr", "313"), (nil, "sabr", "313"),
            ((video, audio), "sabr", nil), ((video, audio), "sabr", "137"), ((video, audio), "sabr", 313),
            ((video, audio), "delivery_source", "313"), ((video, audio), nil, "313"),
        ]
        for (selection, kind, itag) in cases {
            let confirmed = selection?.0 == video && selection?.1 == audio && kind == "sabr" && itag as? String == "313"
            var result: [String: Any] = ["served": true, "attempts": 1]
            result["kind"] = kind
            result["itag"] = itag
            result["sabr_file_segment"] = ["itag": "313", "start_ms": 29_000, "end_ms": 31_000]
            let probe = jsonData(["ok": true, "result": result])
            let world = World()
            world.seed()
            let calls = OSAllocatedUnfairLock(initialState: [String]())
            var configuration = world.configuration
            configuration.startupSelection = { playback in
                calls.withLock { $0.append("selection") }
                XCTAssertEqual(playback.formats.first { $0.content == .videoOnly }?.url, video)
                XCTAssertEqual(playback.formats.first { $0.content == .audioOnly }?.url, audio)
                return selection
            }
            var environment = world.environment()
            environment.playbackCall = { data in
                let input = JSON(data: data)
                let type = input["type"].string ?? ""
                calls.withLock { $0.append(type) }
                if input["type"].string == "player" {
                    XCTAssertTrue(input["sabr_startup"].isNull)
                    if input["sabr"].bool == false {
                        XCTAssertEqual(input["signed_in"].bool, true)
                        return fallback
                    }
                    return answer
                }
                if selection?.0 == video, selection?.1 == audio {
                    XCTAssertFalse(input.hasKey("sabr_start_ms"))
                    XCTAssertEqual(input["sabr_file_start_ms"].int, 30_000)
                    XCTAssertEqual(input["sabr_startup"].rawValue as? [String: String], [
                        "video_url": video.absoluteString, "audio_url": audio.absoluteString,
                    ])
                } else {
                    XCTAssertTrue(input["sabr_startup"].isNull)
                    XCTAssertFalse(input.hasKey("sabr_file_start_ms"))
                    XCTAssertEqual(input["sabr_start_ms"].int, 30_000)
                }
                XCTAssertTrue(input["playback"]["formats"].array.isEmpty)
                XCTAssertEqual(input["n"].rawValue as? [String: String], [:])
                return probe
            }
            let client = TVClientCore(configuration: configuration, store: world.store, environment: environment)
            let playback = try await client.playback(videoID: "v1", startingAt: 30)
            XCTAssertEqual(calls.withLock { $0 }, ["player", "selection", "probe"])
            XCTAssertEqual(playback.authorizedAccountID, "page:jane")
            XCTAssertNotNil(playback.watchTracking)
            XCTAssertEqual(playback.primedFiles?.video, confirmed ? video : nil)
            XCTAssertEqual(playback.primedFiles?.audio, confirmed ? audio : nil)
            XCTAssertEqual(playback.sabrFileSegment, confirmed ? 29..<31 : nil)
            if !confirmed {
                await client.invalidatePlayback(videoID: "v1")
                let retry = try await client.playback(videoID: "v1")
                XCTAssertNil(retry.primedFiles)
                XCTAssertNil(retry.sabrFileSegment)
                XCTAssertEqual(retry.formats.map(\.id), ["18"])
                XCTAssertEqual(calls.withLock { $0 }, ["player", "selection", "probe", "player"])
            }
        }
    }

    /// The initial request allowed anonymous playback but served the account's files.
    private func primedClient(
        _ world: World, refreshProbe: @escaping @Sendable () async throws -> Data? = { nil }
    ) async throws -> (TVClientCore, OSAllocatedUnfairLock<[String]>) {
        world.seed()
        var configuration = world.configuration
        configuration.playbackAccountPolicy = .anonymousFirst
        configuration.startupSelection = { [startupVideo, startupAudio] _ in (startupVideo, startupAudio) }
        let answer = startupAnswer
        let served = jsonData(["ok": true, "result": ["served": true, "attempts": 1, "kind": "sabr", "itag": "313"]])
        var legacy = player
        legacy["authenticated"] = true
        let fallback = jsonData(["ok": true, "result": legacy])
        let routes = OSAllocatedUnfairLock(initialState: [String]())
        var environment = world.environment()
        environment.playbackCall = { data in
            let request = JSON(data: data)
            if request["type"].string == "probe" {
                XCTAssertNotNil(request["sabr_startup"]["video_url"].string)
                if routes.withLock({ $0.last }) == "refresh", let result = try await refreshProbe() { return result }
                return served
            }
            XCTAssertEqual(request["credential"]["access_token"].string, "Access-1")
            let direct = request["sabr"].bool == false
            let standard = request["anonymous_first"].bool == true
            XCTAssertEqual(request["signed_in"].bool, standard ? nil : true)
            if !direct { XCTAssertEqual(request["sabr"].string, "host") }
            routes.withLock { $0.append(standard ? "standard" : direct ? "legacy" : "refresh") }
            return direct ? fallback : answer
        }
        let client = TVClientCore(configuration: configuration, store: world.store, environment: environment)
        let initial = try await client.playback(videoID: "v1")
        XCTAssertEqual(initial.primedFiles?.video, startupVideo)
        XCTAssertEqual(initial.primedFiles?.audio, startupAudio)
        await client.invalidatePlayback(videoID: "v1")
        return (client, routes)
    }

    func testPrimedAccountDeliveryRefreshesOnceBeforeLegacy() async throws {
        let (client, routes) = try await primedClient(World())
        let fresh = try await client.playback(videoID: "v1")
        XCTAssertEqual(fresh.primedFiles?.video, startupVideo)
        XCTAssertEqual(fresh.primedFiles?.audio, startupAudio)
        await client.invalidatePlayback(videoID: "v1")
        let legacy = try await client.playback(videoID: "v1")
        XCTAssertNil(legacy.primedFiles)
        XCTAssertEqual(legacy.formats.map(\.id), ["18"])
        await client.invalidatePlayback(videoID: "v1")
        _ = try await client.playback(videoID: "v1")
        XCTAssertEqual(routes.withLock { $0 }, ["standard", "refresh", "legacy", "standard"])
    }

    private let cachedManifest = "http://127.0.0.1:54321/d/video/master.m3u8"
    private let cachedVideo = URL(string: "http://127.0.0.1:54321/d/video/files/0")!
    private let cachedAudio = URL(string: "http://127.0.0.1:54321/d/video/files/1")!
    private var cachedFiles: [[String: Any]] {
        [
            ["itag": 313, "url": cachedVideo.absoluteString, "mimeType": "video/webm", "height": 2160],
            ["itag": 140, "url": cachedAudio.absoluteString, "mimeType": "audio/mp4"],
        ]
    }

    func testSABRVideoSegmentUsesEachCachedPositionWithoutAnotherProbe() async throws {
        try await checkCachedPositions(files: false)
    }

    func testSABRFileSegmentUsesEachCachedPositionWithoutAnotherProbe() async throws {
        try await checkCachedPositions(files: true)
    }

    private func checkCachedPositions(files: Bool) async throws {
        let world = World()
        world.seed()
        let address = cachedManifest, video = cachedVideo, audio = cachedAudio
        let answer = sabrAnswer(files: files ? cachedFiles : nil, url: address)
        let key = files ? "sabr_file_start_ms" : "sabr_start_ms"
        var configuration = world.configuration
        let selections = OSAllocatedUnfairLock(initialState: 0)
        if files {
            configuration.startupSelection = { _ in
                selections.withLock { $0 += 1 }
                return (video, audio)
            }
        }
        let requests = OSAllocatedUnfairLock(initialState: [Data]())
        var environment = world.environment()
        environment.playbackCall = { data in
            requests.withLock { $0.append(data) }
            let request = JSON(data: data)
            XCTAssertFalse(request.hasKey(files ? "sabr_start_ms" : "sabr_file_start_ms"))
            XCTAssertFalse(request["playback"].hasKey(key))
            if request["type"].string == "player" {
                XCTAssertFalse(request.hasKey("sabr_startup"))
                return answer
            }
            let needsFiles = files && (request["type"].string == "probe" || request.hasKey(key))
            XCTAssertEqual(request.hasKey("sabr_startup"), needsFiles)
            if needsFiles {
                XCTAssertEqual(request["sabr_startup"].rawValue as? [String: String], [
                    "video_url": video.absoluteString, "audio_url": audio.absoluteString,
                ])
            }
            var result: [String: Any]
            if request["type"].string == "probe" {
                result = ["served": true, "attempts": 1, "kind": "sabr", "itag": "313"]
            } else {
                XCTAssertEqual(request["type"].string, "delivery_status")
                XCTAssertEqual(request["url"].string, address)
                XCTAssertFalse(request.hasKey("credential"))
                XCTAssertEqual(request["video_id"].string, request.hasKey(key) ? "v1" : nil)
                result = ["valid": true]
            }
            let segment: [String: Any]?
            switch request[key].rawValue as? Int {
            case 12_345: segment = ["start_ms": 10_125, "end_ms": 15_750]
            case 52_000: segment = ["start_ms": 52_000, "end_ms": 57_000]
            case 199_000: segment = ["start_ms": 197_500, "end_ms": 200_250]
            case nil: segment = ["start_ms": 0, "end_ms": 5_000]
            default: segment = nil
            }
            result["sabr_video_segment"] = segment
            result["sabr_file_segment"] = segment?.merging(["itag": "313"]) { _, new in new }
            return jsonData(["ok": true, "result": result])
        }
        let client = TVClientCore(configuration: configuration, store: world.store, environment: environment)
        let cases: [(TimeInterval, Range<TimeInterval>?)] = [
            (12.3459, 10.125..<15.75), (52, 52..<57), (199, 197.5..<200.25),
            (13, nil), (0.5, nil), (.nan, nil), (199.5, nil),
        ]
        for (seconds, expected) in cases {
            let playback = try await client.playback(videoID: "v1", startingAt: seconds)
            XCTAssertEqual(playback.sabrVideoSegment, files ? nil : expected)
            XCTAssertEqual(playback.sabrFileSegment, files ? expected : nil)
        }
        let unhinted = try await client.playback(videoID: "v1")
        XCTAssertNil(unhinted.sabrVideoSegment)
        XCTAssertNil(unhinted.sabrFileSegment)
        XCTAssertEqual(selections.withLock { $0 }, files ? 1 : 0)
        let calls = requests.withLock { $0 }.map(JSON.init(data:))
        XCTAssertEqual(calls.compactMap { $0["type"].string },
                       ["player", "probe"] + Array(repeating: "delivery_status", count: cases.count))
        XCTAssertEqual(calls.map { $0[key].int }, [nil, 12_345, 52_000, 199_000, 13_000, nil, nil, nil, nil])
    }

    func testSABRVideoSegmentExcludesGuestLiveDirectAndSelectedFilesEvenWhenCached() async throws {
        enum Delivery: CaseIterable { case guest, live, direct, files, guestFiles, liveFiles, unknownDuration }
        let address = cachedManifest, video = cachedVideo, audio = cachedAudio
        for delivery in Delivery.allCases {
            let world = World()
            var configuration = world.configuration
            let files = [.files, .guestFiles, .liveFiles, .unknownDuration].contains(delivery)
            if files { configuration.startupSelection = { _ in (video, audio) } }
            if delivery != .guest && delivery != .guestFiles { world.seed() }
            let answer: Data
            switch delivery {
            case .guest, .guestFiles:
                configuration.preferAnonymousSABR = true
                answer = sabrAnswer(authenticated: false, files: files ? cachedFiles : nil, url: address)
            case .live, .liveFiles:
                answer = sabrAnswer(files: files ? cachedFiles : nil,
                                    details: ["videoId": "v1", "lengthSeconds": "200", "isLive": true], url: address)
            case .unknownDuration:
                answer = sabrAnswer(files: cachedFiles, details: ["videoId": "v1"], url: address)
            case .direct:
                var direct = player
                direct["authenticated"] = true
                direct["streamingData"] = ["hlsManifestUrl": address]
                answer = jsonData(["ok": true, "result": direct])
            case .files:
                answer = sabrAnswer(files: cachedFiles, url: address)
            }
            let calls = OSAllocatedUnfairLock(initialState: [String]())
            var environment = world.environment()
            environment.playbackCall = { data in
                let request = JSON(data: data)
                let type = try XCTUnwrap(request["type"].string)
                calls.withLock { $0.append(type) }
                XCTAssertFalse(request.hasKey("sabr_start_ms"))
                XCTAssertEqual(request.hasKey("sabr_file_start_ms"), type == "probe" && delivery == .files)
                XCTAssertEqual(request.hasKey("sabr_startup"), type == "probe" && files)
                if type == "player" { return answer }
                if type == "delivery_status" { XCTAssertFalse(request.hasKey("video_id")) }
                var result: [String: Any] = [
                    "served": true, "attempts": 1, "valid": true, "sabr_video_segment": ["start_ms": 8_000, "end_ms": 12_000],
                    "sabr_file_segment": ["itag": "313", "start_ms": 8_000, "end_ms": 12_000],
                ]
                // A selected pair without a confirmed itag is still a file request.
                if delivery != .files {
                    result["kind"] = "sabr"
                    result["itag"] = "313"
                }
                return jsonData(["ok": true, "result": result])
            }
            let client = TVClientCore(configuration: configuration, store: world.store, environment: environment)
            for _ in 0..<2 {
                let playback = try await client.playback(videoID: "v1", startingAt: 10)
                XCTAssertNil(playback.sabrVideoSegment)
                XCTAssertNil(playback.sabrFileSegment)
            }
            let expected = delivery == .direct ? ["player", "delivery_status"] : ["player", "probe", "delivery_status"]
            XCTAssertEqual(calls.withLock { $0 }, expected)
        }
    }

    func testMalformedOrMissingSABRVideoSegmentNeverInvalidatesMedia() async throws {
        try await checkMalformedSegments(files: false)
    }

    func testMalformedOrMissingSABRFileSegmentNeverInvalidatesMedia() async throws {
        try await checkMalformedSegments(files: true)
    }

    private func checkMalformedSegments(files: Bool) async throws {
        let answer = sabrAnswer(files: files ? cachedFiles : nil, url: cachedManifest)
        var malformed: [Any?] = [
            nil, NSNull(), "unavailable", [10, 12], ["start_ms": 0],
            ["start_ms": "9000", "end_ms": 12_000], ["start_ms": false, "end_ms": 12_000],
            ["start_ms": 9_000.5, "end_ms": 12_000], ["start_ms": -1, "end_ms": 12_000],
            ["start_ms": 10_001, "end_ms": 12_000], ["start_ms": 9_000, "end_ms": 10_000],
            ["start_ms": 9_000, "end_ms": 8_000], ["start_ms": 9_000, "end_ms": 201_001],
            ["start_ms": 9_000, "end_ms": Int.max],
        ]
        if files {
            malformed = malformed.map { value in
                guard var segment = value as? [String: Any] else { return value }
                segment["itag"] = "313"
                return segment
            }
            malformed += [
                ["start_ms": 9_000, "end_ms": 12_000],
                ["itag": "137", "start_ms": 9_000, "end_ms": 12_000],
                ["itag": 313, "start_ms": 9_000, "end_ms": 12_000],
            ]
        }
        for segment in malformed {
            let world = World()
            world.seed()
            var configuration = world.configuration
            if files { configuration.startupSelection = { [cachedVideo, cachedAudio] _ in (cachedVideo, cachedAudio) } }
            var result: [String: Any] = ["served": true, "attempts": 1, "valid": true, "kind": "sabr", "itag": "313"]
            result[files ? "sabr_file_segment" : "sabr_video_segment"] = segment
            let reply = jsonData(["ok": true, "result": result])
            let calls = OSAllocatedUnfairLock(initialState: [String]())
            var environment = world.environment()
            environment.playbackCall = { data in
                let type = try XCTUnwrap(JSON(data: data)["type"].string)
                calls.withLock { $0.append(type) }
                return type == "player" ? answer : reply
            }
            let client = TVClientCore(configuration: configuration, store: world.store, environment: environment)
            for _ in 0..<2 {
                let playback = try await client.playback(videoID: "v1", startingAt: 10)
                XCTAssertNil(playback.sabrVideoSegment)
                XCTAssertNil(playback.sabrFileSegment)
                XCTAssertEqual(playback.primedFiles?.video, files ? cachedVideo : nil)
            }
            XCTAssertEqual(calls.withLock { $0 }, ["player", "probe", "delivery_status"])
        }
    }

    func testCachedDeliveryChecksOnlyTheLocalListenerAndReplacesALostPortOnce() async throws {
        let world = World()
        world.seed()
        var configuration = world.configuration
        configuration.playbackAccountPolicy = .anonymousFirst
        let address = "http://127.0.0.1:54321/d/old/master.m3u8"
        let old = sabrAnswer(url: address)
        let fresh = sabrAnswer(url: "http://127.0.0.1:54322/d/new/master.m3u8")
        let served = jsonData(["ok": true, "result": ["served": true, "attempts": 1, "kind": "sabr"]])
        let commands = OSAllocatedUnfairLock(initialState: [String]())
        var environment = world.environment()
        environment.playbackCall = { data in
            let request = JSON(data: data)
            let type = request["type"].string ?? ""
            let count = commands.withLock { log in
                log.append(type)
                return log.filter { $0 == type }.count
            }
            switch type {
            case "delivery_status":
                XCTAssertEqual(request["url"].string, address)
                XCTAssertTrue(request["credential"].isNull)
                XCTAssertFalse(request.hasKey("video_id"))
                XCTAssertFalse(request.hasKey("sabr_start_ms"))
                return jsonData(["ok": true, "result": ["valid": count == 1]])
            case "player":
                if count == 1 { return old }
                XCTAssertEqual(request["signed_in"].bool, true)
                XCTAssertEqual(request["sabr"].string, "host")
                XCTAssertEqual(request["credential"]["access_token"].string, "Access-1")
                return fresh
            default:
                XCTAssertEqual(type, "probe")
                return served
            }
        }
        let client = TVClientCore(configuration: configuration, store: world.store, environment: environment)
        let first = try await client.playback(videoID: "v1")
        await client.prepare(videoID: "v1")
        let kept = try await client.playback(videoID: "v1")
        XCTAssertEqual(kept.hlsManifest?.url, first.hlsManifest?.url)
        let replaced = try await client.playback(videoID: "v1")
        XCTAssertEqual(replaced.hlsManifest?.url.port, 54322)
        XCTAssertEqual(commands.withLock { $0 }, ["player", "probe", "delivery_status", "delivery_status", "player", "probe"])
    }

    func testFreshAccountProbeCannotRetryRefusalsOrCancellation() async throws {
        for status in [401, 403, 407, 429, nil] {
            let (client, routes) = try await primedClient(World()) {
                guard let status else { throw CancellationError() }
                return jsonData(["ok": true, "result": ["served": false, "attempts": 1, "status": status]])
            }
            do {
                _ = try await client.playback(videoID: "v1")
                XCTFail("Failed refresh returned playback")
            } catch is CancellationError {
                XCTAssertNil(status)
            } catch {
                XCTAssertNotNil(status)
                XCTAssertEqual(error as? YouTubeTVError, .streamsUnavailable)
            }
            XCTAssertEqual(routes.withLock { $0 }, ["standard", "refresh"])
        }
    }

    func testPrimedRetryRequiresItsOriginalAccount() async throws {
        let world = World()
        let (missing, requests) = try await primedClient(world)
        world.store.deleteSession(accountID: "page:jane")
        await assertFails(with: .notSignedIn) { _ = try await missing.playback(videoID: "v1") }
        XCTAssertEqual(requests.withLock { $0 }, ["standard"])

        let started = expectation(description: "Refresh probe")
        let (wait, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let switching = World()
        switching.seed(accountID: "other", active: false)
        let (client, routes) = try await primedClient(switching) {
            started.fulfill()
            for await _ in wait {}
            return nil
        }
        let retry = Task { try await client.playback(videoID: "v1") }
        await fulfillment(of: [started], timeout: 3)
        try await client.selectAccount(YouTubeTVAccount(id: "other", name: "Other"))
        try await client.selectAccount(YouTubeTVAccount(id: "page:jane", name: "Jane"))
        release.finish()
        await assertFails(with: .notSignedIn) { _ = try await retry.value }
        XCTAssertEqual(routes.withLock { $0 }, ["standard", "refresh"])
    }

    func testInterruptedSABRStartupReusesTheSignedDeliveryAndSelection() async throws {
        for (files, code) in [(false, "invalid_response"), (false, "network"), (true, "network"), (true, "invalid_response")] {
            let world = World()
            world.seed()
            let answer = files ? startupAnswer : sabrAnswer()
            let video = startupVideo, audio = startupAudio
            let category = code == "network" ? "transport" : "invalidResponse"
            let calls = OSAllocatedUnfairLock(initialState: [String]())
            let log = OSAllocatedUnfairLock(initialState: [String]())
            var configuration = world.configuration
            configuration.startupSelection = { _ in
                calls.withLock { $0.append("selection") }
                return files ? (video, audio) : nil
            }
            var environment = world.environment().diagnostic { line in log.withLock { $0.append(line) } }
            environment.playbackCall = { data in
                let request = JSON(data: data)
                let type = try XCTUnwrap(request["type"].string)
                let count = calls.withLock { list in
                    list.append(type)
                    return list.count
                }
                if type == "player" {
                    XCTAssertEqual(request["signed_in"].bool, true)
                    XCTAssertEqual(request["sabr"].string, "host")
                    return answer
                }
                XCTAssertEqual(type, "probe")
                XCTAssertEqual(request["playback"]["hls_manifest_url"].string, "http://127.0.0.1:54321/session/master.m3u8")
                XCTAssertEqual(request["sabr_startup"]["video_url"].string, files ? video.absoluteString : nil)
                XCTAssertEqual(request["sabr_startup"]["audio_url"].string, files ? audio.absoluteString : nil)
                let useHint = !files && (count == 3 || code == "network")
                XCTAssertEqual(request.hasKey("sabr_start_ms"), useHint)
                XCTAssertEqual(request["sabr_start_ms"].int, useHint ? 42_125 : nil)
                let fileHint = files && (count == 3 || code == "network")
                XCTAssertEqual(request["sabr_file_start_ms"].int, fileHint ? 42_125 : nil)
                XCTAssertEqual(request["n"].rawValue as? [String: String], [:])
                XCTAssertEqual(request["timeout_ms"].int, count == 3 ? 25_000 : 1_500)
                XCTAssertEqual(request["retry_ms"].int, count == 3 ? 20_000 : 0)
                if count == 3 {
                    return jsonData(["ok": false, "error": ["code": code, "message": "private-marker"]])
                }
                return jsonData(["ok": true, "result": [
                    "served": true, "attempts": 1, "kind": "sabr", "itag": files ? "313" : "137",
                    "sabr_video_segment": ["start_ms": 42_000, "end_ms": 47_000],
                    "sabr_file_segment": ["itag": "313", "start_ms": 42_000, "end_ms": 47_000],
                ]])
            }
            let client = TVClientCore(configuration: configuration, store: world.store, environment: environment)
            let result = try await client.playback(videoID: "v1", startingAt: 42.125) { _ in
                XCTFail("Recovery is not a terminal failure")
            }
            XCTAssertEqual(result.primedFiles?.video, files ? video : nil)
            XCTAssertEqual(result.primedFiles?.audio, files ? audio : nil)
            XCTAssertEqual(result.sabrVideoSegment, !files && code == "network" ? 42..<47 : nil)
            XCTAssertEqual(result.sabrFileSegment, files && code == "network" ? 42..<47 : nil)
            XCTAssertEqual(result.authorizedAccountID, "page:jane")
            XCTAssertNotNil(result.watchTracking)
            XCTAssertEqual(calls.withLock { $0 }, ["player", "selection", "probe", "probe"])
            XCTAssertTrue(log.withLock { $0.contains("SABR probe failed: \(category) \(code) 0") })
            XCTAssertFalse(log.withLock { $0.contains { $0.contains("private-marker") } })
        }
    }

    func testRepeatedSABRTransportLossUsesOnlyOneRetryBeforeSignedFallback() async throws {
        let world = World()
        world.seed()
        let answer = sabrAnswer()
        var legacy = player
        legacy["authenticated"] = true
        let fallback = jsonData(["ok": true, "result": legacy])
        let calls = OSAllocatedUnfairLock(initialState: [String]())
        var environment = world.environment()
        environment.playbackCall = { data in
            let request = JSON(data: data)
            if request["type"].string == "probe" {
                calls.withLock { $0.append("probe") }
                return jsonData(["ok": false, "error": ["code": "network"]])
            }
            XCTAssertEqual(request["signed_in"].bool, true)
            XCTAssertEqual(request["credential"]["access_token"].string, "Access-1")
            let direct = request["sabr"].bool == false
            calls.withLock { $0.append(direct ? "direct" : "sabr") }
            return direct ? fallback : answer
        }
        let client = TVClientCore(configuration: world.configuration, store: world.store, environment: environment)
        let playback = try await client.playback(videoID: "v1")
        XCTAssertEqual(calls.withLock { $0 }, ["sabr", "probe", "probe", "direct"])
        XCTAssertEqual(playback.authorizedAccountID, "page:jane")
        XCTAssertNil(playback.primedFiles)
    }

    func testStalledReconnectCannotHoldTheRetryOrReplaceItsFallback() async throws {
        // Like a blocking network call, this task ignores cancellation of its waiter.
        let (wait, release) = AsyncStream<Void>.makeStream()
        let stalled = Task.detached { for await _ in wait {} }
        let failsafe = Task {
            try await Task.sleep(for: .seconds(5))
            release.finish()
        }
        defer {
            release.finish()
            failsafe.cancel()
        }
        let finished = expectation(description: "Late media response")
        let probes = OSAllocatedUnfairLock(initialState: 0)
        let (client, routes) = try await primedClient(World()) {
            let first = probes.withLock { count in count += 1; return count == 1 }
            if first { return jsonData(["ok": false, "error": ["code": "network"]]) }
            await stalled.value
            finished.fulfill()
            return nil
        }
        let start = ContinuousClock.now
        let result = try await client.playback(videoID: "v1")
        let elapsed = start.duration(to: .now)
        XCTAssertGreaterThan(elapsed, .seconds(1))
        XCTAssertLessThan(elapsed, .seconds(3))
        XCTAssertEqual(result.authorizedAccountID, "page:jane")
        XCTAssertNil(result.primedFiles)
        release.finish()
        await fulfillment(of: [finished], timeout: 1)
        let cached = try await client.playback(videoID: "v1")
        XCTAssertEqual(cached.formats.map(\.id), ["18"])
        XCTAssertNil(cached.primedFiles)
        XCTAssertEqual(probes.withLock { $0 }, 2)
        XCTAssertEqual(routes.withLock { $0 }, ["standard", "refresh", "legacy"])
    }

    func testInterruptedSABRDoesNotRetryAfterInvalidationOrAccountChange() async throws {
        for switchAccount in [false, true] {
            let world = World()
            world.seed(accountID: "other", active: false)
            let started = expectation(description: "First media request")
            let (wait, release) = AsyncStream<Void>.makeStream()
            let probes = OSAllocatedUnfairLock(initialState: 0)
            let (client, routes) = try await primedClient(world) {
                probes.withLock { $0 += 1 }
                started.fulfill()
                for await _ in wait {}
                return jsonData(["ok": false, "error": ["code": "network"]])
            }
            let attempt = Task { try await client.playback(videoID: "v1") }
            await fulfillment(of: [started], timeout: 3)
            if switchAccount {
                try await client.selectAccount(YouTubeTVAccount(id: "other", name: "Other"))
                try await client.selectAccount(YouTubeTVAccount(id: "page:jane", name: "Jane"))
            } else {
                await client.invalidatePlayback(videoID: "v1")
            }
            release.finish()
            do {
                _ = try await attempt.value
                XCTFail("A detached delivery cannot be returned")
            } catch is CancellationError {
                XCTAssertFalse(switchAccount)
            } catch {
                XCTAssertTrue(switchAccount)
                XCTAssertEqual(error as? YouTubeTVError, .notSignedIn)
            }
            XCTAssertEqual(probes.withLock { $0 }, 1)
            XCTAssertEqual(routes.withLock { $0 }, ["standard", "refresh"])
        }
    }

    func testInvalidatingAnInFlightSABRRetryStopsWaitingWithoutFallback() async throws {
        let started = expectation(description: "Blocked reconnect")
        let (wait, release) = AsyncStream<Void>.makeStream()
        let stalled = Task.detached { for await _ in wait {} }
        defer { release.finish() }
        let probes = OSAllocatedUnfairLock(initialState: 0)
        let (client, routes) = try await primedClient(World()) {
            let first = probes.withLock { count in count += 1; return count == 1 }
            if first { return jsonData(["ok": false, "error": ["code": "network"]]) }
            started.fulfill()
            await stalled.value
            return nil
        }
        let attempt = Task { try await client.playback(videoID: "v1") }
        await fulfillment(of: [started], timeout: 3)
        let start = ContinuousClock.now
        await client.invalidatePlayback(videoID: "v1")
        do {
            _ = try await attempt.value
            XCTFail("The shared delivery was invalidated")
        } catch is CancellationError {}
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))
        XCTAssertEqual(probes.withLock { $0 }, 2)
        XCTAssertEqual(routes.withLock { $0 }, ["standard", "refresh"])
    }

    func testSABRCoreStatusSurvivesErrorMappingAndPreventsRetryOrFallback() async throws {
        let answer = sabrAnswer()
        for (code, status) in [("network", 401), ("invalid_response", 403), ("request_failed", 403),
                               ("request_failed", 407), ("network", 429)] {
            let world = World()
            world.seed()
            let calls = OSAllocatedUnfairLock(initialState: [String]())
            var environment = world.environment()
            environment.playbackCall = { data in
                let type = JSON(data: data)["type"].string ?? ""
                calls.withLock { $0.append(type) }
                if type == "player" { return answer }
                return jsonData(["ok": false, "error": ["code": code, "status": status]])
            }
            let client = TVClientCore(configuration: world.configuration, store: world.store, environment: environment)
            let reports = OSAllocatedUnfairLock(initialState: [YouTubeTVPlaybackFailure]())
            let playback = try? await client.playback(videoID: "v1", startingAt: 15) { report in
                reports.withLock { $0.append(report) }
            }
            XCTAssertNil(playback)
            XCTAssertEqual(reports.withLock { $0.map(\.httpStatus) }, [status])
            XCTAssertEqual(reports.withLock { $0.map(\.coreCode?.rawValue) }, [code])
            XCTAssertEqual(calls.withLock { $0 }, ["player", "probe"])
        }
    }

    func testFailedSABRProbeUsesTheSameAccountForLegacyPlayback() async throws {
        let world = World()
        world.seed()
        let answer = sabrAnswer()
        var legacy = player
        legacy["authenticated"] = true
        let fallback = jsonData(["ok": true, "result": legacy])
        let calls = OSAllocatedUnfairLock(initialState: [Data]())
        var environment = world.environment()
        environment.playbackCall = { request in
            let input = JSON(data: request)
            if input["type"].string == "probe" {
                XCTAssertEqual(input["n"].rawValue as? [String: String], [:])
                XCTAssertEqual(input["sabr_start_ms"].int, 21_000)
                return jsonData(["ok": true, "result": ["served": false, "attempts": 1, "status": 503]])
            }
            XCTAssertFalse(input.hasKey("sabr_start_ms"))
            calls.withLock { $0.append(request) }
            if input["sabr"].string == "host" { return answer }
            XCTAssertEqual(input["sabr"].bool, false)
            XCTAssertEqual(input["signed_in"].bool, true)
            return fallback
        }
        let client = TVClientCore(configuration: world.configuration, store: world.store, environment: environment)
        let playback = try await client.playback(videoID: "v1", startingAt: 21)
        XCTAssertEqual(playback.formats.map(\.id), ["18"])
        XCTAssertEqual(playback.authorizedAccountID, "page:jane")
        let credentials = calls.withLock { $0 }.map { JSON(data: $0)["credential"].rawValue as? NSDictionary }
        XCTAssertEqual(credentials.count, 2)
        XCTAssertEqual(credentials.first, credentials.last)
    }

    func testSABRProbeAuthErrorCannotFallBack() async throws {
        let world = World()
        world.seed()
        let answer = sabrAnswer()
        var environment = world.environment()
        environment.playbackCall = { request in
            let input = JSON(data: request)
            if input["type"].string == "player" {
                XCTAssertEqual(input["sabr"].string, "host")
                return answer
            }
            return jsonData(["ok": false, "error": ["code": "auth_required", "status": 400]])
        }
        let client = TVClientCore(configuration: world.configuration, store: world.store, environment: environment)
        await assertFails(with: .notSignedIn) { _ = try await client.playback(videoID: "v1") }
    }

    func testSABRDoesNotRetryCancellationAuthRefusalOrRateLimit() async throws {
        let answer = sabrAnswer()
        for status in [401, 403, 407, 429, -1] {
            let world = World()
            world.seed()
            var environment = world.environment()
            environment.playbackCall = { request in
                let input = JSON(data: request)
                if input["type"].string == "player" {
                    XCTAssertEqual(input["sabr"].string, "host")
                    return answer
                }
                if status == -1 { throw CancellationError() }
                return jsonData(["ok": true, "result": ["served": false, "attempts": 1, "status": status]])
            }
            let client = TVClientCore(configuration: world.configuration, store: world.store, environment: environment)
            do {
                _ = try await client.playback(videoID: "v1")
                XCTFail("A failed probe cannot start playback")
            } catch is CancellationError {
                XCTAssertEqual(status, -1)
            } catch {
                XCTAssertNotEqual(status, -1)
                XCTAssertEqual(error as? YouTubeTVError, .streamsUnavailable)
            }
        }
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

    func testPreparingAnAlreadyServedVideoKeepsItsAnswer() async throws {
        let world = World()
        var other = player
        other["videoDetails"] = ["videoId": "v2", "lengthSeconds": "200"]
        let server = try RustHTTPServer(answers: [200, 200, 200], bodies: [visitor, player, other])
        defer { withExtendedLifetime(server) {} }
        let client = world.coreClient(server)

        let served = try await client.playback(videoID: "v1")
        await client.prepare(videoID: "v1")
        // The next player response belongs to a different selection.
        let next = try await client.playback(videoID: "v2")
        let cached = try await client.playback(videoID: "v1")

        XCTAssertEqual(cached, served)
        XCTAssertEqual(next.videoID, "v2")
        XCTAssertEqual(server.bodies.compactMap { $0["videoId"] as? String }, ["v1", "v2"])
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

    /// Keep the original no-stream diagnostics under test even when Core lacks SABR support.
    private func repeatingEmptyAnswer(_ answer: [String: Any]) -> ClientEnvironment {
        var environment = ClientEnvironment.live
        let response = jsonData(["ok": true, "result": answer.merging(["authenticated": false]) { _, new in new }])
        environment.playbackCall = { data in
            if JSON(data: data)["anonymous_sabr"].bool == true { return response }
            return try await RustCore.player(data)
        }
        return environment
    }

    func testAudioAloneReportsNoPlayableStreamWithoutARejection() async throws {
        var answer = player
        answer["streamingData"] = ["adaptiveFormats": [[
            "itag": 140, "mimeType": "audio/mp4", "url": "https://example.invalid/audio",
        ]]]
        let server = try RustHTTPServer(answers: [200, 200], bodies: [visitor, answer])
        defer { withExtendedLifetime(server) {} }
        let client = World().coreClient(server, environment: repeatingEmptyAnswer(answer))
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
                _ = try await world.coreClient(server, environment: repeatingEmptyAnswer(response)).playback(videoID: "v1") { failure in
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
