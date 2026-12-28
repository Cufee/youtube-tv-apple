import XCTest
import VideoToolbox
@testable import YouTubeTVKit

final class ServedHLSTests: XCTestCase {
    func testSeparate2160pStreamsAreServedAsHLSOverHTTP() async throws {
        let video = YouTubeTVStreamFormat(
            id: "401", url: URL(string: "https://stream.example.invalid/2160.mp4")!,
            content: .videoOnly, mimeType: "video/mp4; codecs=\"avc1.640028\"",
            width: 3840, height: 2160, bitrate: 12_000_000,
            initRange: "0-700", indexRange: "701-1200", contentLength: 50_000_000,
            codecs: "avc1.640028"
        )
        let audio = YouTubeTVStreamFormat(
            id: "140", url: URL(string: "https://stream.example.invalid/audio.mp4")!,
            content: .audioOnly, mimeType: "audio/mp4; codecs=\"mp4a.40.2\"",
            bitrate: 128_000, initRange: "0-600", indexRange: "601-900", contentLength: 10_000_000,
            codecs: "mp4a.40.2"
        )
        let playback = YouTubeTVPlayback(
            videoID: "v1", durationSeconds: 600, formats: [video, audio], expiresAt: Date()
        )
        let served = try ServedHLS(playback: playback, transport: StubTransport())
        defer { withExtendedLifetime(served) {} }
        XCTAssertEqual(served.manifest.maxHeight, 2160)
        let (data, response) = try await URLSession.shared.data(from: served.manifest.url)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let master = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(master.contains("RESOLUTION=3840x2160"))
        XCTAssertTrue(master.contains("video-401.m3u8"))

        let mediaURL = served.manifest.url.deletingLastPathComponent().appendingPathComponent("video-401.m3u8")
        let (media, _) = try await URLSession.shared.data(from: mediaURL)
        let text = String(decoding: media, as: UTF8.self)
        XCTAssertTrue(text.contains("URI=\"/stream/video-401.m3u8\""))
        XCTAssertTrue(text.contains("BYTERANGE=\"701@0\""))
    }
}

extension ServedHLSTests {
    func testSameItagAudioLanguagesHaveUniqueRoutesAndOneDefault() throws {
        let video = YouTubeTVStreamFormat(
            id: "137", url: URL(string: "https://stream.example.invalid/1080.mp4")!,
            content: .videoOnly, mimeType: "video/mp4; codecs=\"avc1.640028\"",
            width: 1920, height: 1080, bitrate: 5_000_000,
            initRange: "0-700", indexRange: "701-1200", contentLength: 50_000_000,
            codecs: "avc1.640028"
        )
        let languages = ["it", "pt-BR", "fr-FR", "es-US", "de-DE", "id", "en-US", "en-US", "en-US"]
        let tracks = languages.enumerated().map { index, language in
            YouTubeTVStreamFormat(
                id: "140", url: URL(string: "https://stream.example.invalid/audio-\(index).mp4")!,
                content: .audioOnly, mimeType: "audio/mp4; codecs=\"mp4a.40.2\"",
                bitrate: 128_000,
                audioTrack: .init(displayName: language, languageCode: language, isOriginal: language == "en-US"),
                initRange: "0-600", indexRange: "601-900", contentLength: 10_000_000,
                codecs: "mp4a.40.2"
            )
        }
        let playback = YouTubeTVPlayback(
            videoID: "v1", durationSeconds: 600, formats: [video] + tracks, expiresAt: Date()
        )

        let playlist = try HLSPlaylistGenerator.master(for: playback, preferredLanguages: ["en-US"])
        let master = playlist.media["master.m3u8"] ?? ""
        let declarations = master.components(separatedBy: "\n").filter { $0.hasPrefix("#EXT-X-MEDIA:") }
        let uris = declarations.compactMap { declaration -> String? in
            declaration.firstMatch(of: /URI=\"([^\"]+)\"/).map { String($0.1) }
        }
        let names = declarations.compactMap { declaration -> String? in
            declaration.firstMatch(of: /NAME=\"([^\"]+)\"/).map { String($0.1) }
        }

        XCTAssertEqual(declarations.count, 9)
        XCTAssertEqual(declarations.filter { $0.contains("DEFAULT=YES") }.count, 1)
        XCTAssertEqual(declarations.filter { $0.contains("DEFAULT=YES") }.first?.contains("LANGUAGE=\"en-US\""), true)
        XCTAssertEqual(Set(uris).count, 9)
        XCTAssertEqual(Set(names).count, 9)
        XCTAssertEqual(declarations.filter {
            $0.contains("LANGUAGE=\"en-US\"") && $0.contains("AUTOSELECT=YES")
        }.count, 1)
        for (index, uri) in uris.enumerated() {
            XCTAssertEqual(playlist.formats[uri]?.url, tracks[index].url)
            XCTAssertTrue(playlist.media[uri]?.contains(tracks[index].url.absoluteString) == true)
        }
    }

    func testTheMastersDefaultAudioIsThePlainTrackAndComesFirst() throws {
        let video = YouTubeTVStreamFormat(
            id: "137", url: URL(string: "https://stream.example.invalid/1080.mp4")!,
            content: .videoOnly, mimeType: "video/mp4; codecs=\"avc1.640028\"",
            width: 1920, height: 1080, initRange: "0-700", indexRange: "701-1200", contentLength: 50_000_000,
            codecs: "avc1.640028"
        )
        // Voice Boost has the highest bitrate, and the parser puts the lowest first.
        let tracks = [(64, -16.57, true), (131, -19.8, false), (132, -14.2, true)].map { bitrate, loudness, altered in
            YouTubeTVStreamFormat(
                id: "140", url: URL(string: "https://stream.example.invalid/audio-\(bitrate).mp4")!,
                content: .audioOnly, mimeType: "audio/mp4; codecs=\"mp4a.40.2\"", bitrate: bitrate,
                initRange: "0-600", indexRange: "601-900", contentLength: 10_000_000,
                codecs: "mp4a.40.2", loudness: loudness, isAlteredMix: altered
            )
        }
        let playlist = try HLSPlaylistGenerator.master(
            for: .init(videoID: "v1", durationSeconds: 600, formats: [video] + tracks, expiresAt: Date())
        )
        XCTAssertEqual(playlist.audio.map(\.loudness), [-19.8, -16.57, -14.2])
        let name = try XCTUnwrap(playlist.audio.first?.name)
        XCTAssertTrue(playlist.media["master.m3u8"]?.contains("NAME=\"\(name)\",LANGUAGE=\"und\",DEFAULT=YES") == true)
    }

    func testDuplicateNameSuffixesAvoidExistingDisplayNames() throws {
        let video = YouTubeTVStreamFormat(
            id: "137", url: URL(string: "https://stream.example.invalid/1080.mp4")!,
            content: .videoOnly, mimeType: "video/mp4; codecs=\"avc1.640028\"",
            width: 1920, height: 1080, bitrate: 5_000_000,
            initRange: "0-700", indexRange: "701-1200", contentLength: 50_000_000,
            codecs: "avc1.640028"
        )
        let tracks = ["English", "English", "English (1)"].enumerated().map { index, name in
            YouTubeTVStreamFormat(
                id: "140", url: URL(string: "https://stream.example.invalid/audio-\(index).mp4")!,
                content: .audioOnly, mimeType: "audio/mp4; codecs=\"mp4a.40.2\"",
                audioTrack: .init(displayName: name, languageCode: "en"),
                initRange: "0-600", indexRange: "601-900", contentLength: 10_000_000,
                codecs: "mp4a.40.2"
            )
        }
        let playback = YouTubeTVPlayback(
            videoID: "v1", durationSeconds: 600, formats: [video] + tracks, expiresAt: Date()
        )

        let master = try HLSPlaylistGenerator.master(for: playback, preferredLanguages: ["en"]).media["master.m3u8"] ?? ""
        let names = master.components(separatedBy: "\n").compactMap { line -> String? in
            line.firstMatch(of: /NAME=\"([^\"]+)\"/).map { String($0.1) }
        }

        XCTAssertEqual(names.count, 3)
        XCTAssertEqual(Set(names).count, 3)
        XCTAssertTrue(names.contains("English (1)"))
    }

    func testSameItagAudioRoutesServeTheirOwnBytes() async throws {
        let video = YouTubeTVStreamFormat(
            id: "137", url: URL(string: "https://stream.example.invalid/1080.mp4")!,
            content: .videoOnly, mimeType: "video/mp4; codecs=\"avc1.640028\"",
            width: 1920, height: 1080, bitrate: 5_000_000,
            initRange: "0-700", indexRange: "701-1200", contentLength: 50_000_000,
            codecs: "avc1.640028"
        )
        func audio(_ language: String) -> YouTubeTVStreamFormat {
            YouTubeTVStreamFormat(
                id: "140", url: URL(string: "https://stream.example.invalid/\(language).mp4")!,
                content: .audioOnly, mimeType: "audio/mp4; codecs=\"mp4a.40.2\"",
                bitrate: 128_000,
                audioTrack: .init(displayName: language, languageCode: language, isOriginal: language == "en"),
                initRange: "0-6", indexRange: "7-10", contentLength: 18,
                codecs: "mp4a.40.2"
            )
        }
        let transport = StubTransport()
        transport.stub("GET", path: "/en.mp4", status: 206) { _ in Data("english".utf8) }
        transport.stub("GET", path: "/fr.mp4", status: 206) { _ in Data("french".utf8) }
        let served = try ServedHLS(
            playback: YouTubeTVPlayback(
                videoID: "v1", durationSeconds: 1, formats: [video, audio("en"), audio("fr")], expiresAt: Date()
            ),
            transport: transport
        )
        defer { withExtendedLifetime(served) {} }

        let (masterData, _) = try await URLSession.shared.data(from: served.manifest.url)
        let master = String(decoding: masterData, as: UTF8.self)
        let declarations = master.components(separatedBy: "\n").filter { $0.hasPrefix("#EXT-X-MEDIA:") }
        for (language, expectedBytes) in [("en", "english"), ("fr", "french")] {
            let declaration = try XCTUnwrap(declarations.first { $0.contains("LANGUAGE=\"\(language)\"") })
            let name = try XCTUnwrap(declaration.firstMatch(of: /URI=\"([^\"]+)\"/)?.1)
            let mediaURL = served.manifest.url.deletingLastPathComponent().appendingPathComponent(String(name))
            let (mediaData, mediaResponse) = try await URLSession.shared.data(from: mediaURL)
            XCTAssertEqual((mediaResponse as? HTTPURLResponse)?.statusCode, 200)
            let mediaText = String(decoding: mediaData, as: UTF8.self)
            let map = try XCTUnwrap(mediaText.components(separatedBy: "\n").first { $0.hasPrefix("#EXT-X-MAP:") })
            let initializationURI = try XCTUnwrap(map.firstMatch(of: /URI=\"([^\"]+)\"/).map { String($0.1) })
            let segmentURI = try XCTUnwrap(mediaText.components(separatedBy: "\n").first {
                !$0.isEmpty && !$0.hasPrefix("#")
            })
            let initializationURL = try XCTUnwrap(URL(string: initializationURI, relativeTo: mediaURL)?.absoluteURL)
            let segmentURL = try XCTUnwrap(URL(string: segmentURI, relativeTo: mediaURL)?.absoluteURL)
            guard initializationURL.port == served.manifest.url.port, segmentURL.port == served.manifest.url.port else {
                XCTFail("The playlist did not preserve the loopback port")
                continue
            }
            XCTAssertTrue(map.contains("BYTERANGE=\"7@0\""))
            XCTAssertTrue(mediaText.contains("#EXT-X-BYTERANGE:7@11"))

            for (range, url) in [("bytes=0-6", initializationURL), ("bytes=11-17", segmentURL)] {
                var request = URLRequest(url: url)
                request.setValue(range, forHTTPHeaderField: "Range")
                let (bytes, response) = try await URLSession.shared.data(for: request)
                XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 206)
                XCTAssertEqual(String(decoding: bytes, as: UTF8.self), expectedBytes)
            }
        }
        for language in ["en", "fr"] {
            let requests = transport.requests(method: "GET", path: "/\(language).mp4")
            XCTAssertEqual(requests.count, 2)
            XCTAssertEqual(Set(requests.compactMap { $0.value(forHTTPHeaderField: "Range") }), Set(["bytes=0-6", "bytes=11-17"]))
        }
    }

    func testAACIsChosenOverUnsupportedImmersiveAudio() throws {
        let video = YouTubeTVStreamFormat(
            id: "137", url: URL(string: "https://stream.example.invalid/1080.mp4")!,
            content: .videoOnly, mimeType: "video/mp4; codecs=\"avc1.640028\"",
            width: 1920, height: 1080, bitrate: 5_000_000,
            initRange: "0-700", indexRange: "701-1200", contentLength: 50_000_000,
            codecs: "avc1.640028"
        )
        func audio(_ id: String, _ codecs: String, bitrate: Int) -> YouTubeTVStreamFormat {
            YouTubeTVStreamFormat(
                id: id, url: URL(string: "https://stream.example.invalid/\(id).mp4")!,
                content: .audioOnly, mimeType: "audio/mp4; codecs=\"\(codecs)\"",
                bitrate: bitrate, initRange: "0-600", indexRange: "601-900", contentLength: 10_000_000,
                codecs: codecs
            )
        }
        let playback = YouTubeTVPlayback(
            videoID: "v1", durationSeconds: 600,
            formats: [video, audio("140", "mp4a.40.2", bitrate: 128_000), audio("773", "iamf.001.001.Opus", bitrate: 700_000)],
            expiresAt: Date()
        )

        let master = try HLSPlaylistGenerator.master(for: playback).media["master.m3u8"] ?? ""

        XCTAssertFalse(master.contains("iamf"))
        XCTAssertFalse(master.contains("audio-773"))
        XCTAssertTrue(master.contains("CODECS=\"avc1.640028,mp4a.40.2\""))
        let defaultAudio = try XCTUnwrap(master.components(separatedBy: "\n").first { $0.contains("DEFAULT=YES") })
        XCTAssertTrue(defaultAudio.contains("URI=\"audio-140-0.m3u8\""))
    }
}
