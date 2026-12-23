import XCTest
@testable import YouTubeTVKit

final class MetadataTests: XCTestCase {
    private let channelID = "UCabcdefghijklmnopqrstuv"
    private let videoID = "abcdefghijk"
    private let visitor = ["responseContext": ["visitorData": "test-visitor"]]

    func testPublicClientRoutesCoreToAPIBaseAndParsesReplayWithoutRequests() async throws {
        let player = [
            "playabilityStatus": ["status": "OK"],
            "videoDetails": ["videoId": videoID, "title": "Local"],
            "streamingData": ["hlsManifestUrl": "https://example.invalid/live.m3u8"],
        ]
        let web: [String: Any] = [
            "playabilityStatus": ["status": "UNPLAYABLE"],
            "videoDetails": ["videoId": videoID],
            "microformat": ["playerMicroformatRenderer": ["publishDate": "2026-01-02T12:34:56Z"]],
        ]
        let server = try RustHTTPServer(answers: [200, 200, 200, 200, 200], bodies: [visitor, player, player, [:], web])
        defer { withExtendedLifetime(server) {} }
        let client = YouTubeTV.client(.init(
            keychainServiceName: UUID().uuidString,
            authBaseURL: URL(string: "http://127.0.0.1:\(server.port)/oauth")!,
            apiBaseURL: URL(string: "http://127.0.0.1:\(server.port)/fixture/youtubei/v1/")!
        ))
        let watch = #"""
        <script>var ytInitialPlayerResponse = {
          "videoDetails":{"videoId":"\#(videoID)","lengthSeconds":"95","shortDescription":"0:00 Start\n0:17 Middle\n1:02 Finish"},
          "microformat":{"playerMicroformatRenderer":{"publishDate":"2026-01-02"}}
        };</script>
        """#
        let video = try await client.parseVideo(json: jsonData(player), html: watch)
        XCTAssertEqual(video.id, videoID)
        XCTAssertEqual(video.publishedDate, "2026-01-02")
        XCTAssertEqual(video.chapters.map(\.title), ["Start", "Middle", "Finish"])
        let playerOnly = try await client.parseVideo(json: jsonData(player), html: watch, parts: [.player])
        XCTAssertNil(playerOnly.publishedDate)
        XCTAssertTrue(playerOnly.chapters.isEmpty)
        XCTAssertEqual(playerOnly.sources, ["player"])
        let chapters = try await client.parseVideo(json: jsonData(player), html: watch, parts: [.chapters])
        XCTAssertNil(chapters.title)
        XCTAssertEqual(chapters.chapters.map(\.endSeconds), [17, 62, 95])
        let refusal = jsonData(["playabilityStatus": ["status": "UNPLAYABLE", "messages": ["Private video"]]])
        let unavailable = try await client.parseVideo(json: refusal, videoID: videoID)
        XCTAssertEqual(unavailable.id, videoID)
        XCTAssertEqual(unavailable.availability.status, "UNPLAYABLE")
        XCTAssertTrue(unavailable.isPrivate)

        let page = #"<script>var ytInitialData = {"metadata":{"channelMetadataRenderer":{"externalId":"\#(channelID)","title":"Page"}}};</script>"#
        let channel = try await client.parseChannel(channelID: channelID, html: page)
        XCTAssertEqual(channel.title, "Page")
        let browse = jsonData(["header": ["channelHeaderRenderer": ["title": "Browse"]]])
        let preferred = try await client.parseChannel(channelID: channelID, json: browse, html: page)
        XCTAssertEqual(preferred.title, "Browse")
        await assertFails(with: .invalidResponse) {
            _ = try await client.parseChannel(channelID: self.channelID, json: Data("{".utf8), html: page)
        }
        XCTAssertTrue(server.paths.isEmpty)

        let direct = try await client.videoMetadata(id: videoID, parts: [.player])
        XCTAssertNil(direct.publishedDate)
        let visitorPath = "/fixture/youtubei/v1/visitor_id?prettyPrint=false"
        let playerPath = "/fixture/youtubei/v1/player?prettyPrint=false"
        XCTAssertEqual(server.paths, [visitorPath, playerPath])
        let live = try await client.videoMetadata(id: videoID)
        XCTAssertEqual(live.title, "Local")
        XCTAssertEqual(live.availability.status, "OK")
        XCTAssertEqual(live.publishedDate, "2026-01-02T12:34:56Z")
        XCTAssertEqual(live.sources.last, "web_microformat")
        let watchPath = "/fixture/watch?v=\(videoID)&hl=en"
        XCTAssertEqual(server.paths, [visitorPath, playerPath, playerPath, watchPath, playerPath])
    }

    func testReplayChannelReadsWebHeaderFromJSONOrHTML() async throws {
        let data = #"""
        {"metadata":{"channelMetadataRenderer":{"description":"Full channel description"}},
         "header":{"pageHeaderRenderer":{"content":{"pageHeaderViewModel":{
          "title":{"dynamicTextViewModel":{"text":{"content":"Example"}}},
          "description":{"descriptionPreviewViewModel":{"description":{"content":"Full channel"}}},
          "banner":{"imageBannerViewModel":{"image":{"sources":[
            {"url":"https://example.invalid/banner","width":1920,"height":240}
          ]}}},
          "metadata":{"contentMetadataViewModel":{"metadataRows":[{"metadataParts":[
            {"text":{"content":"@example"}}, {"text":{"content":"42K subscribers"}}
          ]}]}}
        }}}}}
        """#
        let client = World().client
        let page = "<script>var ytInitialData = \(data);</script>"
        let direct = try await client.parseChannel(channelID: channelID, json: Data(data.utf8))
        let fallback = try await client.parseChannel(channelID: channelID, json: jsonData([:]), html: page)
        XCTAssertEqual(direct.sources, ["web"])
        XCTAssertEqual(fallback.sources, ["channel_page"])
        for channel in [direct, fallback] {
            XCTAssertEqual(channel.title, "Example")
            XCTAssertEqual(channel.description, "Full channel description")
            XCTAssertEqual(channel.handle, "@example")
            XCTAssertEqual(channel.subscriberLabel, "42K subscribers")
            XCTAssertEqual(channel.banner?.url.absoluteString, "https://example.invalid/banner")
        }

        let videosOnly = page.replacingOccurrences(of: "42K subscribers", with: "15 videos")
        let withoutSubscribers = try await client.parseChannel(channelID: channelID, html: videosOnly)
        XCTAssertNil(withoutSubscribers.subscriberLabel)
    }

    func testReplaySeparatesSubscriberAndUploadCountsAtTheIcon() async throws {
        let data = #"""
        {"header":{"pageHeaderRenderer":{"content":{"pageHeaderViewModel":{
          "title":{"dynamicTextViewModel":{"text":{"content":"Example"}}},
          "metadata":{"contentMetadataViewModel":{"metadataRows":[{"metadataParts":[{
            "text":{"content":"10.1M126K","attachmentRuns":[{"startIndex":5,"length":0}]},
            "accessibilityLabel":"10.1 million subscribers, 126K videos"
          }]}]}}
        }}}}}
        """#
        let client = World().client
        let direct = try await client.parseChannel(channelID: channelID, json: Data(data.utf8))
        let page = try await client.parseChannel(channelID: channelID, html: "<script>var ytInitialData = \(data);</script>")
        XCTAssertEqual(direct.subscriberLabel, "10.1M subscribers")
        XCTAssertEqual(page.subscriberLabel, direct.subscriberLabel)
    }

    func testReplayCardsKeepOwnerAndRendererSignals() async throws {
        let avatar = "https://example.invalid/owner"
        let contents: [[String: Any]] = [
            ["videoRenderer": [
                "videoId": videoID, "viewCountText": ["simpleText": "1,124 watching"],
                "channelThumbnailSupportedRenderers": ["channelThumbnailWithLinkRenderer": [
                    "thumbnail": ["thumbnails": [
                        ["url": "https:///missing.png", "width": 144, "height": 144],
                        ["url": avatar, "width": 68, "height": 68],
                    ]],
                    "navigationEndpoint": ["browseEndpoint": ["browseId": channelID]],
                ]],
            ]],
            ["videoCardRenderer": ["videoId": "abcdefghij2", "title": ["simpleText": "Card"]]],
            ["videoRenderer": ["videoId": "abcdefghij3", "navigationEndpoint": [
                "commandMetadata": ["webCommandMetadata": ["url": "/shorts/abcdefghij3"]],
            ]]],
            ["playlistVideoRenderer": ["videoId": "abcdefghij4", "lengthSeconds": "63"]],
        ]
        let cards = try await World().client.parseCards(json: jsonData(["contents": contents]))
        XCTAssertEqual(cards.map(\.id), [videoID, "abcdefghij2", "abcdefghij3", "abcdefghij4"])
        XCTAssertEqual(cards.first?.ownerAvatar?.url.absoluteString, avatar)
        XCTAssertEqual(cards.first?.channelID, channelID)
        XCTAssertEqual(cards.first?.contentKind.kind, "stream")
        XCTAssertEqual(cards.first { $0.id == "abcdefghij3" }?.contentKind.kind, "short")
        XCTAssertEqual(cards.last?.durationSeconds, 63)

        let page = YouTubeTVPage(sections: [])
        let channel = YouTubeTVChannel(id: channelID, title: "Example")
        let uploads = YouTubeTVChannelPage(channel: channel, page: page, uploadCards: cards)
        let details = YouTubeTVVideoDetails(videoID: videoID, title: "Example", related: page, relatedCards: cards)
        XCTAssertEqual(uploads.uploadCards, cards)
        XCTAssertEqual(details.relatedCards, cards)
        XCTAssertTrue(YouTubeTVChannelPage(channel: channel, page: page).uploadCards.isEmpty)
        XCTAssertTrue(YouTubeTVVideoDetails(videoID: videoID, title: "Example", related: page).relatedCards.isEmpty)
    }

    func testReplayUsesTheTimestampAndKindOnlyFromTheMatchingPage() async throws {
        let client = World().client
        let player = jsonData(["playabilityStatus": ["status": "OK"], "videoDetails": ["videoId": videoID]])
        let page = #"""
        <head><link rel="canonical" href="https://www.youtube.com/shorts/\#(videoID)">
        <meta itemprop="datePublished" content="2026-01-01T02:30:00+02:30"></head>
        """#
        let video = try await client.parseVideo(json: player, html: page)
        XCTAssertEqual(video.publishedAt, Date(timeIntervalSince1970: 1_767_225_600))
        XCTAssertEqual(video.contentKind.kind, "short")
        XCTAssertEqual(video.contentKind.source, "shorts_url")

        let other = page.replacingOccurrences(of: videoID, with: "01234567890")
        let unmatched = try await client.parseVideo(json: player, html: other)
        XCTAssertNil(unmatched.publishedDate)
        XCTAssertEqual(unmatched.contentKind.kind, "unknown")
    }

    func testSignedInVideoKeepsChaptersWithoutDurationAndSkipsWatchPage() async throws {
        let world = World()
        world.seed()
        let player: [String: Any] = [
            "playabilityStatus": ["status": "OK"],
            "videoDetails": [
                "videoId": videoID, "title": "An example", "author": "Example", "channelId": channelID,
                "shortDescription": "0:00 Start\n0:20 Middle\n0:40 End",
            ],
            "microformat": ["playerMicroformatRenderer": ["publishDate": "2026-02-03"]],
            "storyboards": ["playerStoryboardSpecRenderer": [
                "spec": "https://i.ytimg.com/sb/example/$N.jpg|160#90#12#2#3#5000#M$M#test",
            ]],
            "streamingData": ["hlsManifestUrl": World.manifestURL],
        ]
        let server = try RustHTTPServer(answers: [404, 200], bodies: [[:], player])
        defer { withExtendedLifetime(server) {} }
        let client: any YouTubeTVClient = world.coreClient(server)
        let video = try await client.videoMetadata(id: videoID, parts: [.player])

        XCTAssertEqual(server.paths, ["/tv", "/youtubei/v1/player?prettyPrint=false"])
        XCTAssertTrue(video.authenticated)
        XCTAssertEqual(video.sources, ["player"])
        XCTAssertEqual(video.title, "An example")
        XCTAssertEqual(video.channelID, channelID)
        XCTAssertEqual(video.channelTitle, "Example")
        XCTAssertEqual(video.publishedDate, "2026-02-03")
        XCTAssertNil(video.publishedAt)
        XCTAssertNil(video.durationSeconds)
        XCTAssertEqual(video.chapters.map(\.endSeconds), [20, 40, 40])
        XCTAssertEqual(video.storyboard?.sheets.count, 2)
        XCTAssertEqual(video.chapters.last?.thumbnails.first?.sprite?.y, 90)
    }

    func testAnonymousRefusalIsMetadataAndChannelHasHeader() async throws {
        let world = World()
        let refusal = ["playabilityStatus": ["status": "UNPLAYABLE", "reason": "Unavailable"]]
        let conflictingWeb: [String: Any] = [
            "playabilityStatus": ["status": "UNPLAYABLE"],
            "currentVideoEndpoint": ["watchEndpoint": ["videoId": videoID]],
            "microformat": ["playerMicroformatRenderer": [
                "externalVideoId": "01234567890", "publishDate": "2026-01-02T12:34:56Z",
            ]],
        ]
        let header: [String: Any] = [
            "title": "Example",
            "subtitle": ["runs": [["text": "@example"], ["text": "1K subscribers"]]],
            "avatar": ["thumbnails": [["url": "https://example.invalid/avatar", "width": 80, "height": 80]]],
            "backgroundImage": ["sources": [["url": "https://example.invalid/banner", "width": 640, "height": 160]]],
            "selectableDescription": ["selectableTextRenderer": ["compactDescription": "About"]],
        ]
        let server = try RustHTTPServer(answers: [200, 200, 200, 200], bodies: [
            visitor, refusal, conflictingWeb, ["header": ["channelHeaderRenderer": header]],
        ])
        defer { withExtendedLifetime(server) {} }
        let client: any YouTubeTVClient = world.coreClient(server)
        let video = try await client.videoMetadata(id: videoID)
        XCTAssertEqual(video.id, videoID)
        XCTAssertFalse(video.authenticated)
        XCTAssertEqual(video.availability.status, "UNPLAYABLE")
        XCTAssertEqual(video.availability.reason, "Unavailable")
        XCTAssertFalse(video.isPrivate)
        XCTAssertNil(video.publishedDate)
        XCTAssertFalse(video.sources.contains("web_microformat"))
        XCTAssertEqual(video.contentKind.kind, "unknown")
        XCTAssertNil(video.contentKind.source)
        let channel = try await client.channelMetadata(id: channelID)
        XCTAssertEqual(channel.id, channelID)
        XCTAssertEqual(channel.title, "Example")
        XCTAssertEqual(channel.description, "About")
        XCTAssertEqual(channel.handle, "@example")
        XCTAssertEqual(channel.subscriberLabel, "1K subscribers")
        XCTAssertEqual(channel.thumbnails.first?.url.lastPathComponent, "avatar")
        XCTAssertEqual(channel.banner?.url.lastPathComponent, "banner")
        XCTAssertTrue(server.authorizations.allSatisfy { $0 == nil })
    }

    func testSignedInChannelRetainsTVBannerAndDescription() async throws {
        let world = World()
        world.seed()
        let response = fixtureJSON("channel")
        let server = try RustHTTPServer(answers: [200], bodies: [try XCTUnwrap(response.rawValue as? [String: Any])])
        defer { withExtendedLifetime(server) {} }
        let channel = try await world.coreClient(server).channelMetadata(id: channelID)
        let page = ChannelParser.channelPage(from: response, channelID: channelID, command: .browse)
        XCTAssertTrue(server.authorizations.first.flatMap { $0 } != nil)
        XCTAssertEqual(channel.handle, page.channel.handle)
        XCTAssertEqual(channel.subscriberLabel, page.channel.subscriberCountLabel)
        XCTAssertEqual(channel.banner?.url, try XCTUnwrap(page.bannerURL))
        XCTAssertEqual(channel.description, page.description)
    }

    func testUploadsUseThePublicVideosTabAndItsContinuationEvenWhenSignedIn() async throws {
        let world = World()
        world.seed()
        let grid: [[String: Any]] = [
            ["videoRenderer": ["videoId": "abcdefghij2"]],
            ["videoRenderer": ["videoId": "abcdefghij1"]],
            ["continuationItemRenderer": ["continuationEndpoint": ["continuationCommand": ["token": "next+/="]]]],
        ]
        let homeGrid: [[String: Any]] = [
            ["videoRenderer": ["videoId": "abcdefghij9"]],
            ["continuationItemRenderer": ["continuationEndpoint": ["continuationCommand": ["token": "home"]]]],
        ]
        let home: [String: Any] = ["selected": false, "content": ["richGridRenderer": ["contents": homeGrid]]]
        let tab: [String: Any] = ["selected": true, "content": ["richGridRenderer": ["contents": grid]]]
        let tabs = [["tabRenderer": home], ["tabRenderer": tab]]
        let first = ["contents": ["twoColumnBrowseResultsRenderer": ["tabs": tabs]]]
        let last = ["onResponseReceivedActions": [["appendContinuationItemsAction": [
            "continuationItems": [["videoRenderer": ["videoId": "abcdefghij0"]]],
        ]]]]
        let server = try RustHTTPServer(answers: [200, 200], bodies: [first, last])
        defer { withExtendedLifetime(server) {} }
        let client: any YouTubeTVClient = world.coreClient(server)
        let uploads = try await client.uploads(id: channelID)
        XCTAssertEqual(uploads.channelID, channelID)
        XCTAssertEqual(uploads.cards.map(\.id), ["abcdefghij2", "abcdefghij1"])
        XCTAssertEqual(uploads.continuation, "next+/=")
        let next = try await client.uploads(id: channelID, continuation: uploads.continuation)
        XCTAssertEqual(next.cards.map(\.id), ["abcdefghij0"])
        XCTAssertNil(next.continuation)
        XCTAssertEqual(server.authorizations, [nil, nil])
        XCTAssertEqual(server.bodies.first?["browseId"] as? String, channelID)
        XCTAssertEqual(server.bodies.first?["params"] as? String, "EgZ2aWRlb3PyBgQKAjoA")
        XCTAssertNil(server.bodies.last?["browseId"])
        XCTAssertEqual(server.bodies.last?["continuation"] as? String, "next+/=")
    }

    func testCardsShareCatalogResponsesAndKeepRatings() async throws {
        let world = World()
        world.seed()
        let bodies = try ["channel", "watch_next"].map {
            try XCTUnwrap(fixtureJSON($0).rawValue as? [String: Any])
        }
        let server = try RustHTTPServer(answers: [200, 200], bodies: bodies)
        defer { withExtendedLifetime(server) {} }
        let client = world.coreClient(server)
        let home = try await client.channel(id: channelID)
        let details = try await client.video(id: videoID)
        XCTAssertEqual(home.uploadCards.map(\.id), home.page.videos.map(\.id))
        XCTAssertEqual(home.uploadCards.count, 4)
        XCTAssertEqual(details.rating, YouTubeTVRating.none)
        XCTAssertEqual(details.relatedCards.map(\.id), details.related.videos.map(\.id))
        XCTAssertEqual(details.relatedCards.count, 3)
        let cards = try await client.parseCards(json: fixture("search"))
        XCTAssertEqual(cards.count, 5)
        let short = try XCTUnwrap(cards.first { $0.contentType == "LOCKUP_CONTENT_TYPE_SHORT" })
        XCTAssertEqual(short.contentKind.kind, "short")
        XCTAssertEqual(short.contentKind.source, "content_type")
        XCTAssertEqual(server.paths.count, 2)
    }

    func testCardsKeepUnknownVideosButSkipAdsAndNonVideoTiles() async throws {
        let cards = try await World().client.parseCards(json: jsonData(["contents": [
            ["tileRenderer": ["onSelectCommand": ["watchEndpoint": ["videoId": videoID]]]],
            ["tileRenderer": ["contentId": "UCabcdefghi", "contentType": "TILE_CONTENT_TYPE_VIDEO"]],
            ["tileRenderer": ["contentId": "ABabcdefghi", "contentType": "TILE_CONTENT_TYPE_VIDEO"]],
            ["tileRenderer": ["contentId": channelID]],
            ["tileRenderer": ["contentId": "abcdefghij3", "onSelectCommand": ["browseEndpoint": ["browseId": channelID]]]],
            ["tileRenderer": ["contentId": channelID, "contentType": "TILE_CONTENT_TYPE_CHANNEL"]],
            ["tileRenderer": ["contentId": "PLexample", "contentType": "TILE_CONTENT_TYPE_PLAYLIST"]],
            ["adSlotRenderer": ["inFeedAdLayoutRenderer": ["tileRenderer": ["contentId": "advertisement123"]]]],
            ["shelfRenderer": ["title": ["simpleText": "Related"], "content": [
                "videoRenderer": ["videoId": "abcdefghij2", "isPlayable": false],
            ]]],
        ]]))
        XCTAssertEqual(cards.map(\.id), [videoID, "UCabcdefghi", "ABabcdefghi", "abcdefghij2"])
        XCTAssertEqual(cards.first?.contentKind.kind, "unknown")
        XCTAssertNil(cards.first?.durationSeconds)
        XCTAssertNil(cards.first?.isPlayable)
        XCTAssertEqual(cards.last?.shelf?.title, "Related")
        XCTAssertEqual(cards.last?.isPlayable, false)
    }
}
