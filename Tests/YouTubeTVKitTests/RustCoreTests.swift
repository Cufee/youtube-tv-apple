import XCTest
@testable import YouTubeTVKit

/// The shipped XCFramework's C ABI, exercised without a network.
final class RustCoreTests: XCTestCase {
    private let player: [String: Any] = [
        "videoDetails": ["videoId": "v1", "lengthSeconds": "600"],
        "streamingData": [
            "formats": [],
            "adaptiveFormats": [[
                "itag": 137, "mimeType": "video/mp4; codecs=\"avc1.640028\"",
                "url": "https://stream.example.invalid/video.mp4",
                "width": 1920, "height": 1080, "fps": 30, "bitrate": 5_000_000,
                "initRange": ["start": "0", "end": "700"],
                "indexRange": ["start": "701", "end": "1200"],
                "contentLength": "50000000",
            ], [
                "itag": 140, "mimeType": "audio/mp4; codecs=\"mp4a.40.2\"",
                "url": "https://stream.example.invalid/audio.mp4",
                "bitrate": 128_000,
                "initRange": ["start": "0", "end": "600"],
                "indexRange": ["start": "601", "end": "900"],
                "contentLength": "10000000",
            ]],
        ],
    ]

    func testPlayerHelpersParseStreamsAndBuildAMaster() async throws {
        let parsed = try RustCore.object(from: try await RustCore.player(jsonData([
            "type": "parse_player", "json": player,
        ])))
        XCTAssertEqual(parsed["video_id"].string, "v1")
        XCTAssertEqual(parsed["formats"].array.count, 2)

        let master = try RustCore.object(from: try await RustCore.player(jsonData([
            "type": "hls_master", "playback": parsed.rawValue ?? [:],
        ])))
        XCTAssertTrue(try XCTUnwrap(master["master"].string).contains("RESOLUTION=1920x1080"))
        let video = try XCTUnwrap(master["media"].array.first { $0["name"].string == "video-137.m3u8" })
        XCTAssertTrue(try XCTUnwrap(video["content"].string).contains("BYTERANGE=\"701@0\""))
    }

    func testControlRejectsAnUnknownOperation() async throws {
        do {
            _ = try RustCore.object(from: try await RustCore.control(jsonData(["type": "not_a_request"])))
            XCTFail("The core accepted an unknown request")
        } catch YouTubeTVError.requestFailed(let status, let message) {
            XCTAssertNil(status)
            XCTAssertTrue(message.contains("Unknown request type"))
        }
    }

    func testErrorCodesPreserveNetworkAndInvalidResponseFailures() throws {
        for (code, expected) in [
            ("network", YouTubeTVError.network("offline")),
            ("invalid_response", YouTubeTVError.invalidResponse),
        ] {
            do {
                _ = try RustCore.object(from: jsonData([
                    "ok": false,
                    "error": ["code": code, "message": "offline"],
                ]))
                XCTFail("Expected \(code) to throw")
            } catch let error as YouTubeTVError {
                XCTAssertEqual(error, expected)
            }
        }
    }

    func testCoreDeliveryKeepsQualityAndLanguageChoicesOnThePlayerAsset() async throws {
        let world = World()
        let visitor = ["responseContext": ["visitorData": "anonymous-visitor"]]
        // One 600-second fragment in each track, immediately after the 44-byte sidx.
        let index: [UInt32] = [44, 0x73696478, 0, 1, 1000, 0, 0, 1, 32, 600_000, 0]
        let bytes = Data(count: 8) + index.map(\.bigEndian).withUnsafeBytes { Data($0) } + Data(count: 32)
        let media = try LoopbackHTTPServer { _, _ in LoopbackHTTPResponse(body: bytes) }
        defer { media.close() }
        var splitPlayer = player
        var streaming = try XCTUnwrap(player["streamingData"] as? [String: Any])
        var formats = try XCTUnwrap(streaming["adaptiveFormats"] as? [[String: Any]])
        var lower = formats[0]
        lower["itag"] = 136
        lower["width"] = 1280
        lower["height"] = 720
        var dubbed = formats[1]
        formats[1]["audioTrack"] = ["id": "en.0", "displayName": "English", "audioIsDefault": true]
        dubbed["audioTrack"] = ["id": "es.1", "displayName": "Spanish"]
        formats += [lower, dubbed]
        for i in formats.indices {
            formats[i]["url"] = media.baseURL.appendingPathComponent("track-\(i)").absoluteString
            formats[i]["initRange"] = ["start": "0", "end": "7"]
            formats[i]["indexRange"] = ["start": "8", "end": "51"]
            formats[i]["contentLength"] = String(bytes.count)
        }
        streaming["adaptiveFormats"] = formats
        splitPlayer["streamingData"] = streaming
        splitPlayer["playabilityStatus"] = ["status": "OK"]
        splitPlayer["videoDetails"] = [
            "videoId": "v1", "lengthSeconds": "600", "shortDescription": "0:00 Start\n0:20 Middle\n0:40 End",
        ]
        splitPlayer["microformat"] = ["playerMicroformatRenderer": ["publishDate": "2024-01-01T00:00:00Z"]]
        let server = try RustHTTPServer(answers: [200, 200], bodies: [visitor, splitPlayer])
        defer { withExtendedLifetime(server) {} }
        let client = world.coreClient(server, environment: .live)

        let playback = try await client.playback(videoID: "v1")

        let url = try XCTUnwrap(playback.hlsManifest?.url)
        XCTAssertEqual(url.scheme, "http")
        XCTAssertEqual(url.host, "127.0.0.1")
        XCTAssertEqual(try playback.makeAVAsset().url, url)
        XCTAssertNil(playback.playableAsset)
        let (data, response) = try await URLSession.shared.data(from: url)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let master = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(master.contains("RESOLUTION=1920x1080"))
        XCTAssertTrue(master.contains("RESOLUTION=1280x720"))
        XCTAssertTrue(master.contains("LANGUAGE=\"en\""))
        XCTAssertTrue(master.contains("LANGUAGE=\"es\""))
        let path = try XCTUnwrap(master.split(separator: "\n").first { !$0.hasPrefix("#") })
        let child = try XCTUnwrap(URL(string: String(path), relativeTo: url))
        let (playlist, _) = try await URLSession.shared.data(from: child)
        XCTAssertTrue(String(decoding: playlist, as: UTF8.self).contains("#EXTINF:600"))
        XCTAssertNil(playback.authorizedAccountID)
        XCTAssertEqual(playback.metadata?.publishedAt?.timeIntervalSince1970, 1_704_067_200)
        XCTAssertEqual(playback.metadata?.formats.map(\.itag), ["137", "140", "136", "140"])
        XCTAssertEqual(playback.chapters.map(\.endSeconds), [20, 40, 600])
        XCTAssertEqual(server.paths.count, 2)
    }

    func testUnusableAdaptiveAddressesCannotProduceAPlayableAsset() async throws {
        let media = try RustHTTPServer(answers: [206])
        defer { withExtendedLifetime(media) {} }
        let base = "http://127.0.0.1:\(media.port)"
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        for (index, address) in [(0, missing.absoluteString), (1, "relative/audio"), (0, "invalid://host/video")] {
            var answer = player
            answer["playabilityStatus"] = ["status": "OK"]
            var streaming = try XCTUnwrap(answer["streamingData"] as? [String: Any])
            var formats = try XCTUnwrap(streaming["adaptiveFormats"] as? [[String: Any]])
            formats[0]["url"] = base + "/video"
            formats[1]["url"] = base + "/audio"
            formats[index]["url"] = address
            streaming["adaptiveFormats"] = formats
            answer["streamingData"] = streaming
            var fallback = answer
            streaming["formats"] = [["itag": 18, "url": base + "/progressive", "mimeType": "video/mp4"]]
            fallback["streamingData"] = streaming
            let visitor = ["responseContext": ["visitorData": "anonymous-visitor"]]
            let server = try RustHTTPServer(answers: [200, 200, 200], bodies: [visitor, answer, fallback])
            defer { withExtendedLifetime(server) {} }
            let client = World().coreClient(server, environment: .live)
            await assertFails(with: .streamsUnavailable) { _ = try await client.playback(videoID: "v1") }
            let playback = try await client.playback(videoID: "v1")
            XCTAssertNil(playback.playableAsset)
            XCTAssertEqual(playback.directAssetURL?.path, "/progressive")
            XCTAssertTrue(media.paths.isEmpty)
        }
    }

    func testIneligibleGeneratedHLSKeepsProgressivePlayback() async throws {
        for missingDuration in [true, false] {
            let media = try RustHTTPServer(answers: [403, 206])
            defer { withExtendedLifetime(media) {} }
            let base = "http://127.0.0.1:\(media.port)"
            var answer = player
            answer["playabilityStatus"] = ["status": "OK"]
            var streaming = try XCTUnwrap(answer["streamingData"] as? [String: Any])
            var formats = try XCTUnwrap(streaming["adaptiveFormats"] as? [[String: Any]])
            formats[0]["url"] = base + "/video"
            formats[1]["url"] = base + "/audio"
            if missingDuration {
                answer["videoDetails"] = ["videoId": "v1"]
            } else {
                formats[0]["contentLength"] = "1201" // No media bytes after the index.
            }
            streaming["adaptiveFormats"] = formats
            streaming["formats"] = [["itag": 18, "url": base + "/progressive", "mimeType": "video/mp4"]]
            answer["streamingData"] = streaming
            let visitor = ["responseContext": ["visitorData": "anonymous-visitor"]]
            let server = try RustHTTPServer(answers: [200, 200], bodies: [visitor, answer])
            defer { withExtendedLifetime(server) {} }
            let playback = try await World().coreClient(server, environment: .live).playback(videoID: "v1")
            XCTAssertNil(playback.hlsManifest)
            XCTAssertNil(playback.playableAsset)
            XCTAssertTrue(media.paths.isEmpty)
            let probe = try await RustCore.probe(playback)
            XCTAssertTrue(probe.served)
            XCTAssertEqual(media.paths, ["/progressive", "/progressive"])
        }
    }

    func testA401WatchReportIsRenewedAndRetriedInControl() async throws {
        let world = World()
        world.seed()
        let server = try RustHTTPServer(answers: [401, 204])
        defer { withExtendedLifetime(server) {} }
        world.transport.stub(path: "o/oauth2/token") { _ in jsonData([
            "access_token": "Access-2", "refresh_token": "Refresh-2", "expires_in": 3600,
        ]) }
        let client = world.coreClient(server)
        let tracking = YouTubeTVWatchTracking(videoID: "v1", eventID: "e", visitorMonitoring: "v", origin: "o")

        try await client.report(YouTubeTVWatchPing(
            tracking: tracking, playbackNonce: "nonce", durationSeconds: 100,
            kind: .started(atSeconds: 0)
        ), accountID: "page:jane")

        XCTAssertEqual(world.store.loadSession(accountID: "page:jane")?.accessToken, "Access-2")
        XCTAssertEqual(world.transport.requests.compactMap { $0.url?.absoluteString }, ["https://auth.test/o/oauth2/token"])
        XCTAssertEqual(server.authorizations, ["Bearer Access-1", "Bearer Access-2"])
    }
}
