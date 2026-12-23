import Foundation
import XCTest
@testable import YouTubeTVKit

final class CatalogAccessTests: XCTestCase {
    func testAccessMatchesRawCardsAndPageItemsWithoutChangingEpisodeKind() async throws {
        func badge(_ style: String) -> [String: Any] {
            ["tileMetadataRenderer": ["lines": [["lineRenderer": ["items": [
                ["lineItemRenderer": ["badge": ["metadataBadgeRenderer": ["style": style]]]],
            ]]]]]]
        }
        func lockup(_ id: String, _ style: String) -> [String: Any] {
            ["lockupViewModel": [
                "contentId": id, "contentType": "LOCKUP_CONTENT_TYPE_VIDEO",
                "metadata": ["lockupMetadataViewModel": ["metadata": ["contentMetadataViewModel": [
                    "metadataRows": [["badges": [["badgeViewModel": ["badgeStyle": style]]]]],
                ]]]],
            ]]
        }
        let entries: [[String: Any]] = [
            ["tileRenderer": [
                "contentId": "episode0001", "contentType": "TILE_CONTENT_TYPE_EPISODE",
                "metadata": badge("BADGE_STYLE_TYPE_YPC"),
            ]],
            ["tileRenderer": [
                "contentId": "episode0002",
                "header": ["tileHeaderRenderer": ["thumbnailOverlays": [badge("BADGE_STYLE_TYPE_YPC")]]],
            ]],
            lockup("episode0003", "BADGE_YPC"),
            ["tileRenderer": [
                "contentId": "exclusive01", "isPlayable": true, "metadata": badge("BADGE_STYLE_TYPE_MEMBERS_ONLY"),
            ]],
            ["tileRenderer": [
                "contentId": "exclusive02", "isPlayable": false,
                "header": ["tileHeaderRenderer": ["thumbnailOverlays": [badge("BADGE_STYLE_TYPE_MEMBERS_ONLY")]]],
            ]],
            lockup("exclusive03", "BADGE_MEMBERS_ONLY"),
            ["videoRenderer": [
                "videoId": "ordinary001", "title": ["simpleText": "Members only or buy and rent?"],
                "badges": [["metadataBadgeRenderer": ["label": "Includes paid promotion"]]],
            ]],
            ["tileRenderer": ["contentId": "ordinary002", "contentType": "TILE_CONTENT_TYPE_EPISODE"]],
        ]
        let data = jsonData(["contents": entries])
        let page = PageParser.page(from: JSON(data: data), command: .browse)
        let cards = try await World().client.parseCards(json: data)
        XCTAssertEqual(page.videos.map(\.id), [
            "episode0001", "episode0002", "episode0003", "exclusive01", "exclusive02", "exclusive03",
            "ordinary001", "ordinary002",
        ])
        XCTAssertEqual(page.videos.map(\.access), [.offer, .offer, .offer, .membersOnly, .membersOnly, .membersOnly, nil, nil])
        XCTAssertEqual(page.videos.map(\.isPlayable), [nil, nil, nil, true, false, nil, nil, nil])
        XCTAssertFalse(page.videos.contains(where: \.isMovie))
        XCTAssertEqual(cards.map(\.id), page.videos.map(\.id))
        XCTAssertEqual(cards.map(\.access), page.videos.map(\.access))
        XCTAssertEqual(cards.map(\.isPlayable), page.videos.map(\.isPlayable))
    }

    func testStorefrontsDoNotLeakAsPlaylistsOrNestedVideos() {
        func browse(_ id: String) -> [String: Any] {
            ["lockupViewModel": [
                "contentId": id,
                "rendererContext": ["commandContext": ["onTap": ["innertubeCommand": [
                    "browseEndpoint": ["browseId": id],
                ]]]],
            ]]
        }
        let preview = ["videoRenderer": ["videoId": "preview0001"]]
        let items: [[String: Any]] = [
            ["tileRenderer": ["contentType": "TILE_CONTENT_TYPE_SHOW", "contentId": "show", "preview": preview]],
            ["lockupViewModel": ["contentType": "LOCKUP_CONTENT_TYPE_SHOW", "contentId": "show", "preview": preview]],
            browse("SCabcdefghijklmnopqrstuv"), browse("MVmovie000001"),
            ["tileRenderer": ["contentType": "TILE_CONTENT_TYPE_CHANNEL", "contentId": "premium",
                "metadata": ["tileMetadataRenderer": ["lines": [["lineRenderer": ["items": [
                    ["lineItemRenderer": ["badge": ["metadataBadgeRenderer": ["style": "BADGE_STYLE_TYPE_YPC"]]]],
                ]]]]]]]],
            ["tileRenderer": ["contentType": "TILE_CONTENT_TYPE_CHANNEL", "contentId": "normal"]],
            ["displayAdRenderer": preview],
            browse("VLPLnormal"),
            ["videoRenderer": ["videoId": "ordinary001"]],
        ]
        let page = PageParser.page(from: JSON(["contents": items]), command: .search)
        XCTAssertEqual(page.playlists.map(\.id), ["PLnormal"])
        XCTAssertEqual(page.channels.map(\.id), ["normal"])
        XCTAssertEqual(page.videos.map(\.id), ["ordinary001"])
    }

    func testLateRestrictionsPreserveEarlierWatchState() throws {
        func page(_ access: YouTubeTVCardAccess?, playable: Bool? = nil, resume: Double? = nil) -> YouTubeTVPage {
            let video = YouTubeTVVideo(
                id: "episode0001", title: "Episode", watchPercent: resume == nil ? nil : 31,
                resumePositionSeconds: resume, contentKind: .init(kind: "video"), access: access, isPlayable: playable
            )
            return YouTubeTVPage(sections: [.init(title: nil, items: [.video(video)])])
        }
        let first = page(nil, resume: 72)
        for playable in [true, false] {
            let more = page(.membersOnly, playable: playable).appending(page(.membersOnly))
            let merged = first.appendingUniqueVideos(more)
            XCTAssertEqual(merged.videos.map(\.access), [.membersOnly])
            XCTAssertEqual(merged.videos.first?.isPlayable, playable)
        }
        let restricted = first.appendingUniqueVideos(page(.membersOnly, playable: true))
        XCTAssertEqual(restricted.videos.map(\.access), [.membersOnly])
        XCTAssertEqual(restricted.videos.first?.isPlayable, true)
        let offered = restricted.appendingUniqueVideos(page(.offer))
            .appendingUniqueVideos(page(.membersOnly, playable: true))
        XCTAssertEqual(offered.videos.map(\.access), [.offer])
        let video = try XCTUnwrap(offered.videos.first)
        XCTAssertNil(video.isPlayable, "A membership verdict does not apply to an offer")
        XCTAssertEqual(video.watchPercent, 31)
        XCTAssertEqual(video.resumePositionSeconds, 72)
    }

    private let videoID = "exclusive01"
    private var allowed: [String: Any] {
        ["playabilityStatus": ["status": "OK"], "videoDetails": ["videoId": videoID]]
    }

    func testClientWithoutMembershipSupportDefaultsToDenied() async throws {
        let client: any YouTubeTVClient = LegacyClient()
        let allowed = try await client.canPlayMembersOnlyVideo(videoID: videoID, accountID: "page:jane")
        XCTAssertFalse(allowed)
    }

    func testOnlyCurrentAccountCanCheckMembership() async throws {
        let server = try RustHTTPServer(
            answers: [200, 200], bodies: [allowed, ["playabilityStatus": ["status": "UNPLAYABLE"]]],
            gatedPlayback: true
        )
        let world = World()
        let client: any YouTubeTVClient = world.coreClient(server)
        await assertFails(with: .notSignedIn) {
            _ = try await client.canPlayMembersOnlyVideo(videoID: videoID, accountID: "page:jane")
        }
        world.seed()
        world.seed(accountID: "other", active: false)
        await assertFails(with: .notSignedIn) {
            _ = try await client.canPlayMembersOnlyVideo(videoID: videoID, accountID: "other")
        }
        XCTAssertTrue(server.paths.isEmpty)
        for expected in [true, false] {
            let verdict = try await client.canPlayMembersOnlyVideo(videoID: videoID, accountID: "page:jane")
            XCTAssertEqual(verdict, expected)
        }
        let path = "/youtubei/v1/player?prettyPrint=false&fields=playabilityStatus/status,videoDetails/videoId"
        XCTAssertEqual(server.paths.filter { $0.hasPrefix("/youtubei/") }, [path, path])
        XCTAssertEqual(server.authorizations.compactMap { $0 }, ["Bearer Access-1", "Bearer Access-1"])
        XCTAssertEqual(server.bodies.compactMap { $0["videoId"] as? String }, [videoID, videoID])
        XCTAssertTrue(world.transport.requests.isEmpty)
    }

    func testMembershipVerdictExpiresEvenWhenOriginalAccountIsReselected() async throws {
        try await checkReselection(status: 200)
    }

    func testReselectingAccountCannotRenewAnOldMembershipRequest() async throws {
        try await checkReselection(status: 401)
    }

    private func checkReselection(status: Int) async throws {
        let server = try RustHTTPServer(answers: [status], bodies: [allowed], gatedPlayback: true, holdResponse: true)
        let world = World()
        world.seed()
        world.seed(accountID: "other", active: false)
        let client = world.coreClient(server)
        let id = videoID
        let pending = Task { try await client.canPlayMembersOnlyVideo(videoID: id, accountID: "page:jane") }
        let deadline = ContinuousClock.now + .seconds(3)
        while server.authorizations.compactMap({ $0 }).isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(server.authorizations.compactMap { $0 }, ["Bearer Access-1"])
        try await client.selectAccount(.init(id: "other", name: "Other"))
        try await client.selectAccount(.init(id: "page:jane", name: "Jane"))
        try server.releaseResponse()
        await assertFails(with: .notSignedIn) { _ = try await pending.value }
        XCTAssertTrue(world.transport.requests.isEmpty)
    }
}

/// An existing client that has no implementation of membership checks.
private struct LegacyClient: YouTubeTVClient {
    func accounts() -> [YouTubeTVAccount] { [] }
    func activeAccount() -> YouTubeTVAccount? { nil }
    func subscribedChannels() -> [YouTubeTVChannel] { [] }
    func selectAccount(_ account: YouTubeTVAccount) {}
    func signOut(_ account: YouTubeTVAccount) {}
    func beginSignIn() throws -> any YouTubeTVSignIn { throw YouTubeTVError.notSignedIn }
    func completeSignIn(_ signIn: any YouTubeTVSignIn) throws -> YouTubeTVAccount { throw YouTubeTVError.notSignedIn }
    func homeFeed() -> YouTubeTVPage { .init(sections: []) }
    func subscriptions() -> YouTubeTVPage { homeFeed() }
    func library() -> YouTubeTVPage { homeFeed() }
    func watchHistory() -> YouTubeTVPage { homeFeed() }
    func likedVideos() -> YouTubeTVPage { homeFeed() }
    func watchLater() -> YouTubeTVPage { homeFeed() }
    func savedPlaylists() -> YouTubeTVPage { homeFeed() }
    func playlist(id: String) -> YouTubeTVPage { homeFeed() }
    func channel(id: String) throws -> YouTubeTVChannelPage { throw YouTubeTVError.notSignedIn }
    func search(_ text: String) -> YouTubeTVPage { homeFeed() }
    func video(id: String) throws -> YouTubeTVVideoDetails { throw YouTubeTVError.notSignedIn }
    func loadMore(_ continuation: YouTubeTVContinuation) -> YouTubeTVPage { homeFeed() }
    func playback(videoID: String) throws -> YouTubeTVPlayback { throw YouTubeTVError.notSignedIn }
    func prepare(videoID: String) {}
    func setRating(_ rating: YouTubeTVRating, forVideo videoID: String) {}
    func subscribe(toChannelID channelID: String) {}
    func unsubscribe(fromChannelID channelID: String) {}
    func addToWatchLater(videoID: String) {}
    func removeFromWatchLater(videoID: String) {}
    func watchTracking(videoID: String, accountID: String) -> YouTubeTVWatchTracking? { nil }
    func report(_ ping: YouTubeTVWatchPing, accountID: String) {}
}
