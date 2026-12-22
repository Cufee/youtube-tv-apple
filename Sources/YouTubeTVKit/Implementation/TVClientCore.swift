import Foundation
import AVFoundation

/// Endpoints a client needs besides the ones in `YouTubeTVConfiguration`.
struct ClientEnvironment: Sendable {
    var transport: (any HTTPTransport)?
    /// The TV app page carries the current client version and the player script's location.
    var tvAppPageURL = URL(string: "https://www.youtube.com/tv")!
    /// The player script is served from the site's root.
    var tvAppSiteURL = URL(string: "https://www.youtube.com")!
    var clock = ClientClock.live
    /// Solves YouTube's n-parameter challenges. The live one runs yt-dlp's solver in JavaScriptCore.
    var solveNSig: @Sendable (_ challenges: [String], _ playerScript: String) async throws -> [String: String] = {
        try await NSigSolver.solve($0, playerScript: $1)
    }
    /// Solves encrypted signatures with the same player script.
    var solveSignature: @Sendable (_ challenges: [String], _ playerScript: String) async throws -> [String: String] = {
        try await NSigSolver.solve($0, playerScript: $1, kind: .signature)
    }
    /// Whether separate streams are served through the live client's loopback HLS origin.
    var servesHLS = true
    /// Overrides the Rust core's YouTube base URL, for hosts testing the C ABI directly.
    var rustAuthBaseURL: String?
    /// Receives sanitized playback-source decisions. No tokens or signed URLs are included.
    var diagnostic: (@Sendable (String) -> Void)?

    static let live = ClientEnvironment()

    func diagnostic(_ diagnostic: (@Sendable (String) -> Void)?) -> ClientEnvironment {
        var environment = self
        environment.diagnostic = diagnostic
        return environment
    }
}

/// The implementation of `YouTubeTVClient`.
/// All state is confined to this actor: the signed-in accounts, the visitor data YouTube
/// last sent back, and the values the TV player page provides.
actor TVClientCore: YouTubeTVClient {
    private let store: any SessionStore
    private let oauth: OAuthClient
    private let transport: any HTTPTransport
    private let api: InnerTubeAPI
    private let tvAppPageURL: URL
    private let tvAppSiteURL: URL
    private let clock: ClientClock

    private var clientVersion = TVClient.clientVersion
    private var visitorData: String?
    private var signatureTimestamp: (value: Int, fetchedAt: Date)?
    private var downgradedSignatureTimestamp: (value: Int, fetchedAt: Date)?
    private var downgradedPlayerScript: (source: String, fetchedAt: Date)?
    /// Counts the changes of the account in use: each sign-in, switch and sign-out starts the
    /// next turn. Watch reports belong to the turn their tracking was issued in.
    private var accountTurn = 0
    private var refreshTasks: [String: Task<StoredSession, Error>] = [:]
    private let solveNSig: @Sendable (_ challenges: [String], _ playerScript: String) async throws -> [String: String]
    private let solveSignature: @Sendable (_ challenges: [String], _ playerScript: String) async throws -> [String: String]
    private let servesHLS: Bool
    private let rustAuthBaseURL: String?
    private let diagnostic: (@Sendable (String) -> Void)?
    /// The tracking values of the last playback answer for each video, by account turn.
    private var playbackTracking: [String: (tracking: YouTubeTVWatchTracking, turn: Int, at: Date)] = [:]
    private var playbackTasks: [String: (turn: Int, task: Task<YouTubeTVPlayback, Error>)] = [:]
    private var playbackCache: [String: (playback: YouTubeTVPlayback, turn: Int, at: Date)] = [:]
    /// Retains the loopback origin of the selected account HLS for as long as the client lives.

    private static let signatureTimestampLifetime: TimeInterval = 6 * 60 * 60
    private static let playbackTrackingLifetime: TimeInterval = 30 * 60

    /// A sign-in in progress, together with what the library needs to finish it.
    private struct TVSignIn: YouTubeTVSignIn {
        let userCode: String
        let verificationURL: URL
        let expiresAt: Date
        let deviceCode: String
        let pollInterval: TimeInterval
    }

    private static let playerReloadRequested = YouTubeTVError.requestFailed(
        statusCode: nil,
        message: "YouTube asked to reload the player."
    )
    private static let storageFailure = YouTubeTVError.requestFailed(
        statusCode: nil,
        message: "The sign-in session could not be stored."
    )

    static func live(_ configuration: YouTubeTVConfiguration) -> TVClientCore {
        TVClientCore(
            configuration: configuration,
            store: KeychainSessionStore(service: configuration.keychainServiceName),
            environment: .live.diagnostic(configuration.diagnostic)
        )
    }

    init(configuration: YouTubeTVConfiguration, store: any SessionStore, environment: ClientEnvironment) {
        let transport = environment.transport ?? URLSessionTransport(session: configuration.urlSession)
        self.store = store
        self.transport = transport
        self.oauth = OAuthClient(
            transport: transport,
            baseURL: configuration.authBaseURL,
            clientID: TVClient.oauthClientID,
            clientSecret: TVClient.oauthClientSecret,
            scope: TVClient.oauthScope
        )
        self.api = InnerTubeAPI(baseURL: configuration.apiBaseURL)
        self.tvAppPageURL = environment.tvAppPageURL
        self.tvAppSiteURL = environment.tvAppSiteURL
        self.clock = environment.clock
        self.solveNSig = environment.solveNSig
        self.solveSignature = environment.solveSignature
        self.servesHLS = environment.servesHLS
        self.rustAuthBaseURL = environment.rustAuthBaseURL
        self.diagnostic = environment.diagnostic
    }

    // MARK: - Accounts

    func accounts() async throws -> [YouTubeTVAccount] {
        store.loadAccounts()
    }

    func activeAccount() async throws -> YouTubeTVAccount? {
        guard let accountID = store.loadActiveAccountID() else { return nil }
        return store.loadAccounts().first { $0.id == accountID }
    }

    func selectAccount(_ account: YouTubeTVAccount) async throws {
        guard store.loadAccounts().contains(where: { $0.id == account.id }) else {
            throw YouTubeTVError.unknownAccount
        }
        guard saveActiveAccountID(account.id) else { throw Self.storageFailure }
    }

    /// Every change of the account in use goes through here, so each starts a new turn.
    private func saveActiveAccountID(_ accountID: String?) -> Bool {
        accountTurn += 1
        playbackTracking.removeAll()
        playbackCache.removeAll()
        playbackTasks.removeAll()
        return store.saveActiveAccountID(accountID)
    }

    func signOut(_ account: YouTubeTVAccount) async throws {
        guard store.loadAccounts().contains(where: { $0.id == account.id }) else {
            throw YouTubeTVError.unknownAccount
        }
        // Its turn ends now, before the session is revoked, which is waited for: nothing more is
        // reported as the account from here on.
        if store.loadActiveAccountID() == account.id { accountTurn += 1 }
        if let session = store.loadSession(accountID: account.id), !session.refreshToken.isEmpty {
            try? await oauth.revoke(session.refreshToken)
        }
        store.deleteSession(accountID: account.id)
        let remaining = store.loadAccounts().filter { $0.id != account.id }
        guard store.saveAccounts(remaining) else { throw Self.storageFailure }
        // Another account is never made active on the user's behalf.
        if store.loadActiveAccountID() == account.id {
            guard saveActiveAccountID(nil) else { throw Self.storageFailure }
        }
    }

    // MARK: - Sign-in

    func beginSignIn() async throws -> any YouTubeTVSignIn {
        let grant = try await oauth.requestDeviceCode(
            deviceID: UUID().uuidString.lowercased(),
            deviceModel: TVClient.deviceModel,
            now: clock.now()
        )
        return TVSignIn(
            userCode: grant.userCode,
            verificationURL: grant.verificationURL,
            expiresAt: grant.expiresAt,
            deviceCode: grant.deviceCode,
            pollInterval: grant.pollInterval
        )
    }

    func completeSignIn(_ signIn: any YouTubeTVSignIn) async throws -> YouTubeTVAccount {
        // Only a sign-in this library started carries what finishing it needs.
        guard let signIn = signIn as? TVSignIn else {
            throw YouTubeTVError.invalidResponse
        }
        var interval = signIn.pollInterval
        while clock.now() < signIn.expiresAt {
            try await clock.sleep(interval)
            let grant: TokenGrant
            do {
                grant = try await oauth.exchangeDeviceCode(signIn.deviceCode, now: clock.now())
            } catch OAuthError.pending {
                continue
            } catch OAuthError.slowDown {
                interval += 5
                continue
            } catch {
                throw Self.signInFailure(error)
            }
            return try await adopt(grant)
        }
        throw YouTubeTVError.signInExpired
    }

    private static func signInFailure(_ error: any Error) -> YouTubeTVError {
        switch error as? OAuthError {
        case .declined:
            return .signInDeclined
        case .expired:
            return .signInExpired
        case .rejected(let statusCode, let message):
            return .requestFailed(statusCode: statusCode, message: message)
        case .invalidResponse:
            return .invalidResponse
        default:
            return error as? YouTubeTVError ?? .invalidResponse
        }
    }

    /// Stores a fresh session together with the account it belongs to.
    ///
    /// YouTube's answer about the account gives the account its name. YouTube has already issued
    /// the session by then, so the session is kept even when that answer cannot be read: being
    /// signed in matters more than the account's name, which is then "YouTube account".
    private func adopt(_ grant: TokenGrant) async throws -> YouTubeTVAccount {
        let identity = (try? await resolveAccount(accessToken: grant.accessToken)) ?? nil
        let account = identity?.account ?? YouTubeTVAccount(id: UUID().uuidString.lowercased(), name: "YouTube account")
        guard store.saveSession(
            StoredSession(
                accessToken: grant.accessToken,
                refreshToken: grant.refreshToken ?? "",
                expiresAt: grant.expiresAt,
                pageID: identity?.pageID
            ),
            accountID: account.id
        ) else {
            throw Self.storageFailure
        }
        var accounts = store.loadAccounts().filter { $0.id != account.id }
        accounts.insert(account, at: 0)
        guard store.saveAccounts(accounts), saveActiveAccountID(account.id) else {
            throw Self.storageFailure
        }
        return account
    }

    /// Asks YouTube which account a session belongs to, the way the TV app does. The answer
    /// also names the account's page, which later requests send back.
    private func resolveAccount(accessToken: String) async throws -> AccountIdentity.Identity? {
        let list = try await call(
            .accountsList,
            body: ["accountReadMask": ["returnOwner": true, "returnBrandAccounts": true, "returnPersonaAccounts": false]],
            session: StoredSession(accessToken: accessToken, refreshToken: "", expiresAt: .distantFuture)
        )
        return AccountIdentity.account(inAccountsList: list)
    }

    // MARK: - Personal content

    func homeFeed() async throws -> YouTubeTVPage {
        try await protectedPage(body: ["browseId": TVClient.BrowseID.home])
    }

    func subscriptions() async throws -> YouTubeTVPage {
        try await protectedPage(body: ["browseId": TVClient.BrowseID.subscriptions])
    }

    func library() async throws -> YouTubeTVPage {
        try await protectedPage(body: ["browseId": TVClient.BrowseID.library])
    }

    func watchHistory() async throws -> YouTubeTVPage {
        try await protectedPage(body: ["browseId": TVClient.BrowseID.history])
    }

    func likedVideos() async throws -> YouTubeTVPage {
        try await protectedPage(body: ["browseId": TVClient.BrowseID.likedVideos])
    }

    func watchLater() async throws -> YouTubeTVPage {
        try await protectedPage(body: ["browseId": TVClient.BrowseID.watchLater])
    }

    func savedPlaylists() async throws -> YouTubeTVPage {
        try await protectedPage(body: ["browseId": TVClient.BrowseID.savedPlaylists])
    }

    func subscribedChannels() async throws -> [YouTubeTVChannel] {
        let expectedAccountID = store.loadActiveAccountID()
        let session = try await requireSession()
        let body = ["browseId": TVClient.BrowseID.subscribedChannels]
        let json = try await rustCallRefreshing(.browse, body: body, session: session, expectedAccountID: expectedAccountID)
        return page(from: json, command: .browse).channels
    }

    private func protectedPage(body: [String: Any]) async throws -> YouTubeTVPage {
        let expectedAccountID = store.loadActiveAccountID()
        let session = try await requireSession()
        let json = try await rustCallRefreshing(.browse, body: body, session: session, expectedAccountID: expectedAccountID)
        return page(from: json, command: .browse)
    }

    // MARK: - Catalog

    func playlist(id: String) async throws -> YouTubeTVPage {
        let json = try await personalCall(.browse, body: ["browseId": TVClient.playlistBrowseID(id)])
        return page(from: json, command: .browse)
    }

    func channel(id: String) async throws -> YouTubeTVChannelPage {
        let json = try await personalCall(
            .browse,
            body: ["browseId": id, "params": TVClient.channelVideosParams]
        )
        var channel = ChannelParser.channelPage(from: json, channelID: id, command: .browse)
        channel.uploadCards = (try? await RustCore.cards(json.parserRequest("parse_cards"))) ?? []
        return channel
    }

    func videoMetadata(id: String, parts: [YouTubeTVVideoPart]) async throws -> YouTubeTVVideoMetadata {
        let json = try await personalCall(.video, body: ["video_id": id, "parts": parts.map(\.rawValue)])
        return try json.decodeMetadata()
    }

    func channelMetadata(id: String) async throws -> YouTubeTVChannelMetadata {
        let json = try await personalCall(.channel, body: ["channel_id": id])
        return try json.decodeMetadata()
    }

    func search(_ text: String) async throws -> YouTubeTVPage {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return YouTubeTVPage(sections: []) }
        let json = try await personalCall(.search, body: ["query": query])
        return page(from: json, command: .search)
    }

    func video(id: String) async throws -> YouTubeTVVideoDetails {
        let expectedAccountID = store.loadActiveAccountID()
        let session = try? await signedInSession()
        let body: [String: Any] = ["videoId": id, "contentCheckOk": true, "racyCheckOk": true]
        let json = try await rustCallRefreshing(.next, body: body, session: session, expectedAccountID: expectedAccountID)
        guard var details = WatchNextParser.details(from: json, command: .next, isSignedIn: session != nil) else {
            throw YouTubeTVError.invalidResponse
        }
        details.relatedCards = (try? await RustCore.cards(json.parserRequest("parse_cards"))) ?? []
        return details
    }

    func loadMore(_ continuation: YouTubeTVContinuation) async throws -> YouTubeTVPage {
        let json = try await personalCall(continuation.request.command, body: ["continuation": continuation.request.token])
        return page(from: json, command: continuation.request.command)
    }

    /// Calls that work for everyone. A signed-in viewer gets personal results; a viewer whose
    /// session has lapsed gets public results rather than an error.
    private func personalCall(_ command: InnerTubeCommand, body: [String: Any]) async throws -> JSON {
        let expectedAccountID = store.loadActiveAccountID()
        let session = try? await signedInSession()
        return try await rustCallRefreshing(command, body: body, session: session, expectedAccountID: expectedAccountID)
    }

    private func coreCredential(_ session: StoredSession) -> [String: Any] {
        var credential: [String: Any] = [
            "access_token": session.accessToken,
            "expires_at": Int(session.expiresAt.timeIntervalSince1970),
            "page_id": session.pageID as Any,
        ]
        if !session.refreshToken.isEmpty {
            credential["refresh_token"] = session.refreshToken
        }
        return credential
    }

    /// Asks the portable core for an InnerTube page. The host owns the credential and models.
    private func rustCall(
        _ command: InnerTubeCommand,
        body: [String: Any],
        session: StoredSession?
    ) async throws -> JSON {
        var request: [String: Any]
        if command == .video || command == .channel {
            request = body
        } else {
            request = ["body": body, "client_version": clientVersion, "user_agent": HTTP.tvUserAgent]
        }
        request["type"] = command.rawValue
        request["visitor_data"] = visitorData ?? ""
        if let rustAuthBaseURL {
            request["config"] = ["auth_base_url": rustAuthBaseURL, "site_base_url": rustAuthBaseURL]
        }
        if let session {
            request["credential"] = coreCredential(session)
        }
        let json = try RustCore.object(from: try await RustCore.control(try JSONSerialization.data(withJSONObject: request)))
        if let visitor = json["responseContext"]["visitorData"].string, !visitor.isEmpty {
            visitorData = visitor
        }
        return json
    }

    /// The same call, with the session renewed once when YouTube says it has lapsed. The retry
    /// stays on the account that received the 401 even if the active account changes meanwhile.
    private func rustCallRefreshing(
        _ command: InnerTubeCommand,
        body: [String: Any],
        session: StoredSession?,
        expectedAccountID: String?
    ) async throws -> JSON {
        do {
            if session != nil, store.loadActiveAccountID() != expectedAccountID {
                throw YouTubeTVError.notSignedIn
            }
            return try await rustCall(command, body: body, session: session)
        } catch YouTubeTVError.requestFailed(let statusCode, _) where statusCode == 401 && session != nil {
            guard let expectedAccountID, store.loadActiveAccountID() == expectedAccountID else {
                throw YouTubeTVError.notSignedIn
            }
            let renewed = try await renewSession(accountID: expectedAccountID)
            guard store.loadActiveAccountID() == expectedAccountID else {
                throw YouTubeTVError.notSignedIn
            }
            return try await rustCall(command, body: body, session: renewed)
        }
    }

    /// Sends one watch report through the portable Rust core, which builds the query YouTube's
    /// stats server reads.
    private func rustReport(_ ping: YouTubeTVWatchPing, session: StoredSession) async throws {
        var report: [String: Any] = [
            "video_id": ping.tracking.videoID,
            "playback_nonce": ping.playbackNonce,
            "event_id": ping.tracking.eventID,
            "visitor_monitoring": ping.tracking.visitorMonitoring,
            "origin": ping.tracking.origin,
            "duration_seconds": ping.durationSeconds,
            "is_final": ping.isFinal,
        ]
        switch ping.kind {
        case .started(let at):
            report["kind"] = "started"
            report["at_seconds"] = at
        case .watched(let from, let to):
            report["kind"] = "watched"
            report["from_seconds"] = from
            report["to_seconds"] = to
        }
        let request: [String: Any] = [
            "type": "watch_report",
            "credential": coreCredential(session),
            "visitor_data": visitorData ?? "",
            "report": report,
            "config": ["site_base_url": rustAuthBaseURL ?? tvAppSiteURL.absoluteString],
        ]
        _ = try RustCore.object(from: try await RustCore.control(try JSONSerialization.data(withJSONObject: request)))
    }

    /// Calls that only make sense signed in.
    private func requireSession() async throws -> StoredSession {
        guard let session = try await signedInSession() else {
            throw YouTubeTVError.notSignedIn
        }
        return session
    }

    // MARK: - Playback

    /// Starts the same core-player resolution used by playback, with an optional credential.
    func prepare(videoID: String) async {
        _ = playbackTask(videoID: videoID)
    }

    private func playbackTask(videoID: String) -> Task<YouTubeTVPlayback, Error> {
        if let existing = playbackTasks[videoID], existing.turn == accountTurn {
            return existing.task
        }
        let turn = accountTurn
        let task = Task { [weak self] in
            guard let self else { throw CancellationError() }
            defer { await self.clearPlaybackTask(videoID: videoID, turn: turn) }
            let playback = try await self.resolvePlayback(videoID: videoID, turn: turn)
            await self.cacheResolved(playback, videoID: videoID, turn: turn)
            return playback
        }
        playbackTasks[videoID] = (turn, task)
        return task
    }

    private func cacheResolved(_ playback: YouTubeTVPlayback, videoID: String, turn: Int) {
        guard accountTurn == turn else { return }
        playbackTasks[videoID] = nil
        playbackCache[videoID] = (playback, turn, clock.now())
    }

    private func clearPlaybackTask(videoID: String, turn: Int) {
        if playbackTasks[videoID]?.turn == turn {
            playbackTasks[videoID] = nil
        }
    }

    func playback(videoID: String) async throws -> YouTubeTVPlayback {
        try await playback(videoID: videoID, onFailure: { _ in })
    }

    func playback(
        videoID: String, onFailure: @Sendable (YouTubeTVPlaybackFailure) -> Void
    ) async throws -> YouTubeTVPlayback {
        if let cached = playbackCache[videoID], cached.turn == accountTurn,
           cached.at <= clock.now(), cached.playback.expiresAt.timeIntervalSince(clock.now()) > 120,
           clock.now().timeIntervalSince(cached.at) < 600 {
            return cached.playback
        }
        do {
            return try await playbackTask(videoID: videoID).value
        } catch let failure as ResolutionFailure {
            if !Task.isCancelled { onFailure(failure.report) }
            throw failure.original
        }
    }

    private func resolvePlayback(videoID: String, turn: Int) async throws -> YouTubeTVPlayback {
        var report = YouTubeTVPlaybackFailure()
        do {
            guard accountTurn == turn else { throw YouTubeTVError.notSignedIn }
            let accountID = store.loadActiveAccountID()
            let session = try? await signedInSession()
            let playback = try await rustPlayback(
                videoID: videoID,
                session: session,
                accountID: session == nil ? nil : accountID,
                turn: turn,
                report: &report
            )
            note("core", playback)
            guard accountTurn == turn else { throw YouTubeTVError.notSignedIn }
            guard try await isServed(playback, report: &report) else {
                throw YouTubeTVError.streamsUnavailable
            }
            report.stage = .resolution
            guard accountTurn == turn else { throw YouTubeTVError.notSignedIn }
            if playback.authorizedAccountID != nil, let tracking = playback.watchTracking {
                remember(tracking, videoID: videoID)
            }
            return playback
        } catch {
            if error is CancellationError { throw error }
            let failure = report.classifying(error)
            diagnostic?("playback source failed: core \(failure.stage.rawValue) \(failure.category.rawValue)")
            throw ResolutionFailure(original: error, report: failure)
        }
    }

    private func note(_ source: String, _ playback: YouTubeTVPlayback) {
        let height = playback.hlsManifest?.maxHeight ?? playback.formats.last?.height ?? 0
        diagnostic?("playback source: \(source) hls=\(playback.hlsManifest != nil) height=\(height) formats=\(playback.formats.count)")
    }

    /// Asks the stream server for the first bytes of the address a player would open. YouTube
    /// sometimes issues addresses it then refuses, and a player cannot do anything with those.
    private func isServed(_ playback: YouTubeTVPlayback, report: inout YouTubeTVPlaybackFailure) async throws -> Bool {
        let address: URL?
        if playback.hlsManifest?.url.scheme == "yttv-hls" {
            address = playback.formats.first(where: {
                $0.content == .videoOnly && ($0.mimeType ?? "").hasPrefix("video/mp4")
            })?.url
        } else {
            address = playback.hlsManifest?.url
                ?? playback.formats.last(where: { $0.content == .progressive })?.url
        }
        guard let address else { return false }
        report.stage = .mediaProbe
        if address.isFileURL {
            return FileManager.default.fileExists(atPath: address.path)
        }
        var request = URLRequest(url: address)
        request.httpMethod = "GET"
        request.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        for (name, value) in playback.requestHeaders {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let status = try await send(request).statusCode
        if (200..<300).contains(status) { return true }
        report.httpStatus = status
        return false
    }

    private func remember(_ tracking: YouTubeTVWatchTracking, videoID: String) {
        let issued = tracking.issued(inAccountTurn: accountTurn)
        playbackTracking[videoID] = (issued, accountTurn, clock.now())
    }

    private func signatureSolutions(in response: JSON, playerScript: String) async throws -> [String: String] {
        let challenges = PlayerParser.signatureChallenges(in: response)
        guard !challenges.isEmpty else { return [:] }
        let solved = try await solveSignature(challenges, playerScript)
        let missing = challenges.filter { solved[$0]?.isEmpty != false }
        guard missing.isEmpty else {
            throw YouTubeTVError.playbackSolverFailed(
                "The player script did not solve \(missing.count) signature challenge(s)."
            )
        }
        return solved
    }

    /// Resolves one video through the core player API. The host owns the optional credential,
    /// player-script solving when a stream needs it, and the playback models.
    private func rustPlayback(
        videoID: String,
        session: StoredSession?,
        accountID: String?,
        turn: Int,
        report: inout YouTubeTVPlaybackFailure,
        retriesWithFreshTimestamp: Bool = true,
        retriesWithRenewedSession: Bool = true
    ) async throws -> YouTubeTVPlayback {
        report = YouTubeTVPlaybackFailure()
        var playerScript: String?
        var request: [String: Any] = [
            "type": "player",
            "video_id": videoID,
            "visitor_data": visitorData ?? "",
            "html5_preference": "HTML5_PREF_WANTS",
        ]
        if let session {
            request["credential"] = coreCredential(session)
            request["signature_timestamp"] = try await downgradedSignatureTimestamp()
            playerScript = try await downgradedPlayerScript()
        }
        if let rustAuthBaseURL {
            request["config"] = ["auth_base_url": rustAuthBaseURL]
        }
        do {
            report.stage = .player
            let data = try await RustCore.player(try JSONSerialization.data(withJSONObject: request))
            let json = try RustCore.object(from: data) { code, status in
                report.coreCode = code
                report.httpStatus = status
            }
            report.observe(json)
            if let visitor = json["responseContext"]["visitorData"].string, !visitor.isEmpty {
                visitorData = visitor
            }
            if let direct = report.directCount, let ciphered = report.cipherOnlyCount {
                diagnostic?("player URLs: direct=\(direct) ciphered=\(ciphered)")
            }

            let challenges = PlayerParser.nParameters(in: json)
            if playerScript == nil, !challenges.isEmpty || !PlayerParser.signatureChallenges(in: json).isEmpty {
                playerScript = try await downgradedPlayerScript()
            }
            let solved = challenges.isEmpty ? [:] : try await solveNSig(challenges, playerScript ?? "")
            let missing = challenges.filter { solved[$0]?.isEmpty != false }
            guard missing.isEmpty else {
                throw YouTubeTVError.playbackSolverFailed(
                    "The player script did not solve \(missing.count) stream challenge(s)."
                )
            }
            let solvedSignatures = try await signatureSolutions(in: json, playerScript: playerScript ?? "")
            let authenticated = json["authenticated"].bool == true
            // An unavailable optional enrichment must not prevent otherwise valid playback.
            let metadata = try? await RustCore.playbackMetadata(json.parserRequest("parse_player", videoID: videoID))
            let playback = try PlayerParser.playback(
                from: json,
                now: clock.now(),
                metadata: metadata,
                userAgent: json["request_headers"]["User-Agent"].string ?? TVClient.olderClient.userAgent,
                authorizedAccountID: authenticated ? accountID : nil,
                accountTurn: authenticated ? turn : nil,
                solvedSignatures: solvedSignatures,
                transformURL: { PlayerParser.replacingNParameter(in: $0, with: solved) }
            )
            report.resolvedCount = playback.formats.count
            // Build the generated manifest and its opaque transport atomically. A custom-scheme
            // URL must never escape without the resource loader that can open it. Progressive
            // media remains available when separate streams cannot be made into HLS.
            if servesHLS, playback.hlsManifest == nil,
               playback.formats.contains(where: { $0.content == .videoOnly }) {
                do {
                    let loader = try ServedHLSResourceLoader(playback: playback, transport: transport, diagnostic: diagnostic)
                    var playback = playback.replacingHLSManifest(loader.manifest)
                    playback.playableAsset = YouTubeTVPlayableAsset(loader: loader, makeAVAsset: { loader.makeAsset() })
                    return playback
                } catch {
                    if !playback.formats.contains(where: { $0.content == .progressive }) {
                        throw error
                    }
                }
            }
            return playback
        } catch PlayerError.staleSignatureTimestamp {
            guard session != nil else { throw PlayerError.staleSignatureTimestamp }
            guard retriesWithFreshTimestamp else { throw Self.playerReloadRequested }
            downgradedSignatureTimestamp = nil
            downgradedPlayerScript = nil
            return try await rustPlayback(
                videoID: videoID,
                session: session,
                accountID: accountID,
                turn: turn,
                report: &report,
                retriesWithFreshTimestamp: false,
                retriesWithRenewedSession: retriesWithRenewedSession
            )
        } catch YouTubeTVError.requestFailed(let statusCode, _) where statusCode == 401 && retriesWithRenewedSession {
            guard session != nil, let accountID, store.loadActiveAccountID() == accountID else {
                throw YouTubeTVError.notSignedIn
            }
            report = YouTubeTVPlaybackFailure()
            return try await rustPlayback(
                videoID: videoID,
                session: renewSession(accountID: accountID),
                accountID: accountID,
                turn: turn,
                report: &report,
                retriesWithFreshTimestamp: retriesWithFreshTimestamp,
                retriesWithRenewedSession: false
            )
        } catch YouTubeTVError.streamsUnavailable {
            if report.playability == .ok, report.resolvedCount == nil { report.resolvedCount = 0 }
            throw YouTubeTVError.streamsUnavailable
        }
    }

    private static func playerBody(
        videoID: String,
        signatureTimestamp: Int?,
        html5Preference: String = "HTML5_PREF_WANTS"
    ) -> [String: Any] {
        var context: [String: Any] = ["html5Preference": html5Preference]
        if let signatureTimestamp {
            context["signatureTimestamp"] = signatureTimestamp
        }
        return [
            "videoId": videoID,
            "contentCheckOk": true,
            "racyCheckOk": true,
            "playbackContext": ["contentPlaybackContext": context],
        ]
    }

    // MARK: - Watch history

    /// The tracking values of the playback answer that served the streams, when the same account
    /// is still in use. Otherwise YouTube is asked again as the account, whose answer can carry
    /// them even when it serves no stream.
    func watchTracking(videoID: String, accountID: String) async throws -> YouTubeTVWatchTracking? {
        let turn = accountTurn
        let session = try await session(of: accountID, inTurn: turn)
        if let cached = playbackTracking[videoID], cached.turn == turn,
           clock.now().timeIntervalSince(cached.at) < Self.playbackTrackingLifetime {
            return cached.tracking
        }
        // The older TV client is the one that answers an account. The request goes without a
        // timestamp when none can be read.
        let body = Self.playerBody(videoID: videoID, signatureTimestamp: try? await downgradedSignatureTimestamp())
        let clients: [(version: String, userAgent: String)?] = [TVClient.olderClient]
        var failure: Error?
        for client in clients {
            do {
                // Reading the timestamp and asking the client before this one both take time,
                // and the account may have been signed out or changed meanwhile.
                try requireInUse(accountID, inTurn: turn)
                let json = try await authorizedCall(.player, body: body, session: session, as: client, accountID: accountID)
                // The answer is the account's only while it is still the one in use.
                try requireInUse(accountID, inTurn: turn)
                if let tracking = PlayerParser.watchTracking(from: json, videoID: videoID) {
                    let issued = tracking.issued(inAccountTurn: turn)
                    remember(issued, videoID: videoID)
                    return issued
                }
            } catch YouTubeTVError.notSignedIn {
                throw YouTubeTVError.notSignedIn
            } catch {
                failure = failure ?? error
            }
        }
        if let failure {
            throw failure
        }
        return nil
    }

    func report(_ ping: YouTubeTVWatchPing, accountID: String) async throws {
        // A playing begun before the account in use last changed is not reported after it, also
        // when the same account is in use again.
        let turn = ping.tracking.accountTurn
        let session = try await session(of: accountID, inTurn: turn)
        do {
            try await rustReport(ping, session: session)
        } catch YouTubeTVError.requestFailed(let statusCode, _) where statusCode == 401 {
            try requireInUse(accountID, inTurn: turn)
            let renewed = try await renewSession(accountID: accountID)
            try requireInUse(accountID, inTurn: turn)
            try await rustReport(ping, session: renewed)
        }
    }

    /// The session of the account a watch report names, which must be the one in use, in the
    /// turn the report belongs to: the request is then signed in as that account whatever
    /// becomes active while it waits. Checked again once the session is in hand, which can take
    /// a renewal, so nothing is sent for an account signed out or changed meanwhile.
    private func session(of accountID: String, inTurn turn: Int) async throws -> StoredSession {
        try requireInUse(accountID, inTurn: turn)
        let session = try await validSession(accountID: accountID)
        try requireInUse(accountID, inTurn: turn)
        return session
    }

    private func requireInUse(_ accountID: String, inTurn turn: Int) throws {
        guard accountTurn == turn, store.loadActiveAccountID() == accountID else { throw YouTubeTVError.notSignedIn }
    }

    /// The player refuses to play unless requests echo the timestamp inside the TV player script.
    private func currentSignatureTimestamp() async throws -> Int {
        if let cached = signatureTimestamp,
           clock.now().timeIntervalSince(cached.fetchedAt) < Self.signatureTimestampLifetime {
            return cached.value
        }

        let page = try await get(tvAppPageURL)
        let info = TVAppPage.parse(String(decoding: page.body, as: UTF8.self))
        if let version = info.clientVersion {
            clientVersion = version
        }
        if let visitor = info.visitorData {
            visitorData = visitor
        }
        guard page.statusCode == 200 else {
            throw YouTubeTVError.requestFailed(statusCode: page.statusCode, message: "Could not load the YouTube TV page.")
        }
        guard let playerID = info.playerID else {
            throw YouTubeTVError.invalidResponse
        }

        let script = try await get(tvAppSiteURL.appendingPathComponent("s/player/\(playerID)/\(TVAppPage.playerScriptPath)"))
        guard script.statusCode == 200 else {
            throw YouTubeTVError.requestFailed(statusCode: script.statusCode, message: "Could not load the YouTube TV player.")
        }
        guard let timestamp = TVAppPage.signatureTimestamp(in: String(decoding: script.body, as: UTF8.self)) else {
            throw YouTubeTVError.invalidResponse
        }
        signatureTimestamp = (timestamp, clock.now())
        return timestamp
    }

    /// The older TV app's player refuses to play unless requests echo the five-digit timestamp
    /// inside its own player script, which is not the current app's.
    private func downgradedSignatureTimestamp() async throws -> Int {
        if let cached = downgradedSignatureTimestamp,
           clock.now().timeIntervalSince(cached.fetchedAt) < Self.signatureTimestampLifetime {
            return cached.value
        }
        let source = try await downgradedPlayerScript()
        guard let timestamp = TVAppPage.signatureTimestamp(in: source) else {
            throw YouTubeTVError.invalidResponse
        }
        downgradedSignatureTimestamp = (timestamp, clock.now())
        return timestamp
    }

    /// The older TV app's player script, kept for the timestamp and for solving the n values of
    /// the stream addresses it returns.
    private func downgradedPlayerScript() async throws -> String {
        if let cached = downgradedPlayerScript,
           clock.now().timeIntervalSince(cached.fetchedAt) < Self.signatureTimestampLifetime {
            return cached.source
        }

        let page = try await get(tvAppPageURL)
        let info = TVAppPage.parse(String(decoding: page.body, as: UTF8.self))
        if let version = info.clientVersion {
            clientVersion = version
        }
        if let visitor = info.visitorData {
            visitorData = visitor
        }
        guard page.statusCode == 200 else {
            throw YouTubeTVError.requestFailed(statusCode: page.statusCode, message: "Could not load the YouTube TV page.")
        }
        guard let playerID = info.playerID else {
            throw YouTubeTVError.invalidResponse
        }

        let script = try await get(tvAppSiteURL.appendingPathComponent("s/player/\(playerID)/\(TVAppPage.downgradedPlayerScriptPath)"))
        guard script.statusCode == 200 else {
            throw YouTubeTVError.requestFailed(statusCode: script.statusCode, message: "Could not load the YouTube TV player.")
        }
        let source = String(decoding: script.body, as: UTF8.self)
        downgradedPlayerScript = (source, clock.now())
        return source
    }

    // MARK: - Actions

    func setRating(_ rating: YouTubeTVRating, forVideo videoID: String) async throws {
        let value = switch rating {
        case .like: "like"
        case .dislike: "dislike"
        case .none: "none"
        }
        try await controlAction("rate", fields: ["video_id": videoID, "rating": value])
    }

    func subscribe(toChannelID channelID: String) async throws {
        try await controlAction("subscribe", fields: ["channel_id": channelID])
    }

    func unsubscribe(fromChannelID channelID: String) async throws {
        try await controlAction("unsubscribe", fields: ["channel_id": channelID])
    }

    func addToWatchLater(videoID: String) async throws {
        try await controlAction("watch_later_add", fields: ["video_id": videoID])
    }

    func removeFromWatchLater(videoID: String) async throws {
        try await controlAction("watch_later_remove", fields: ["video_id": videoID])
    }

    private func controlAction(
        _ type: String,
        fields: [String: Any],
        expectedAccountID: String? = nil,
        retriesWithRenewedSession: Bool = true
    ) async throws {
        let accountID = expectedAccountID ?? store.loadActiveAccountID()
        let session = try await requireSession()
        guard store.loadActiveAccountID() == accountID else {
            throw YouTubeTVError.notSignedIn
        }
        var request = fields
        request["type"] = type
        request["credential"] = coreCredential(session)
        request["visitor_data"] = visitorData ?? ""
        if let rustAuthBaseURL {
            request["config"] = ["auth_base_url": rustAuthBaseURL, "site_base_url": rustAuthBaseURL]
        }
        do {
            _ = try RustCore.object(from: try await RustCore.control(try JSONSerialization.data(withJSONObject: request)))
        } catch YouTubeTVError.requestFailed(let statusCode, _) where statusCode == 401 && retriesWithRenewedSession {
            guard let accountID, store.loadActiveAccountID() == accountID else {
                throw YouTubeTVError.notSignedIn
            }
            _ = try await renewSession(accountID: accountID)
            guard store.loadActiveAccountID() == accountID else {
                throw YouTubeTVError.notSignedIn
            }
            try await controlAction(
                type,
                fields: fields,
                expectedAccountID: accountID,
                retriesWithRenewedSession: false
            )
        }
    }

    // MARK: - Sessions

    private func signedInSession() async throws -> StoredSession? {
        guard let accountID = store.loadActiveAccountID() else { return nil }
        return try await validSession(accountID: accountID)
    }

    private func validSession(accountID: String) async throws -> StoredSession {
        guard let session = store.loadSession(accountID: accountID) else {
            throw YouTubeTVError.notSignedIn
        }
        if session.isFresh(now: clock.now()) {
            return session
        }
        if let running = refreshTasks[accountID] {
            return try await running.value
        }
        let task = Task<StoredSession, Error> {
            try await self.renewSession(accountID: accountID, refreshToken: session.refreshToken, pageID: session.pageID)
        }
        refreshTasks[accountID] = task
        defer { refreshTasks[accountID] = nil }
        return try await task.value
    }

    /// Forces a renewal, for a request YouTube answered with 401 although the token looked valid.
    private func renewSession(accountID: String) async throws -> StoredSession {
        guard let session = store.loadSession(accountID: accountID) else {
            throw YouTubeTVError.notSignedIn
        }
        return try await renewSession(accountID: accountID, refreshToken: session.refreshToken, pageID: session.pageID)
    }

    private func renewSession(accountID: String, refreshToken: String, pageID: String?) async throws -> StoredSession {
        guard !refreshToken.isEmpty else {
            throw discardSession(accountID: accountID)
        }
        do {
            let grant = try await oauth.refresh(refreshToken, now: clock.now())
            guard store.loadAccounts().contains(where: { $0.id == accountID }) else {
                throw YouTubeTVError.notSignedIn
            }
            let session = StoredSession(
                accessToken: grant.accessToken,
                refreshToken: grant.refreshToken ?? refreshToken,
                expiresAt: grant.expiresAt,
                pageID: pageID
            )
            guard store.saveSession(session, accountID: accountID) else { throw Self.storageFailure }
            return session
        } catch OAuthError.sessionRejected {
            throw discardSession(accountID: accountID)
        }
    }

    /// Removes an account whose session YouTube no longer accepts and returns the error to report.
    private func discardSession(accountID: String) -> YouTubeTVError {
        store.deleteSession(accountID: accountID)
        let remaining = store.loadAccounts().filter { $0.id != accountID }
        _ = store.saveAccounts(remaining)
        if store.loadActiveAccountID() == accountID {
            _ = saveActiveAccountID(nil)
        }
        return .sessionExpired
    }

    // MARK: - Requests

    /// Sends a request and, when YouTube answers 401 to a signed-in request, renews the
    /// session once and sends it again.
    /// `client` asks as another TV app than the current one. `accountID` names the account the
    /// session is of, for a request that must not be sent again as whichever account is active
    /// by then.
    private func authorizedCall(
        _ command: InnerTubeCommand,
        body: [String: Any],
        session: StoredSession?,
        as client: (version: String, userAgent: String)? = nil,
        accountID pinned: String? = nil
    ) async throws -> JSON {
        do {
            return try await call(command, body: body, session: session, as: client)
        } catch YouTubeTVError.requestFailed(let statusCode, _) where statusCode == 401 && session != nil {
            guard let accountID = store.loadActiveAccountID(), pinned == nil || pinned == accountID else {
                throw YouTubeTVError.notSignedIn
            }
            return try await call(command, body: body, session: renewSession(accountID: accountID), as: client)
        }
    }

    private func call(
        _ command: InnerTubeCommand,
        body: [String: Any],
        session: StoredSession?,
        as client: (version: String, userAgent: String)? = nil
    ) async throws -> JSON {
        let request = try api.make(
            command,
            body: body,
            accessToken: session?.accessToken,
            pageID: session?.pageID,
            visitorData: visitorData,
            clientVersion: client?.version ?? clientVersion,
            userAgent: client?.userAgent ?? HTTP.tvUserAgent
        )
        let json = try InnerTubeAPI.parse(try await send(request))
        if let visitor = json["responseContext"]["visitorData"].string, !visitor.isEmpty {
            visitorData = visitor
        }
        return json
    }

    private func send(_ request: URLRequest) async throws -> HTTPResponse {
        do {
            return try await transport.send(request)
        } catch {
            throw HTTP.mapTransportError(error)
        }
    }

    private func get(_ url: URL) async throws -> HTTPResponse {
        try await send(HTTP.request(url: url, method: "GET"))
    }

    private func page(from json: JSON, command: InnerTubeCommand) -> YouTubeTVPage {
        PageParser.page(from: json, command: command)
    }
}

extension YouTubeTVError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notSignedIn:
            return "Sign in to YouTube to see this."
        case .unknownAccount:
            return "That YouTube account is not signed in on this device."
        case .signInExpired:
            return "The sign-in code expired. Start signing in again."
        case .signInDeclined:
            return "The sign-in was declined."
        case .sessionExpired:
            return "Your YouTube session ended. Sign in again."
        case .network(let message):
            return "Could not reach YouTube. \(message)"
        case .requestFailed(let statusCode, let message):
            let status = statusCode.map { "\($0)" } ?? "no status"
            return "YouTube rejected the request (HTTP \(status)). \(message)"
        case .invalidResponse:
            return "YouTube sent a response that could not be read."
        case .playbackVerificationRequired:
            return "YouTube needs to verify this playback request before it can play the video."
        case .playbackBlocked(let block):
            return "YouTube will not play this video. \(block)"
        case .playbackSolverFailed(let message):
            return "The player-script solver failed. \(message)"
        case .streamsUnavailable:
            return "YouTube did not offer a stream this app can play directly."
        }
    }
}

private extension YouTubeTVPlayback {
    /// The same playback with another manifest, as when a local one is made from its streams.
    func replacingHLSManifest(_ manifest: YouTubeTVHLSManifest) -> YouTubeTVPlayback {
        var playback = YouTubeTVPlayback(
            videoID: videoID,
            title: title,
            channelID: channelID,
            channelTitle: channelTitle,
            durationSeconds: durationSeconds,
            description: description,
            isLive: isLive,
            hlsManifest: manifest,
            formats: formats,
            captions: captions,
            chapters: chapters,
            storyboardSpec: storyboardSpec,
            requestHeaders: requestHeaders,
            expiresAt: expiresAt,
            watchTracking: watchTracking,
            authorizedAccountID: authorizedAccountID
        )
        playback.metadata = metadata
        return playback
    }
}
