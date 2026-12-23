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

    private func deliveryAnswer(origin: URL, includeAV1: Bool = false) throws -> [String: Any] {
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
        if includeAV1 {
            formats.append([
                "itag": 401, "mimeType": "video/mp4; codecs=\"av01.0.12M.08\"",
                "width": 3840, "height": 2160, "fps": 30, "bitrate": 12_000_000,
            ])
        }
        for i in formats.indices {
            formats[i]["url"] = origin.appendingPathComponent("track-\(i)").absoluteString
            formats[i]["initRange"] = ["start": "0", "end": "7"]
            formats[i]["indexRange"] = ["start": "8", "end": "63"]
            formats[i]["contentLength"] = "112"
        }
        streaming["adaptiveFormats"] = formats
        splitPlayer["streamingData"] = streaming
        splitPlayer["playabilityStatus"] = ["status": "OK"]
        splitPlayer["videoDetails"] = [
            "videoId": "v1", "lengthSeconds": "600", "shortDescription": "0:00 Start\n0:20 Middle\n0:40 End",
        ]
        splitPlayer["microformat"] = ["playerMicroformatRenderer": ["publishDate": "2024-01-01T00:00:00Z"]]
        return splitPlayer
    }

    private func deliveryOrigin() throws -> LoopbackHTTPServer {
        // The two sidx entries identify different offsets, lengths and durations in each track.
        let index: [UInt32] = [56, 0x73696478, 0, 1, 1000, 0, 0, 2, 16, 250_000, 0, 32, 350_000, 0]
        let sidx = index.map(\.bigEndian).withUnsafeBytes { Data($0) }
        let tracks: [String: UInt8] = ["/track-0": 1, "/track-1": 2, "/track-2": 3, "/track-3": 4, "/track-4": 5]
        return try LoopbackHTTPServer { path, _ in
            guard let marker = tracks[path] else { return LoopbackHTTPResponse(status: 404) }
            let header = Data(repeating: marker, count: 8) + sidx
            return LoopbackHTTPResponse(body: header + Data(repeating: marker, count: 16) + Data(repeating: marker + 4, count: 32))
        }
    }

    func testCachedDeliveryStillOpensAfterSixteenMorePlaybacks() async throws {
        let media = try deliveryOrigin()
        defer { media.close() }
        var bodies: [[String: Any]] = [["responseContext": ["visitorData": "anonymous-visitor"]]]
        var answer = try deliveryAnswer(origin: media.baseURL, includeAV1: true)
        for id in 1...17 {
            answer["videoDetails"] = ["videoId": "v\(id)", "lengthSeconds": "600"]
            bodies.append(answer)
        }
        let server = try RustHTTPServer(answers: Array(repeating: 200, count: bodies.count), bodies: bodies)
        defer { withExtendedLifetime(server) {} }
        let client = World().coreClient(server, environment: .live)
        let first = try await client.playback(videoID: "v1")
        let url = try first.makeAVAsset().url
        XCTAssertEqual(url.host, "127.0.0.1")
        for id in 2...17 {
            _ = try await client.playback(videoID: "v\(id)")
        }
        let cached = try await client.playback(videoID: "v1")
        XCTAssertEqual(try cached.makeAVAsset().url, url)
        let (data, response) = try await URLSession.shared.data(from: url)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(data.starts(with: "#EXTM3U".utf8))
    }

    func testCoreDeliveryKeepsQualityAndLanguageChoicesOnThePlayerAsset() async throws {
        let media = try deliveryOrigin()
        defer { media.close() }
        let world = World()
        let visitor = ["responseContext": ["visitorData": "anonymous-visitor"]]
        let server = try RustHTTPServer(answers: [200, 200], bodies: [visitor, deliveryAnswer(origin: media.baseURL)])
        defer { withExtendedLifetime(server) {} }
        let client = world.coreClient(server, environment: .live)

        let playback = try await client.playback(videoID: "v1")

        let url = try playback.makeAVAsset().url
        XCTAssertEqual(playback.hlsManifest?.url, url)
        XCTAssertEqual(playback.hlsManifest?.maxHeight, 1080)
        XCTAssertEqual(playback.hlsManifest?.maxFPS, 30)
        XCTAssertNil(playback.playableAsset)
        XCTAssertNil(playback.authorizedAccountID)
        XCTAssertEqual(playback.metadata?.publishedAt?.timeIntervalSince1970, 1_704_067_200)
        XCTAssertEqual(playback.metadata?.formats.map(\.itag), ["137", "140", "136", "140"])
        XCTAssertEqual(playback.chapters.map(\.endSeconds), [20, 40, 600])
        XCTAssertEqual(server.paths.count, 2)

        func fetch(_ target: URL) async throws -> Data {
            guard target.scheme == "http", target.host == "127.0.0.1", target.port == url.port else {
                throw URLError(.badURL)
            }
            let (data, response) = try await URLSession.shared.data(from: target)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            return data
        }
        let master = String(decoding: try await fetch(url), as: UTF8.self).split(separator: "\n")
        let audio = master.filter { $0.hasPrefix("#EXT-X-MEDIA:") && $0.contains("TYPE=AUDIO") }
        XCTAssertEqual(audio.count, 2)
        XCTAssertEqual(audio.filter { $0.contains("DEFAULT=YES") }.count, 1)
        let group = try XCTUnwrap(audio.first?.firstMatch(of: /GROUP-ID="([^"]+)"/)?.1)
        var children: [UInt8: URL] = [:]
        for (language, marker) in [("en", UInt8(2)), ("es", 4)] {
            let entry = try XCTUnwrap(audio.first { $0.contains("LANGUAGE=\"\(language)\"") })
            XCTAssertTrue(entry.contains("GROUP-ID=\"\(group)\""))
            let path = try XCTUnwrap(entry.firstMatch(of: /URI="([^"]+)"/)?.1)
            children[marker] = try XCTUnwrap(URL(string: String(path), relativeTo: url))
        }
        for (size, marker) in [("1920x1080", UInt8(1)), ("1280x720", 3)] {
            let i = try XCTUnwrap(master.firstIndex { $0.contains("RESOLUTION=\(size)") })
            XCTAssertTrue(master[i].contains("AUDIO=\"\(group)\""))
            let path = try XCTUnwrap(master.dropFirst(i + 1).first)
            children[marker] = try XCTUnwrap(URL(string: String(path), relativeTo: url))
        }
        for (marker, child) in children {
            let lines = String(decoding: try await fetch(child), as: UTF8.self).split(separator: "\n")
            let map = try XCTUnwrap(lines.first { $0.hasPrefix("#EXT-X-MAP:") })
            let path = try XCTUnwrap(map.firstMatch(of: /URI="([^"]+)"/)?.1)
            let initialization = try await fetch(XCTUnwrap(URL(string: String(path), relativeTo: child)))
            XCTAssertEqual(initialization, Data(repeating: marker, count: 8))
            let paths = lines.filter { !$0.hasPrefix("#") }
            XCTAssertEqual(paths.count, 2)
            for (path, expected) in zip(paths, [Data(repeating: marker, count: 16), Data(repeating: marker + 4, count: 32)]) {
                let segment = try await fetch(XCTUnwrap(URL(string: String(path), relativeTo: child)))
                XCTAssertEqual(segment, expected)
            }
        }
    }

    func testAccountDeliveryRejectsAnUnavailableMediaOrigin() async throws {
        let world = World()
        world.seed()
        let media = try LoopbackHTTPServer { _, _ in LoopbackHTTPResponse(status: 404) }
        defer { media.close() }
        let answer = try deliveryAnswer(origin: media.baseURL, includeAV1: true)
        let server = try RustHTTPServer(answers: [200], bodies: [answer], gatedPlayback: true)
        defer { withExtendedLifetime(server) {} }
        var environment = world.environment()
        environment.probe = RustCore.probe
        let client = world.coreClient(server, environment: environment)
        await assertFails(with: .streamsUnavailable) { _ = try await client.playback(videoID: "v1") }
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
        enum InvalidStream: CaseIterable { case missingDuration, indexAtEOF, overlappingIndex }
        for invalid in InvalidStream.allCases {
            let retry = invalid == .indexAtEOF
            let media = try RustHTTPServer(answers: retry ? [403, 206] : [206])
            defer { withExtendedLifetime(media) {} }
            let base = "http://127.0.0.1:\(media.port)"
            var answer = player
            answer["playabilityStatus"] = ["status": "OK"]
            var streaming = try XCTUnwrap(answer["streamingData"] as? [String: Any])
            var formats = try XCTUnwrap(streaming["adaptiveFormats"] as? [[String: Any]])
            formats[0]["url"] = base + "/video"
            formats[1]["url"] = base + "/audio"
            switch invalid {
            case .missingDuration:
                answer["videoDetails"] = ["videoId": "v1"]
            case .indexAtEOF:
                formats[0]["contentLength"] = "1201" // No media bytes after the index.
            case .overlappingIndex:
                formats[0]["indexRange"] = ["start": "700", "end": "1200"]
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
            XCTAssertEqual(media.paths, retry ? ["/progressive", "/progressive"] : ["/progressive"])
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
