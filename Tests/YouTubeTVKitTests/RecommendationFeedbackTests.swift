import Foundation
import os
import XCTest
@testable import YouTubeTVKit

final class RecommendationFeedbackTests: XCTestCase {
    private let jane = YouTubeTVAccount(id: "page:jane", name: "Jane")
    private let john = YouTubeTVAccount(id: "page:john", name: "John")
    private let submitted = jsonData(["ok": true, "result": ["processed": true]])
    private let resolved = jsonData(["ok": true, "result": ["feedback_token": "fixture-choice"]])
    private let unauthorized = jsonData(["ok": false, "error": ["code": "auth_required", "status": 401]])

    private func panel(_ tag: String = "PAcontext_menu", params: String = "fixture-panel%3D") -> [String: Any] {
        ["showEngagementPanelEndpoint": ["identifier": ["tag": tag], "globalConfiguration": ["params": params]]]
    }

    private func service(_ title: String, token: String = "fixture-direct", nested: Bool = false,
                         overlay: String = "CLIENT_OVERLAY_TYPE_DISMISSAL_FOLLOW_UP") -> [String: Any] {
        let endpoint: [String: Any] = [
            "feedbackToken": token,
            "actions": [["openClientOverlayAction": ["type": overlay]]],
        ]
        let command = ["feedbackEndpoint": endpoint]
        let serviceEndpoint: [String: Any] = nested ? ["commandExecutorCommand": ["commands": [command]]] : command
        return ["menuServiceItemRenderer": [
            "text": ["runs": [["text": title]]],
            "serviceEndpoint": serviceEndpoint,
        ]]
    }

    private func menu(_ title: String) -> [String: Any] { menu([service(title)]) }

    private func menu(_ items: [[String: Any]]) -> [String: Any] {
        ["showMenuCommand": ["menu": ["menuRenderer": ["items": items]]]]
    }

    private func page(_ commands: [[String: Any]]) -> Data {
        let items: [[String: Any]] = commands.map { command in
            ["tileRenderer": [
                "contentId": "sameVideo01", "onLongPressCommand": command,
                "onSelectCommand": ["feedbackEndpoint": ["feedbackToken": "unrelated"]],
            ]]
        }
        let shelf: [String: Any] = [
            "title": ["simpleText": "Home"],
            "content": ["items": items, "continuations": [["nextContinuationData": ["continuation": "row"]]]],
        ]
        return jsonData(["ok": true, "result": [
            "responseContext": ["visitorData": "fixture-visitor"],
            "contents": [["shelfRenderer": shelf]],
            "continuation": ["nextContinuationData": ["continuation": "page"]],
        ]])
    }

    private final class Script: Sendable {
        let world = World()
        private let recorded = OSAllocatedUnfairLock(initialState: [Data]())
        var calls: [JSON] { recorded.withLock { $0 }.map(JSON.init(data:)) }
        var operations: [String] { calls.compactMap { $0["type"].string } }

        func client(_ answers: [Data], beforeReply: @escaping @Sendable (Int) async -> Void = { _ in }) -> any YouTubeTVClient {
            var environment = world.environment()
            environment.controlCall = { [recorded] data in
                let index = recorded.withLock { $0.append(data); return $0.count - 1 }
                guard answers.indices.contains(index) else { throw YouTubeTVError.invalidResponse }
                await beforeReply(index)
                return answers[index]
            }
            return TVClientCore(configuration: world.configuration, store: world.store, environment: environment)
        }
    }

    func testOnlyThisHomeOccurrenceCarriesTheAction() async throws {
        let script = Script()
        script.world.seed()
        let cards = page([menu("Don't recommend channel"), menu("Not interested"), panel("other"), [:]])
        let client = script.client([cards, submitted, cards])
        let home = try await client.homeFeed()
        XCTAssertEqual(home.videos.map(client.supportsRecommendationFeedback), [false, true, false, false])
        XCTAssertFalse(String(reflecting: home).contains("fixture-direct"))
        let actions: any YouTubeTVAccountActions = client
        let unsupported = try await actions.markNotInterested(in: home.videos[0], accountID: jane.id)
        XCTAssertFalse(unsupported)
        let processed = try await actions.markNotInterested(in: home.videos[1], accountID: jane.id)
        XCTAssertTrue(processed)
        let subscriptions = try await client.subscriptions()
        XCTAssertFalse(subscriptions.videos.contains(where: client.supportsRecommendationFeedback))
        XCTAssertEqual(script.operations, ["browse", "not_interested", "browse"])
        XCTAssertEqual(script.calls[1]["feedback_token"].string, "fixture-direct")
        XCTAssertEqual(script.calls[1]["visitor_data"].string, "fixture-visitor")
        XCTAssertEqual(script.calls[1]["credential"]["access_token"].string, "Access-1")
    }

    func testDirectActionRequiresOneExactTitleAndItsOwnDismissalFollowUp() async throws {
        let script = Script()
        script.world.seed()
        let direct = service("Not interested")
        let unrelated = service("Don't recommend channel", token: "fixture-other")
        let wrongOverlay = service("Not interested", overlay: "CLIENT_OVERLAY_TYPE_ADD_TO_PLAYLIST")
        let cards = page([
            menu([unrelated, direct]),
            menu([direct, wrongOverlay]),
            menu([wrongOverlay, unrelated]),
            menu([service("Not interested", nested: true)]),
            menu("Not interested "),
            menu("Not interested").merging(panel()) { first, _ in first },
        ])
        let client = script.client([cards, submitted])
        let home = try await client.homeFeed()
        XCTAssertEqual(home.videos.map(client.supportsRecommendationFeedback), [true, false, false, false, false, false])
        let processed = try await client.markNotInterested(in: home.videos[0], accountID: jane.id)
        XCTAssertTrue(processed)
        XCTAssertEqual(script.calls.last?["feedback_token"].string, "fixture-direct")
    }

    func testMalformedDirectTokensAndPanelParamsAreUnsupported() async throws {
        let script = Script()
        script.world.seed()
        let malformed = ["", "  ", "a b", "a\tb", "a\u{00A0}b", "a\u{0000}b", "a\u{007F}b"]
        let commands = malformed.flatMap { [menu([service("Not interested", token: $0)]), panel(params: $0)] }
        let client = script.client([page(commands)])
        let home = try await client.homeFeed()
        XCTAssertEqual(home.videos.count, commands.count)
        for video in home.videos {
            XCTAssertFalse(client.supportsRecommendationFeedback(for: video))
            let processed = try await client.markNotInterested(in: video, accountID: jane.id)
            XCTAssertFalse(processed)
        }
        XCTAssertEqual(script.operations, ["browse"])
    }

    func testPanelIsLoadedOnDemandOnPageAndShelfContinuations() async throws {
        let script = Script()
        script.world.seed()
        let cards = page([panel()])
        let noAction = jsonData(["ok": true, "result": [:]])
        let client = script.client([cards, cards, cards, noAction, resolved, submitted])
        let home = try await client.homeFeed()
        let row = try await client.loadMore(XCTUnwrap(home.sections.first?.continuation))
        let more = try await client.loadMore(XCTUnwrap(home.continuation))
        XCTAssertTrue(client.supportsRecommendationFeedback(for: row.videos[0]))
        XCTAssertFalse(String(reflecting: row).contains("fixture-panel"))
        XCTAssertEqual(script.operations, ["browse", "browse", "browse"])
        let absent = try await client.markNotInterested(in: row.videos[0], accountID: jane.id)
        XCTAssertFalse(absent)
        let processed = try await client.markNotInterested(in: more.videos[0], accountID: jane.id)
        XCTAssertTrue(processed)
        XCTAssertEqual(script.operations.suffix(3), ["recommendation_menu", "recommendation_menu", "not_interested"])
        XCTAssertEqual(script.calls[4]["panel_params"].string, "fixture-panel%3D")
        XCTAssertEqual(script.calls[5]["feedback_token"].string, "fixture-choice")
    }

    func testFeedbackAndContinuationsCannotCrossClientsOrAccountTurns() async throws {
        let script = Script()
        script.world.seed()
        script.world.seed(accountID: john.id, name: john.name, active: false)
        let client = script.client([page([menu("Not interested")])])
        let other = script.client([])
        let home = try await client.homeFeed()
        let video = try XCTUnwrap(home.videos.first)
        let more = try XCTUnwrap(home.continuation)
        XCTAssertFalse(other.supportsRecommendationFeedback(for: video))
        await assertFails(with: .notSignedIn) { _ = try await client.markNotInterested(in: video, accountID: john.id) }
        await assertFails(with: .notSignedIn) { _ = try await other.markNotInterested(in: video, accountID: jane.id) }
        await assertFails(with: .notSignedIn) { _ = try await other.loadMore(more) }
        try await client.selectAccount(john)
        try await client.selectAccount(jane)
        await assertFails(with: .notSignedIn) { _ = try await client.markNotInterested(in: video, accountID: jane.id) }
        await assertFails(with: .notSignedIn) { _ = try await client.loadMore(more) }
        XCTAssertEqual(script.operations, ["browse"])
    }

    func testSwitchDuringMenuLookupPreventsSubmission() async throws {
        let script = Script()
        script.world.seed()
        script.world.seed(accountID: john.id, name: john.name, active: false)
        let started = expectation(description: "Menu requested")
        let (wait, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let client = script.client([page([panel()]), resolved]) { index in
            if index == 1 { started.fulfill(); for await _ in wait {} }
        }
        let home = try await client.homeFeed()
        let action = Task { [jane] in try await client.markNotInterested(in: home.videos[0], accountID: jane.id) }
        await fulfillment(of: [started], timeout: 3)
        try await client.selectAccount(john)
        try await client.selectAccount(jane)
        release.finish()
        await assertFails(with: .notSignedIn) { _ = try await action.value }
        XCTAssertEqual(script.operations, ["browse", "recommendation_menu"])
    }

    func testOneRenewalAcrossLookupAndSubmission() async throws {
        let script = Script()
        script.world.seed()
        script.world.transport.stub(path: "/o/oauth2/token") { _ in jsonData(["access_token": "Access-2", "expires_in": 3600]) }
        let client = script.client([page([panel()]), unauthorized, resolved, unauthorized])
        let home = try await client.homeFeed()
        do {
            _ = try await client.markNotInterested(in: home.videos[0], accountID: jane.id)
            XCTFail("Rejected feedback succeeded")
        } catch YouTubeTVError.requestFailed(401, _) {}
        XCTAssertEqual(script.world.transport.requests(path: "/o/oauth2/token").count, 1)
        XCTAssertEqual(script.operations, ["browse", "recommendation_menu", "recommendation_menu", "not_interested"])
        XCTAssertEqual(script.calls.last?["credential"]["access_token"].string, "Access-2")
    }

    func testUnconfirmedSubmissionFailsAndSignOutInvalidatesCard() async throws {
        let script = Script()
        script.world.seed(refreshToken: "")
        let rejected = jsonData(["ok": true, "result": ["processed": false]])
        let client = script.client([page([menu("Not interested")]), rejected])
        let home = try await client.homeFeed()
        let video = try XCTUnwrap(home.videos.first)
        await assertFails(with: .invalidResponse) { _ = try await client.markNotInterested(in: video, accountID: jane.id) }
        try await client.signOut(jane)
        await assertFails(with: .notSignedIn) { _ = try await client.markNotInterested(in: video, accountID: jane.id) }
        XCTAssertEqual(script.operations, ["browse", "not_interested"])
    }
}
