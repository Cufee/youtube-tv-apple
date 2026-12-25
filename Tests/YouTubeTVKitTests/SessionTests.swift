import XCTest
@testable import YouTubeTVKit

final class SessionTests: XCTestCase {
    private let renewed: [String: Any] = ["access_token": "Access-2", "expires_in": 3600]

    func testFreshAccessTokenIsReused() async throws {
        let world = World()
        world.seed()
        let server = try RustHTTPServer(answers: [200], bodies: [[:]])
        defer { withExtendedLifetime(server) {} }

        _ = try await world.coreClient(server).homeFeed()

        XCTAssertEqual(server.authorizations, ["Bearer Access-1"])
        XCTAssertTrue(world.transport.requests(path: "/o/oauth2/token").isEmpty)
    }

    func testExpiredAccessTokenIsRenewedStoredAndReused() async throws {
        let world = World()
        world.seed(expiresIn: 0)
        world.transport.stub(path: "/o/oauth2/token") { _ in jsonData(self.renewed) }
        let server = try RustHTTPServer(answers: [200, 200], bodies: [[:], [:]])
        defer { withExtendedLifetime(server) {} }
        let client = world.coreClient(server)

        _ = try await client.homeFeed()
        _ = try await client.library()

        let refresh = try XCTUnwrap(world.transport.requests(path: "/o/oauth2/token").first)
        XCTAssertEqual(refresh.bodyValue(["grant_type"]) as? String, "refresh_token")
        XCTAssertEqual(refresh.bodyValue(["refresh_token"]) as? String, "Refresh-1")
        XCTAssertEqual(server.authorizations, ["Bearer Access-2", "Bearer Access-2"])
        XCTAssertEqual(world.store.loadSession(accountID: "page:jane")?.refreshToken, "Refresh-1")
        XCTAssertEqual(world.transport.requests(path: "/o/oauth2/token").count, 1)
    }

    func testRotatedRefreshTokenIsStored() async throws {
        let world = World()
        world.seed(expiresIn: 0)
        world.transport.stub(path: "/o/oauth2/token") { _ in
            jsonData(["access_token": "Access-2", "refresh_token": "Refresh-2", "expires_in": 3600])
        }
        let server = try RustHTTPServer(answers: [200], bodies: [[:]])
        defer { withExtendedLifetime(server) {} }

        _ = try await world.coreClient(server).homeFeed()

        XCTAssertEqual(world.store.loadSession(accountID: "page:jane")?.refreshToken, "Refresh-2")
    }

    func testRejectedRenewalEndsTheSession() async throws {
        let world = World()
        world.seed()
        world.transport.stub(path: "/o/oauth2/token", status: 400) { _ in jsonData(["error": "invalid_grant"]) }
        world.clock.advance(7200)
        let server = try RustHTTPServer(answers: [200], bodies: [[:]])
        defer { withExtendedLifetime(server) {} }

        await assertFails(with: .sessionExpired) {
            _ = try await world.coreClient(server).homeFeed()
        }
        let accounts = try await world.client.accounts()
        XCTAssertTrue(accounts.isEmpty)
        let active = try await world.client.activeAccount()
        XCTAssertNil(active)
    }

    func testUnauthorizedAnswerRenewsTheSessionOnceAndRetries() async throws {
        let world = World()
        world.seed()
        world.transport.stub(path: "/o/oauth2/token") { _ in jsonData(self.renewed) }
        let unauthorized = try JSONSerialization.jsonObject(with: fixture("error_unauthorized")) as! [String: Any]
        let server = try RustHTTPServer(answers: [401, 200], bodies: [unauthorized, [:]])
        defer { withExtendedLifetime(server) {} }

        _ = try await world.coreClient(server).homeFeed()

        XCTAssertEqual(server.authorizations, ["Bearer Access-1", "Bearer Access-2"])
        XCTAssertEqual(world.transport.requests(path: "/o/oauth2/token").count, 1)
    }

    func testSecondUnauthorizedAnswerIsReportedWithoutRenewingAgain() async throws {
        let world = World()
        world.seed()
        world.transport.stub(path: "/o/oauth2/token") { _ in jsonData(self.renewed) }
        let unauthorized = try JSONSerialization.jsonObject(with: fixture("error_unauthorized")) as! [String: Any]
        let server = try RustHTTPServer(answers: [401, 401], bodies: [unauthorized, unauthorized])
        defer { withExtendedLifetime(server) {} }

        do {
            _ = try await world.coreClient(server).homeFeed()
            XCTFail("A second unauthorized answer should fail")
        } catch YouTubeTVError.requestFailed(let status, _) {
            XCTAssertEqual(status, 401)
        }
        XCTAssertEqual(world.transport.requests(path: "/o/oauth2/token").count, 1)
    }

    func testSimultaneousCallsShareOneRenewal() async throws {
        let world = World()
        world.seed(expiresIn: 0)
        world.transport.stub(path: "/o/oauth2/token") { _ in jsonData(self.renewed) }
        let server = try RustHTTPServer(answers: [200, 200], bodies: [[:], [:]])
        defer { withExtendedLifetime(server) {} }
        let client = world.coreClient(server)

        async let feed = client.homeFeed()
        async let library = client.library()
        _ = try await (feed, library)

        XCTAssertEqual(world.transport.requests(path: "/o/oauth2/token").count, 1)
        XCTAssertEqual(server.authorizations, ["Bearer Access-2", "Bearer Access-2"])
    }

    func testEachAccountKeepsItsOwnSession() async throws {
        let world = World()
        world.seed(accountID: "page:jane", name: "Jane", accessToken: "Jane-Access", refreshToken: "Jane-Refresh")
        world.seed(accountID: "page:john", name: "John", accessToken: "John-Access", refreshToken: "John-Refresh")
        let server = try RustHTTPServer(answers: [200, 200], bodies: [[:], [:]])
        defer { withExtendedLifetime(server) {} }
        let client = world.coreClient(server)
        let jane = YouTubeTVAccount(id: "page:jane", name: "Jane")
        let john = YouTubeTVAccount(id: "page:john", name: "John")

        let initial = try await client.activeAccount()
        XCTAssertEqual(initial, john)
        _ = try await client.homeFeed()
        try await client.selectAccount(jane)
        _ = try await client.homeFeed()

        XCTAssertEqual(server.authorizations, ["Bearer John-Access", "Bearer Jane-Access"])
        let accounts = try await client.accounts()
        XCTAssertEqual(accounts, [john, jane])
    }

    func testSignOutRevokesOnlyThatAccountAndDoesNotSwitchToAnother() async throws {
        let world = World()
        world.seed(accountID: "page:jane", name: "Jane", refreshToken: "Jane-Refresh")
        world.seed(accountID: "page:john", name: "John", refreshToken: "John-Refresh", active: false)
        world.transport.stub(path: "/o/oauth2/revoke") { _ in Data() }
        _ = world.store.saveActiveAccountID("page:jane")
        let jane = YouTubeTVAccount(id: "page:jane", name: "Jane")
        let john = YouTubeTVAccount(id: "page:john", name: "John")

        try await world.client.signOut(jane)

        let revoke = try XCTUnwrap(world.transport.requests(path: "/o/oauth2/revoke").first)
        XCTAssertEqual(revoke.bodyString, "token=Jane-Refresh")
        let remaining = try await world.client.accounts()
        XCTAssertEqual(remaining, [john])
        let active = try await world.client.activeAccount()
        XCTAssertNil(active)
        XCTAssertNil(world.store.loadSession(accountID: "page:jane"))
        XCTAssertEqual(world.store.loadSession(accountID: "page:john")?.refreshToken, "John-Refresh")
    }

    func testSigningOutTheOnlyAccountSignsOut() async throws {
        let world = World()
        world.seed()
        world.transport.stub(path: "/o/oauth2/revoke") { _ in Data() }
        let activeAccount = try await world.client.activeAccount()
        let account = try XCTUnwrap(activeAccount)

        try await world.client.signOut(account)

        let accounts = try await world.client.accounts()
        XCTAssertTrue(accounts.isEmpty)
        let active = try await world.client.activeAccount()
        XCTAssertNil(active)
    }

    func testSelectingAnAccountThatIsNotSignedInFails() async throws {
        let world = World()
        await assertFails(with: .unknownAccount) {
            try await world.client.selectAccount(YouTubeTVAccount(id: "page:nobody", name: "Nobody"))
        }
    }

    func testLapsedSessionStillAllowsPublicResults() async throws {
        let world = World()
        world.seed(expiresIn: 0)
        world.transport.stub(path: "/o/oauth2/token", status: 400) { _ in jsonData(["error": "invalid_grant"]) }
        let search = try JSONSerialization.jsonObject(with: fixture("search")) as! [String: Any]
        let server = try RustHTTPServer(answers: [200], bodies: [search])
        defer { withExtendedLifetime(server) {} }

        let page = try await world.coreClient(server).search("lofi")

        XCTAssertEqual(page.videos.count, 5)
        XCTAssertTrue(server.authorizations.allSatisfy { $0 == nil })
    }

    func testSignedOutViewerGetsNoRatingOrSubscriptionState() async throws {
        let world = World()
        let answer = try JSONSerialization.jsonObject(with: fixture("watch_next")) as! [String: Any]
        let server = try RustHTTPServer(answers: [200], bodies: [answer])
        defer { withExtendedLifetime(server) {} }

        let details = try await world.coreClient(server).video(id: "dQw4w9WgXcQ")

        XCTAssertNil(details.rating)
        XCTAssertNil(details.isSubscribed)
    }

    func testSessionsInFilesSurviveAReopenAndArePrivate() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = StoredSession(accessToken: "a", refreshToken: "r", expiresAt: Date(timeIntervalSince1970: 100))
        let store = SavedSessionStore(records: FileRecords(directory: directory))
        XCTAssertTrue(store.saveSession(session, accountID: "../one/two"))
        XCTAssertTrue(store.saveSession(session, accountID: "three"))
        XCTAssertTrue(store.saveActiveAccountID("three"))
        store.deleteSession(accountID: "three")

        let reopened = SavedSessionStore(records: FileRecords(directory: directory))
        XCTAssertEqual(reopened.loadSession(accountID: "../one/two"), session)
        XCTAssertNil(reopened.loadSession(accountID: "three"))
        XCTAssertEqual(reopened.loadActiveAccountID(), "three")
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(files.count, 2)
        for file in files {
            let attributes = try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent(file).path)
            XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        }
    }
}
