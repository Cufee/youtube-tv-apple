import XCTest
@testable import YouTubeTVKit

final class RequestTests: XCTestCase {
    private func object(_ data: Data) -> [String: Any] {
        try! JSONSerialization.jsonObject(with: data) as! [String: Any]
    }

    func testPersonalRequestsNeedSignIn() async throws {
        let world = World()
        let client = world.client

        await assertFails(with: .notSignedIn) { _ = try await client.homeFeed() }
        await assertFails(with: .notSignedIn) { _ = try await client.subscriptions() }
        await assertFails(with: .notSignedIn) { _ = try await client.library() }
        await assertFails(with: .notSignedIn) { _ = try await client.watchHistory() }
        await assertFails(with: .notSignedIn) { _ = try await client.likedVideos() }
        await assertFails(with: .notSignedIn) { _ = try await client.watchLater() }
        await assertFails(with: .notSignedIn) { _ = try await client.savedPlaylists() }
        await assertFails(with: .notSignedIn) { _ = try await client.subscribedChannels() }
        await assertFails(with: .notSignedIn) { try await client.setRating(.like, forVideo: "v") }
        await assertFails(with: .notSignedIn) { try await client.subscribe(toChannelID: "c") }
        await assertFails(with: .notSignedIn) { try await client.unsubscribe(fromChannelID: "c") }
        await assertFails(with: .notSignedIn) { try await client.addToWatchLater(videoID: "v") }
        await assertFails(with: .notSignedIn) { try await client.removeFromWatchLater(videoID: "v") }
        XCTAssertTrue(world.transport.requests.isEmpty)
    }

    func testPersonalBrowseUsesTheCredentialAndTVShape() async throws {
        let world = World()
        world.seed()
        let server = try RustHTTPServer(answers: [200], bodies: [[:]])
        defer { withExtendedLifetime(server) {} }

        _ = try await world.coreClient(server).homeFeed()

        XCTAssertEqual(server.paths, ["/youtubei/v1/browse?prettyPrint=false"])
        XCTAssertEqual(server.authorizations, ["Bearer Access-1"])
        let body = try XCTUnwrap(server.bodies.first)
        XCTAssertEqual(body["browseId"] as? String, "default")
        let context = try XCTUnwrap(body["context"] as? [String: Any])
        let client = try XCTUnwrap(context["client"] as? [String: Any])
        XCTAssertEqual(client["clientName"] as? String, "TVHTML5")
        XCTAssertEqual(client["clientScreen"] as? String, "WATCH")
        let user = try XCTUnwrap(context["user"] as? [String: Any])
        XCTAssertEqual(user["lockedSafetyMode"] as? Bool, false)
    }

    func testHomeAndContinuationKeepTheKindAndWatchStateOfEachOccurrence() async throws {
        let world = World()
        world.seed()
        let tile: [String: Any] = [
            "contentType": "TILE_CONTENT_TYPE_MOVIE",
            "onSelectCommand": ["watchEndpoint": ["videoId": "sameVideo01", "startTimeSeconds": 123]],
            "header": ["tileHeaderRenderer": ["thumbnailOverlays": [[
                "thumbnailOverlayResumePlaybackRenderer": ["percentDurationWatched": 38],
            ]]]],
        ]
        let items: [[String: Any]] = [
            ["tileRenderer": ["contentId": "sameVideo01"]],
            ["playlistRenderer": ["playlistId": "PL1"]],
            ["tileRenderer": tile],
            ["lockupViewModel": ["contentId": "episode0001", "contentType": "LOCKUP_CONTENT_TYPE_EPISODE"]],
            ["videoRenderer": ["videoId": "ordinary001", "title": ["simpleText": "Movie"], "lengthText": ["simpleText": "2:30:00"]]],
            ["continuationItemRenderer": ["continuationEndpoint": ["continuationCommand": ["token": "shelf+/="]]]],
        ]
        let shelf: [String: Any] = ["title": ["simpleText": "Mixed"], "content": ["items": items]]
        let first: [String: Any] = ["contents": [["shelfRenderer": shelf]], "continuation": ["nextContinuationData": ["continuation": "page-2"]]]
        let more: [[String: Any]] = [
            ["lockupViewModel": ["contentId": "movie000001", "contentType": "LOCKUP_CONTENT_TYPE_MOVIE", "progressPercentage": 61]],
            ["tileRenderer": ["contentId": "short000001", "contentType": "TILE_CONTENT_TYPE_SHORTS"]],
            ["gridMovieRenderer": ["videoId": "movie000002"]],
            ["continuationItemRenderer": ["continuationEndpoint": ["continuationCommand": ["token": "shelf-3"]]]],
        ]
        let next = ["onResponseReceivedActions": [["appendContinuationItemsAction": ["continuationItems": more]]]]
        let server = try RustHTTPServer(answers: [200, 200], bodies: [first, next])
        defer { withExtendedLifetime(server) {} }
        let client: any YouTubeTVClient = world.coreClient(server)
        let page = try await client.homeFeed()
        let section = try XCTUnwrap(page.sections.first)
        XCTAssertEqual(section.title, "Mixed")
        XCTAssertEqual(section.items[1].playlist?.id, "PL1")
        XCTAssertEqual(page.videos.map(\.id), ["sameVideo01", "sameVideo01", "episode0001", "ordinary001"])
        XCTAssertEqual(page.videos.map(\.isMovie), [false, true, false, false])
        XCTAssertEqual(page.videos.first?.contentKind.kind, "unknown")
        XCTAssertNil(page.videos.first?.contentKind.source)
        XCTAssertEqual(page.videos[1].contentKind.source, "content_type")
        XCTAssertEqual(page.videos[1].watchPercent, 38)
        XCTAssertEqual(page.videos[1].resumePositionSeconds, 123)
        XCTAssertEqual(page.continuation?.request.token, "page-2")

        let continued = try await client.loadMore(XCTUnwrap(section.continuation))
        XCTAssertEqual(continued.videos.map(\.contentKind.kind), ["movie", "short", "movie"])
        XCTAssertEqual(continued.videos.first?.watchPercent, 61)
        XCTAssertEqual(continued.videos.last?.contentKind.source, "movie_renderer")
        XCTAssertEqual(continued.continuation?.request.token, "shelf-3")
        XCTAssertEqual(server.bodies.last?["continuation"] as? String, "shelf+/=")
        XCTAssertEqual(server.authorizations, ["Bearer Access-1", "Bearer Access-1"])
    }

    func testHomeMovieDestinationsSurvivePagingAndPreserveWatchPosition() async throws {
        let world = World()
        world.seed()
        func tile(_ id: String, select: [String: Any]) -> [String: Any] {
            ["tileRenderer": [
                "contentType": "TILE_CONTENT_TYPE_VIDEO", "contentId": id, "onSelectCommand": select,
            ]]
        }
        let first: [String: Any] = [
            "contents": [
                tile("movie000001", select: ["watchEndpoint": ["videoId": "movie000001", "startTimeSeconds": 72]]),
                tile("movie000002", select: ["commandExecutorCommand": ["commands": [
                    ["feedbackEndpoint": [:]], ["browseEndpoint": ["browseId": "MVmovie000002"]],
                ]]]),
                tile("review00001", select: ["watchEndpoint": ["videoId": "review00001"]]),
            ],
            "continuation": ["nextContinuationData": ["continuation": "page-2"]],
        ]
        let more = ["continuationContents": ["items": [
            tile("movie000001", select: ["browseEndpoint": ["browseId": "MVmovie000001"]]),
        ]]]
        let server = try RustHTTPServer(answers: [200, 200], bodies: [first, more])
        defer { withExtendedLifetime(server) {} }
        let client = world.coreClient(server)
        let page = try await client.homeFeed()
        XCTAssertEqual(page.videos.map(\.isMovie), [false, true, false])
        let next = try await client.loadMore(XCTUnwrap(page.continuation))
        let merged = page.appendingUniqueVideos(next)
        XCTAssertEqual(merged.videos.map(\.isMovie), [true, true, false])
        XCTAssertEqual(merged.videos.first?.contentKind.source, "movie_endpoint")
        XCTAssertEqual(merged.videos.first?.resumePositionSeconds, 72)
        XCTAssertEqual(server.paths.count, 2)
    }

    func testVisitorDataIsEchoedIntoTheNextControlRequest() async throws {
        let world = World()
        world.seed()
        let first = ["responseContext": ["visitorData": "VIS-1"]]
        let server = try RustHTTPServer(answers: [200, 200], bodies: [first, [:]])
        defer { withExtendedLifetime(server) {} }
        let client = world.coreClient(server)

        _ = try await client.homeFeed()
        _ = try await client.library()

        let context = try XCTUnwrap(server.bodies.last?["context"] as? [String: Any])
        let clientDetails = try XCTUnwrap(context["client"] as? [String: Any])
        XCTAssertEqual(clientDetails["visitorData"] as? String, "VIS-1")
    }

    func testLibraryRequestsUseTheirBrowseIDs() async throws {
        let world = World()
        world.seed()
        let server = try RustHTTPServer(answers: Array(repeating: 200, count: 7), bodies: Array(repeating: [:], count: 7))
        defer { withExtendedLifetime(server) {} }
        let client = world.coreClient(server)

        _ = try await client.subscriptions()
        _ = try await client.subscribedChannels()
        _ = try await client.library()
        _ = try await client.watchHistory()
        _ = try await client.likedVideos()
        _ = try await client.watchLater()
        _ = try await client.savedPlaylists()

        XCTAssertEqual(server.bodies.map { $0["browseId"] as? String }, [
            "FEsubscriptions", "FEchannels", "FElibrary", "FEhistory", "VLLL", "VLWL", "FEplaylist_aggregation",
        ])
    }

    func testPublicCatalogRequests() async throws {
        let world = World()
        let server = try RustHTTPServer(
            answers: [200, 200, 200, 200],
            bodies: [object(fixture("search")), [:], [:], object(fixture("watch_next"))]
        )
        defer { withExtendedLifetime(server) {} }
        let client = world.coreClient(server)

        _ = try await client.search("  lofi hip hop  ")
        _ = try await client.channel(id: "UCWWE")
        _ = try await client.playlist(id: "PL123")
        _ = try await client.video(id: "dQw4w9WgXcQ")
        _ = try await client.search("   ")

        XCTAssertEqual(server.paths, [
            "/youtubei/v1/search?prettyPrint=false",
            "/youtubei/v1/browse?prettyPrint=false",
            "/youtubei/v1/browse?prettyPrint=false",
            "/youtubei/v1/next?prettyPrint=false",
        ])
        XCTAssertEqual(server.bodies[0]["query"] as? String, "lofi hip hop")
        XCTAssertEqual(server.bodies[1]["browseId"] as? String, "UCWWE")
        XCTAssertEqual(server.bodies[1]["params"] as? String, TVClient.channelVideosParams)
        XCTAssertEqual(server.bodies[2]["browseId"] as? String, "VLPL123")
        XCTAssertEqual(server.bodies[3]["videoId"] as? String, "dQw4w9WgXcQ")
        XCTAssertTrue(server.authorizations.allSatisfy { $0 == nil })
    }

    func testLoadMoreContinuesTheOriginatingRequest() async throws {
        let world = World()
        let server = try RustHTTPServer(
            answers: [200, 200],
            bodies: [object(fixture("search")), object(fixture("continuation_append"))]
        )
        defer { withExtendedLifetime(server) {} }
        let client = world.coreClient(server)

        let first = try await client.search("lofi")
        let continuation = try XCTUnwrap(first.sections[1].continuation)
        let next = try await client.loadMore(continuation)

        XCTAssertEqual(next.videos.map(\.id), ["mmmmmmmmmm1", "mmmmmmmmmm2"])
        XCTAssertEqual(server.paths.last, "/youtubei/v1/search?prettyPrint=false")
        XCTAssertEqual(server.bodies.last?["continuation"] as? String, "SEARCH-SHELF-2")
        XCTAssertNil(server.bodies.last?["query"])
        XCTAssertEqual(next.continuation?.request.token, "PAGE-3")
    }

    func testActionsUseTheControlAPI() async throws {
        let world = World()
        world.seed()
        let server = try RustHTTPServer(answers: Array(repeating: 200, count: 7), bodies: Array(repeating: [:], count: 7))
        defer { withExtendedLifetime(server) {} }
        let client = world.coreClient(server)

        try await client.setRating(.like, forVideo: "v1")
        try await client.setRating(.dislike, forVideo: "v1")
        try await client.setRating(.none, forVideo: "v1")
        try await client.subscribe(toChannelID: "UC1")
        try await client.unsubscribe(fromChannelID: "UC1")
        try await client.addToWatchLater(videoID: "v1")
        try await client.removeFromWatchLater(videoID: "v1")

        XCTAssertEqual(server.paths, [
            "/youtubei/v1/like/like?prettyPrint=false",
            "/youtubei/v1/like/dislike?prettyPrint=false",
            "/youtubei/v1/like/removelike?prettyPrint=false",
            "/youtubei/v1/subscription/subscribe?prettyPrint=false",
            "/youtubei/v1/subscription/unsubscribe?prettyPrint=false",
            "/youtubei/v1/browse/edit_playlist?prettyPrint=false",
            "/youtubei/v1/browse/edit_playlist?prettyPrint=false",
        ])
        XCTAssertEqual(server.bodies[0]["target"] as? [String: String], ["videoId": "v1"])
        XCTAssertEqual(server.bodies[3]["channelIds"] as? [String], ["UC1"])
        XCTAssertEqual(server.bodies[5]["playlistId"] as? String, "WL")
        XCTAssertTrue(server.authorizations.allSatisfy { $0 == "Bearer Access-1" })
    }

    func testAction401IsRenewedAndRetriedOnce() async throws {
        let world = World()
        world.seed()
        world.transport.stub(path: "/o/oauth2/token") { _ in
            jsonData(["access_token": "Access-2", "refresh_token": "Refresh-2", "expires_in": 3600])
        }
        let server = try RustHTTPServer(answers: [401, 200], bodies: [[:], [:]])
        defer { withExtendedLifetime(server) {} }

        try await world.coreClient(server).setRating(.like, forVideo: "v1")

        XCTAssertEqual(server.authorizations, ["Bearer Access-1", "Bearer Access-2"])
        XCTAssertEqual(world.transport.requests(path: "/o/oauth2/token").count, 1)
    }

    func testCatalogDoesNotAcquireOneAccountAndRequestAnother() async throws {
        let world = World()
        world.seed(accountID: "page:jane", name: "Jane", expiresIn: 0)
        world.seed(accountID: "page:john", name: "John", active: false)
        let john = YouTubeTVAccount(id: "page:john", name: "John")
        world.transport.stub(path: "/o/oauth2/token") { _ in
            _ = world.store.saveActiveAccountID("page:john")
            return jsonData(["access_token": "Jane-Renewed", "expires_in": 3600])
        }
        let server = try RustHTTPServer(answers: [200], bodies: [[:]])
        defer { withExtendedLifetime(server) {} }
        let client = world.coreClient(server)

        await assertFails(with: .notSignedIn) { _ = try await client.homeFeed() }

        let active = try await client.activeAccount()
        XCTAssertEqual(active, john)
        XCTAssertTrue(server.paths.isEmpty)
    }

    func testCatalogRetryCannotSwitchAccountsAfterA401() async throws {
        let world = World()
        world.seed(accountID: "page:jane", name: "Jane")
        world.seed(accountID: "page:john", name: "John", active: false)
        let john = YouTubeTVAccount(id: "page:john", name: "John")
        world.transport.stub(path: "/o/oauth2/token") { _ in
            _ = world.store.saveActiveAccountID("page:john")
            return jsonData(["access_token": "Jane-Renewed", "expires_in": 3600])
        }
        let unauthorized = try JSONSerialization.jsonObject(with: fixture("error_unauthorized")) as! [String: Any]
        let server = try RustHTTPServer(answers: [401, 200], bodies: [unauthorized, [:]])
        defer { withExtendedLifetime(server) {} }
        let client = world.coreClient(server)

        await assertFails(with: .notSignedIn) { _ = try await client.homeFeed() }

        let active = try await client.activeAccount()
        XCTAssertEqual(active, john)
        XCTAssertEqual(server.paths.count, 1, "The renewed credential must not be retried as the other account")
    }

    func testUpstreamErrorsAreReported() async throws {
        let world = World()
        let server = try RustHTTPServer(answers: [404], bodies: [object(fixture("error_not_found"))])
        defer { withExtendedLifetime(server) {} }

        await assertFails(with: .requestFailed(statusCode: 404, message: "YouTube refused the request (HTTP 404): Requested entity was not found.")) {
            _ = try await world.coreClient(server).playlist(id: "PLmissing")
        }
    }

    func testCancellationStopsWaiting() async throws {
        let world = World()
        world.transport.stub(path: "/o/oauth2/device/code") { _ in
            jsonData(["device_code": "D", "user_code": "A-B-C", "expires_in": 600])
        }
        world.transport.stub(path: "/o/oauth2/token") { _ in jsonData(["error": "authorization_pending"]) }
        let client = TVClientCore(
            configuration: world.configuration,
            store: world.store,
            environment: ClientEnvironment(transport: world.transport, clock: .live)
        )
        let signIn = try await client.beginSignIn()
        let task = Task { try await client.completeSignIn(signIn) }
        try await Task.sleep(for: .milliseconds(50))

        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected.
        }
    }
}
