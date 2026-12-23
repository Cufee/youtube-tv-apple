import AVFoundation
import XCTest
@testable import YouTubeTVKit

final class HLSVariantPlaylistTests: XCTestCase {
    private let remote = URL(string: "https://media.example.invalid/live/path/master.m3u8?token=old")!

    func testMasterRedirectsAllowCDNsButRejectCredentialsAndDowngrades() {
        let local = URL(string: "http://127.0.0.1:8192/master.m3u8")!
        XCTAssertTrue(HLSVariantResourceLoader.allows(local))
        XCTAssertTrue(HLSVariantResourceLoader.allows(remote, after: local))
        XCTAssertTrue(HLSVariantResourceLoader.allows(URL(string: "https://cdn.example.invalid/next")!, after: remote))
        XCTAssertFalse(HLSVariantResourceLoader.allows(local, after: remote))
        XCTAssertFalse(HLSVariantResourceLoader.allows(URL(string: "https://user@example.invalid")!, after: remote))
        XCTAssertFalse(HLSVariantResourceLoader.allows(URL(fileURLWithPath: "/tmp/manifest"), after: local))
    }

    func testSelectionRetainsGeneratedLoaderAndCannotReintroduceRemovedVariants() async throws {
        func format(_ id: String, height: Int? = nil) -> YouTubeTVStreamFormat {
            YouTubeTVStreamFormat(
                id: id, url: URL(string: "https://media.example.invalid/\(id)")!,
                content: height == nil ? .audioOnly : .videoOnly, mimeType: height == nil ? "audio/mp4" : "video/mp4",
                width: height.map { $0 * 16 / 9 }, height: height, bitrate: height == nil ? 128_000 : 2_000_000,
                initRange: "0-100", indexRange: "101-200", contentLength: 9000,
                codecs: height == nil ? "mp4a.40.2" : "avc1.640028"
            )
        }
        let playback = YouTubeTVPlayback(videoID: "v", durationSeconds: 30,
            formats: [format("136", height: 720), format("137", height: 1080), format("140")], expiresAt: Date())
        var original: ServedHLSResourceLoader? = try ServedHLSResourceLoader(playback: playback, transport: StubTransport())
        let identity = ObjectIdentifier(try XCTUnwrap(original))
        let source = try XCTUnwrap(original?.makeAsset())
        let high = URL(string: "yttv-hls://local/video-137.m3u8")!
        let low = URL(string: "yttv-hls://local/video-136.m3u8")!
        let selection = try await YouTubeTVPlayableAsset.selectingHLSVariants([high], in: source)
        original = nil
        defer { withExtendedLifetime(selection) {} }
        let asset = selection.makeAVAsset()
        XCTAssertNotEqual(asset.url, source.url)
        let delegate = try XCTUnwrap(asset.resourceLoader.delegate as? HLSVariantResourceLoader)
        XCTAssertEqual(delegate.generated.map(ObjectIdentifier.init), identity)
        let variants = try await asset.load(.variants)
        XCTAssertEqual(variants.compactMap { $0.videoAttributes?.presentationSize.height }, [1080])
        let nested = try await YouTubeTVPlayableAsset.selectingHLSVariants([low, high], in: asset)
        defer { withExtendedLifetime(nested) {} }
        let second = nested.makeAVAsset()
        let filtered = try await second.load(.variants)
        XCTAssertEqual(filtered.compactMap { $0.videoAttributes?.presentationSize.height }, [1080])
    }

    func testCoreDeliveryKeepsBothSelectedEncodingsAndAllAudio() throws {
        let root = "http://127.0.0.1:54321/d/abcd"
        let audio = """
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio",NAME="Original",DEFAULT=YES,URI="\(root)/a0.m3u8"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio",NAME="French",LANGUAGE="fr",URI="\(root)/a1.m3u8"
        """
        let high = """
        #EXT-X-STREAM-INF:BANDWIDTH=5800000,RESOLUTION=1920x1080,FRAME-RATE=60.000,CODECS="avc1.64002a,mp4a.40.2",AUDIO="audio"
        \(root)/v299.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=4100000,RESOLUTION=1920x1080,VIDEO-RANGE=PQ,CODECS="av01.0.08M.10,mp4a.40.2",AUDIO="audio"
        \(root)/v399.m3u8
        """
        let expected = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-INDEPENDENT-SEGMENTS\n\(audio)\n\(high)\n"
        let master = expected + "#EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=854x480,AUDIO=\"audio\"\n\(root)/v135.m3u8\n"
        let filtered = try HLSVariantPlaylist.filtered(master, baseURL: URL(string: "\(root)/master.m3u8")!,
            variants: [URL(string: "\(root)/v299.m3u8")!, URL(string: "\(root)/v399.m3u8")!])
        XCTAssertEqual(filtered, expected)
    }

    func testGeneratedMasterKeepsDuplicateAudioItagsAndCustomScheme() throws {
        func format(_ id: String, audio: Bool = false) -> YouTubeTVStreamFormat {
            YouTubeTVStreamFormat(
                id: id, url: URL(string: "https://media.example.invalid/\(id)")!,
                content: audio ? .audioOnly : .videoOnly, mimeType: audio ? "audio/mp4" : "video/mp4",
                width: 1280, height: 720, bitrate: 200_000,
                initRange: "0-100", indexRange: "101-200", contentLength: 9000,
                codecs: audio ? "mp4a.40.2" : "avc1.640028"
            )
        }
        let playback = YouTubeTVPlayback(videoID: "v", durationSeconds: 30,
            formats: [format("136"), format("137"), format("140", audio: true), format("140", audio: true)],
            expiresAt: Date())
        let playlist = try HLSPlaylistGenerator.master(for: playback)
        let text = try XCTUnwrap(playlist.media["master.m3u8"])
        let filtered = try HLSVariantPlaylist.filtered(text, baseURL: playlist.url,
            variants: [URL(string: "yttv-hls://local/video-137.m3u8")!])
        XCTAssertTrue(filtered.contains("yttv-hls://local/video-137.m3u8"))
        XCTAssertTrue(filtered.contains("URI=\"yttv-hls://local/audio-140-0.m3u8\""))
        XCTAssertTrue(filtered.contains("URI=\"yttv-hls://local/audio-140-1.m3u8\""))
        XCTAssertFalse(filtered.contains("video-136"))
    }

    func testRedirectedMasterResolvesQuotedReferencesAndKeepsOnlyReferencedGroups() throws {
        let master = """
        #EXTM3U
        #EXT-X-SESSION-DATA:DATA-ID="org.video",URI="../info.json?k=a,b"
        #EXT-X-SESSION-KEY:METHOD=AES-128,URI="/keys/id?sig=a%2Bb"
        #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="main",NAME="English, Forced",FORCED=YES,URI="sub.m3u8?s=a,b"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="main",NAME="Unused",URI="other.m3u8"
        #EXT-X-MEDIA:TYPE=CLOSED-CAPTIONS,GROUP-ID="cc",NAME="English",INSTREAM-ID="CC1"
        #EXT-X-STREAM-INF:BANDWIDTH=900000,AUDIO="main"
        video.m3u8?itag=22
        #EXT-X-STREAM-INF:BANDWIDTH=600000,SUBTITLES="main",CLOSED-CAPTIONS="cc"
        video.m3u8?itag=18&sig=%2F+abc
        #EXT-X-I-FRAME-STREAM-INF:BANDWIDTH=30000,URI="trick.m3u8"
        """.replacingOccurrences(of: "\n", with: "\r\n")
        let url = URL(string: "https://media.example.invalid/live/path/video.m3u8?itag=18&sig=%2F+abc")!
        let filtered = try HLSVariantPlaylist.filtered(master, baseURL: remote, variants: [url])
        XCTAssertEqual(filtered, """
        #EXTM3U
        #EXT-X-SESSION-DATA:DATA-ID="org.video",URI="https://media.example.invalid/live/info.json?k=a,b"
        #EXT-X-SESSION-KEY:METHOD=AES-128,URI="https://media.example.invalid/keys/id?sig=a%2Bb"
        #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="main",NAME="English, Forced",FORCED=YES,URI="https://media.example.invalid/live/path/sub.m3u8?s=a,b"
        #EXT-X-MEDIA:TYPE=CLOSED-CAPTIONS,GROUP-ID="cc",NAME="English",INSTREAM-ID="CC1"
        #EXT-X-STREAM-INF:BANDWIDTH=600000,SUBTITLES="main",CLOSED-CAPTIONS="cc"
        \(url.absoluteString)

        """)
    }

    func testDuplicateURIsKeepDistinctAudioGroupsWithoutRepeatingIdenticalDeclarations() throws {
        let master = """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=100,AUDIO="one",CLOSED-CAPTIONS=NONE
        /v
        #EXT-X-STREAM-INF:BANDWIDTH=100,AUDIO="one",CLOSED-CAPTIONS=NONE
        /v
        #EXT-X-STREAM-INF:BANDWIDTH=100,AUDIO="two"
        /v
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="one",NAME="In band"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="two",NAME="Alternate",URI="//audio.example.invalid/alt"
        """
        let filtered = try HLSVariantPlaylist.filtered(master, baseURL: remote,
            variants: [URL(string: "/v", relativeTo: remote)!])
        XCTAssertEqual(filtered.components(separatedBy: "#EXT-X-STREAM-INF:").count, 3)
        XCTAssertTrue(filtered.contains("NAME=\"In band\""))
        XCTAssertTrue(filtered.contains("URI=\"https://audio.example.invalid/alt\""))
    }

    func testAlternateVideoAndSteeringCannotIntroduceUnselectedURLs() throws {
        let master = """
        #EXTM3U
        #EXT-X-CONTENT-STEERING:SERVER-URI="/steering"
        #EXT-X-MEDIA:TYPE=VIDEO,GROUP-ID="views",NAME="Current",URI="/high"
        #EXT-X-MEDIA:TYPE=VIDEO,GROUP-ID="views",NAME="Alternate",URI="/low"
        #EXT-X-STREAM-INF:BANDWIDTH=200,VIDEO="views"
        /high
        """
        let selected = URL(string: "https://media.example.invalid/high")!
        let filtered = try HLSVariantPlaylist.filtered(master, baseURL: remote, variants: [selected])
        XCTAssertTrue(filtered.contains("NAME=\"Current\""))
        XCTAssertFalse(filtered.contains("/low"))
        XCTAssertFalse(filtered.contains("/steering"))
    }

    func testRejectsMalformedMasterAndUnavailableChoices() {
        let selected = URL(string: "https://media.example.invalid/v")!
        let stream = "#EXT-X-STREAM-INF:BANDWIDTH=100\n/v"
        let master = "#EXTM3U\n\(stream)"
        for text in [
            stream, "#EXTM3U\n#EXTINF:1,\n/v", "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=100",
            master + "\n/v2", master + "\n#EXT-X-STREAM-INF:BANDWIDTH=4\n#EXT-X-ENDLIST",
            "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1,AUDIO=\"missing\"\n/v",
            "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1,CODECS=\"broken\n/v",
            "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1,BANDWIDTH=2\n/v",
            "#EXTM3U\n#EXT-X-SESSION-DATA:DATA-ID=\"a\",URI=\"file:///etc/file\"\n\(stream)",
            "#EXTM3U\n#EXT-X-SESSION-KEY:METHOD=AES-128,URI=\"https://user@example.invalid/key\"\n\(stream)"
        ] {
            XCTAssertThrowsError(try HLSVariantPlaylist.filtered(text, baseURL: remote, variants: [selected])) {
                XCTAssertEqual($0 as? YouTubeTVError, .invalidResponse)
            }
        }
        for variants: Set<URL> in [[], [remote]] {
            XCTAssertThrowsError(try HLSVariantPlaylist.filtered(master, baseURL: remote, variants: variants)) {
                XCTAssertEqual($0 as? YouTubeTVError, .streamsUnavailable)
            }
        }
    }
}
