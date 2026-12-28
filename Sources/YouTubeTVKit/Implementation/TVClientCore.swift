import Foundation
import AVFoundation
import VideoToolbox

typealias MediaProbe = @Sendable (YouTubeTVPlayback) async throws -> MediaProbeResult

/// Services used by the Swift adapter.
struct ClientEnvironment: Sendable {
    var transport: (any HTTPTransport)?
    var probe: MediaProbe = RustCore.probe
    var playbackCall: @Sendable (Data) async throws -> Data = RustCore.player
    var controlCall: @Sendable (Data) async throws -> Data = RustCore.control
    var prepareNSig: (@Sendable (String) async -> Void)?
    var clock = ClientClock.live
    var supportsAV1 = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)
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
    private let clientID = UUID()
    private let controlCall: @Sendable (Data) async throws -> Data
    private let store: any SessionStore
    private let oauth: OAuthClient
    private let transport: any HTTPTransport
    private let probe: MediaProbe
    private let playbackAccountPolicy: YouTubeTVConfiguration.PlaybackAccountPolicy
    private let preferAnonymousSABR: Bool
    private let startupSelection: (@Sendable (YouTubeTVPlayback) -> (video: URL, audio: URL)?)?
    private let playbackCall: @Sendable (Data) async throws -> Data
    private let prepareNSig: (@Sendable (String) async -> Void)?
    private var scriptPreparation: Task<Void, Never>?
    private let api: InnerTubeAPI
    private let tvAppPageURL: URL
    private let tvAppSiteURL: URL
    private let clock: ClientClock

    private var clientVersion = TVClient.clientVersion
    private var visitorData: String?
    private var signatureTimestamp: (value: Int, fetchedAt: Date)?
    private var downgradedSignatureTimestamp: (value: Int, fetchedAt: Date)?
    /// Core chooses a public player before it sends a playback request. Two
    /// deployments can share a timestamp, so a timestamp alone is not a cache key.
    private struct PlayerVersion: Hashable {
        let id: String
        let kind: String
        let timestamp: Int

        init(_ script: JSON) throws {
            guard let id = script["player_id"].string, !id.isEmpty,
                  let kind = script["kind"].string, kind == "downgraded" || kind == "current",
                  let timestamp = script["signature_timestamp"].int, timestamp > 0 else {
                throw YouTubeTVError.invalidResponse
            }
            self.id = id
            self.kind = kind
            self.timestamp = timestamp
        }
    }
    private var cachedPlayer: (version: PlayerVersion?, source: String, fetchedAt: Date)?
    private var scriptLoads: [PlayerVersion: Task<String, Error>] = [:]
    /// Counts the changes of the account in use: each sign-in, switch and sign-out starts the
    /// next turn. Watch reports belong to the turn their tracking was issued in.
    private var accountTurn = 0
    private var refreshTasks: [String: Task<StoredSession, Error>] = [:]
    private let solveNSig: @Sendable (_ challenges: [String], _ playerScript: String) async throws -> [String: String]
    private let solveSignature: @Sendable (_ challenges: [String], _ playerScript: String) async throws -> [String: String]
    private let servesHLS: Bool
    private let supportsAV1: Bool
    private let coreConfig: [String: String]
    private let diagnostic: (@Sendable (String) -> Void)?
    /// The tracking values of the last playback answer for each video, by account turn.
    private var playbackTracking: [String: (tracking: YouTubeTVWatchTracking, turn: Int, at: Date)] = [:]
    private var playbackTasks: [String: (turn: Int, task: Task<YouTubeTVPlayback, Error>)] = [:]
    private enum PlaybackRoute { case standard, anonymousSABR, anonymousDirect, signedInRefresh, signedInLegacy }
    private struct SABRDelivery {
        let n: [String: String]
        let isSignedInVOD: Bool
    }
    private typealias Resolution = (playback: YouTubeTVPlayback, recovery: PlaybackRoute?, signedInSABR: SABRStartup?)
    private var playbackCache: [String: (result: Resolution, turn: Int, at: Date)] = [:]
    private var playbackRecovery: [String: (route: PlaybackRoute, turn: Int)] = [:]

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
        var environment = ClientEnvironment.live.diagnostic(configuration.diagnostic)
        environment.prepareNSig = NSigSolver.prepare
        return TVClientCore(
            configuration: configuration,
            store: SavedSessionStore(records: configuration.sessionDirectory.map(FileRecords.init)
                ?? KeychainRecords(service: configuration.keychainServiceName)),
            environment: environment
        )
    }

    init(configuration: YouTubeTVConfiguration, store: any SessionStore, environment: ClientEnvironment) {
        let transport = environment.transport ?? URLSessionTransport(session: configuration.urlSession)
        self.store = store
        self.transport = transport
        self.probe = environment.probe
        self.playbackAccountPolicy = configuration.playbackAccountPolicy
        self.preferAnonymousSABR = configuration.preferAnonymousSABR
        self.startupSelection = configuration.startupSelection
        self.playbackCall = environment.playbackCall
        self.controlCall = environment.controlCall
        self.prepareNSig = environment.prepareNSig
        self.oauth = OAuthClient(
            transport: transport,
            baseURL: configuration.authBaseURL,
            clientID: TVClient.oauthClientID,
            clientSecret: TVClient.oauthClientSecret,
            scope: TVClient.oauthScope
        )
        let apiURL = configuration.apiBaseURL
        let hasAPIPath = apiURL.path.hasSuffix("/youtubei/v1")
        let site = hasAPIPath ? apiURL.deletingLastPathComponent().deletingLastPathComponent() : apiURL
        let root = site.absoluteString.hasSuffix("/") ? String(site.absoluteString.dropLast()) : site.absoluteString
        // Core appends /youtubei/v1 to auth_base_url. Swift handles OAuth separately.
        self.coreConfig = ["auth_base_url": root, "site_base_url": root]
        self.api = InnerTubeAPI(baseURL: apiURL)
        self.tvAppPageURL = site.appendingPathComponent("tv")
        self.tvAppSiteURL = site
        self.clock = environment.clock
        self.solveNSig = environment.solveNSig
        self.solveSignature = environment.solveSignature
        self.servesHLS = environment.servesHLS
        self.supportsAV1 = environment.supportsAV1
        self.diagnostic = environment.diagnostic
        if prepareNSig != nil {
            Task { [weak self] in await self?.preparePlaybackScript() }
        }
    }

    // MARK: - Accounts

    /// Share Core's public TV script without requesting a video or sending a credential.
    private func preparePlaybackScript() {
        guard let prepareNSig, scriptPreparation == nil, scriptLoads.isEmpty else { return }
        if !preferAnonymousSABR {
            guard playbackAccountPolicy != .anonymous, let id = store.loadActiveAccountID(),
                  store.loadSession(accountID: id) != nil else { return }
        }
        if freshPlayer != nil { return }
        scriptPreparation = Task(priority: .userInitiated) {
            defer { scriptPreparation = nil }
            do {
                let source = try await loadCorePlayer(version: nil)
                await prepareNSig(source)
            } catch {
                // The ordinary player request can still fetch and solve the script on demand.
                diagnostic?("player script preparation unavailable")
            }
        }
    }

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
        playbackRecovery.removeAll()
        playbackTasks.removeAll()
        let saved = store.saveActiveAccountID(accountID)
        if saved && accountID != nil { preparePlaybackScript() }
        return saved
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
        guard let accountID = store.loadActiveAccountID() else { throw YouTubeTVError.notSignedIn }
        let viewer = HomeViewer(clientID: clientID, accountID: accountID, turn: accountTurn)
        return try await homePage(["browseId": TVClient.BrowseID.home], viewer: viewer)
    }

    private func homePage(_ body: [String: String], viewer: HomeViewer) async throws -> YouTubeTVPage {
        guard viewer.clientID == clientID else { throw YouTubeTVError.notSignedIn }
        let session = try await session(of: viewer.accountID, inTurn: viewer.turn)
        let json = try await rustCallRefreshing(.browse, body: body, session: session, expectedAccountID: viewer.accountID)
        try requireInUse(viewer.accountID, inTurn: viewer.turn)
        return PageParser.page(from: json, command: .browse, homeViewer: viewer)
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
        channel.uploadCards = (try? await RustCore.parse(JSON.parserRequest("parse_cards", json: json))) ?? []
        return channel
    }

    func uploads(id: String, continuation: String?) async throws -> YouTubeTVUploadsPage {
        var request: [String: Any] = ["type": "uploads", "channel_id": id, "config": coreConfig]
        request["continuation"] = continuation
        return try await RustCore.parse(JSONSerialization.data(withJSONObject: request))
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
        details.relatedCards = (try? await RustCore.parse(JSON.parserRequest("parse_cards", json: json))) ?? []
        return details
    }

    func loadMore(_ continuation: YouTubeTVContinuation) async throws -> YouTubeTVPage {
        if let viewer = continuation.homeViewer {
            return try await homePage(["continuation": continuation.request.token], viewer: viewer)
        }
        let json = try await personalCall(continuation.request.command, body: ["continuation": continuation.request.token])
        return page(from: json, command: continuation.request.command)
    }

    func canPlayMembersOnlyVideo(videoID: String, accountID: String) async throws -> Bool {
        let turn = accountTurn
        let session = try await session(of: accountID, inTurn: turn)
        let answer = try await rustCallRefreshing(
            .memberAccess, body: ["video_id": videoID, "timeout_ms": 5_000],
            session: session, expectedAccountID: accountID
        )
        try requireInUse(accountID, inTurn: turn)
        guard let allowed = answer["allowed"].bool else { throw YouTubeTVError.invalidResponse }
        return allowed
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
        if command == .video || command == .channel || command == .memberAccess {
            request = body
        } else {
            request = ["body": body, "client_version": clientVersion, "user_agent": HTTP.tvUserAgent]
        }
        request["type"] = command.rawValue
        // A membership verdict belongs only to the current account and page, even when
        // a previous account supplied the last browsing visitor ID.
        if command != .memberAccess { request["visitor_data"] = visitorData ?? "" }
        request["config"] = coreConfig
        if let session {
            request["credential"] = coreCredential(session)
        }
        let json = try RustCore.object(from: try await controlCall(try JSONSerialization.data(withJSONObject: request)))
        if let visitor = json["responseContext"]["visitorData"].string, !visitor.isEmpty {
            visitorData = visitor
        }
        return json
    }

    /// The same call, with the session renewed once when YouTube says it has lapsed. The retry
    /// is valid only while the account that received the 401 is still in its original turn.
    private func rustCallRefreshing(
        _ command: InnerTubeCommand,
        body: [String: Any],
        session: StoredSession?,
        expectedAccountID: String?
    ) async throws -> JSON {
        let turn = accountTurn
        do {
            if session != nil, store.loadActiveAccountID() != expectedAccountID {
                throw YouTubeTVError.notSignedIn
            }
            return try await rustCall(command, body: body, session: session)
        } catch YouTubeTVError.requestFailed(let statusCode, _) where statusCode == 401 && session != nil {
            guard let expectedAccountID else { throw YouTubeTVError.notSignedIn }
            try requireInUse(expectedAccountID, inTurn: turn)
            let renewed = try await renewSession(accountID: expectedAccountID)
            try requireInUse(expectedAccountID, inTurn: turn)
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
            "config": coreConfig,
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
        guard cachedPlayback(videoID: videoID) == nil else { return }
        _ = playbackTask(videoID: videoID)
    }

    func invalidatePlayback(videoID: String) async {
        playbackTasks.removeValue(forKey: videoID)?.task.cancel()
        guard let cached = playbackCache.removeValue(forKey: videoID), cached.turn == accountTurn else { return }
        if let route = cached.result.recovery { playbackRecovery[videoID] = (route, accountTurn) }
    }

    private func cachedPlayback(videoID: String) -> Resolution? {
        let now = clock.now()
        guard let cached = playbackCache[videoID], cached.turn == accountTurn,
              cached.at <= now, now.timeIntervalSince(cached.at) < 600,
              cached.result.playback.expiresAt.timeIntervalSince(now) > 120 else { return nil }
        return cached.result
    }

    private func playbackTask(videoID: String, startingAt seconds: TimeInterval = 0) -> Task<YouTubeTVPlayback, Error> {
        if let existing = playbackTasks[videoID], existing.turn == accountTurn {
            return existing.task
        }
        let turn = accountTurn
        let recovery = playbackRecovery.removeValue(forKey: videoID)
        let route = recovery.flatMap { $0.turn == turn ? $0.route : nil } ?? .standard
        let task = Task { try await resolveAndCache(videoID: videoID, turn: turn, route: route, startingAt: seconds) }
        playbackTasks[videoID] = (turn, task)
        return task
    }

    private func resolveAndCache(
        videoID: String, turn: Int, route: PlaybackRoute, startingAt seconds: TimeInterval
    ) async throws -> YouTubeTVPlayback {
        // Invalidation cancels and detaches this task. Its replacement may have the same turn.
        defer {
            if !Task.isCancelled, playbackTasks[videoID]?.turn == turn { playbackTasks[videoID] = nil }
        }
        var nextRoute = route
        if let cached = cachedPlayback(videoID: videoID) {
            var playback = cached.playback
            // tvOS can suspend the listener while the playback is still cached.
            // Core restores its own port locally when possible. Keep this check
            // inside the shared task so concurrent callers join one recovery.
            guard let url = playback.hlsManifest?.url, url.host == "127.0.0.1",
                  url.path.hasPrefix("/d/") else { return playback }
            var fields: [String: Any] = ["url": url.absoluteString]
            let startMs = playback.sabrStartMilliseconds(at: seconds)
            if let startup = cached.signedInSABR, let startMs {
                fields["video_id"] = videoID
                startup.addFields(to: &fields, startMs: startMs)
            }
            let request = try JSON.parserRequest("delivery_status", json: nil, fields: fields)
            let status = try RustCore.object(from: try await playbackCall(request))
            noteListener(status)
            try Task.checkCancellation()
            guard accountTurn == turn else { throw YouTubeTVError.notSignedIn }
            if status["valid"].bool == true {
                if let startup = cached.signedInSABR {
                    let segment = startup.segment(in: status, requestedMs: startMs, duration: playback.durationSeconds)
                    startup.setSegment(segment, on: &playback)
                }
                return playback
            }
            playbackCache[videoID] = nil
            if playback.authorizedAccountID != nil { nextRoute = .signedInRefresh }
        }
        var result = try await resolvePlayback(videoID: videoID, turn: turn, route: nextRoute, startingAt: seconds)
        try Task.checkCancellation()
        guard accountTurn == turn else { throw YouTubeTVError.notSignedIn }
        // The segment describes one request. A cached delivery may resume anywhere.
        let playback = result.playback
        result.playback.sabrVideoSegment = nil
        result.playback.sabrFileSegment = nil
        playbackCache[videoID] = (result, turn, clock.now())
        return playback
    }

    func playback(videoID: String) async throws -> YouTubeTVPlayback {
        try await playback(videoID: videoID, onFailure: { _ in })
    }

    func playback(
        videoID: String, onFailure: @Sendable (YouTubeTVPlaybackFailure) -> Void
    ) async throws -> YouTubeTVPlayback {
        try await playback(videoID: videoID, startingAt: 0, onFailure: onFailure)
    }

    func playback(
        videoID: String, startingAt seconds: TimeInterval,
        onFailure: @Sendable (YouTubeTVPlaybackFailure) -> Void
    ) async throws -> YouTubeTVPlayback {
        let turn = accountTurn
        do {
            var playback = try await playbackTask(videoID: videoID, startingAt: seconds).value
            try Task.checkCancellation()
            guard accountTurn == turn else { throw YouTubeTVError.notSignedIn }
            // A caller can join an in-flight request for another position.
            if let segment = playback.sabrVideoSegment ?? playback.sabrFileSegment,
               playback.sabrStartMilliseconds(at: seconds) == nil || !segment.contains(seconds) {
                playback.sabrVideoSegment = nil
                playback.sabrFileSegment = nil
            }
            return playback
        } catch let failure as ResolutionFailure {
            guard accountTurn == turn else { throw YouTubeTVError.notSignedIn }
            if !Task.isCancelled { onFailure(failure.report) }
            throw failure.original
        }
    }

    private func resolvePlayback(
        videoID: String, turn: Int, route: PlaybackRoute, startingAt seconds: TimeInterval = 0
    ) async throws -> Resolution {
        var report = YouTubeTVPlaybackFailure()
        var recovery: PlaybackRoute?
        var accountID: String?
        do {
            try Task.checkCancellation()
            guard accountTurn == turn else { throw YouTubeTVError.notSignedIn }
            let accountRetry = route == .signedInRefresh || route == .signedInLegacy
            let useAccount = playbackAccountPolicy != .anonymous && (route == .standard || accountRetry)
            accountID = useAccount ? store.loadActiveAccountID() : nil
            let session = accountID.flatMap { store.loadSession(accountID: $0) }
            if accountRetry && session == nil { throw YouTubeTVError.notSignedIn }
            // A recovery belongs to the viewer who received the failed delivery.
            let preferSABR = route == .standard && session == nil && preferAnonymousSABR
            if preferSABR { recovery = .anonymousDirect }
            let (resolved, delivery) = try await rustPlayback(
                videoID: videoID,
                session: session,
                accountID: session == nil ? nil : accountID,
                turn: turn,
                route: preferSABR ? .anonymousSABR : route,
                recovery: &recovery,
                report: &report
            )
            try Task.checkCancellation()
            var playback = resolved
            note("core", playback)
            diagnostic?(delivery != nil ? "delivery: sabr" : "delivery: direct")
            guard accountTurn == turn else { throw YouTubeTVError.notSignedIn }
            // The account route can require a probe even when no watch tracking was issued.
            if report.authenticated == false, delivery == nil {
                guard playback.playableAsset != nil || playback.directAssetURL?.isUsableMediaURL == true else {
                    throw YouTubeTVError.streamsUnavailable
                }
                return (playback, recovery, nil)
            }
            report.stage = .mediaProbe
            let result: MediaProbeResult
            if let delivery {
                result = try await probeSABR(
                    playback, delivery: delivery, startingAt: seconds, turn: turn, report: &report
                )
            } else {
                result = try await probe(playback)
            }
            diagnostic?("media probe: served=\(result.served) attempts=\(result.attempts)")
            guard result.served else {
                if result.attempts == 0 && delivery == nil { report.stage = .resolution }
                report.httpStatus = result.status
                throw YouTubeTVError.streamsUnavailable
            }
            let signedInSABR = delivery?.isSignedInVOD == true ? result.confirmedStartup : nil
            signedInSABR?.setSegment(result.sabrSegment, on: &playback)
            // The selected files actually served both first fragments. An open failure
            // after this point can be local to the delivery. Refresh that pair once
            // before trying the slower signed-in direct files on another failure.
            if case .files(let files, _) = result.confirmedStartup {
                playback.primedFiles = files
                if route == .standard, recovery == .signedInLegacy { recovery = .signedInRefresh }
            }
            try Task.checkCancellation()
            report.stage = .resolution
            guard accountTurn == turn else { throw YouTubeTVError.notSignedIn }
            if playback.authorizedAccountID != nil, let tracking = playback.watchTracking {
                remember(tracking, videoID: videoID)
            }
            return (playback, recovery, signedInSABR)
        } catch {
            guard let failure = report.classifying(error) else { throw error }
            if let recovery, failure.coreCode != .authRequired,
               failure.playability == nil || failure.playability == .ok,
               ![401, 403, 407, 429].contains(failure.httpStatus),
               ![.challenge, .signInRequired, .refusal].contains(failure.category) {
                switch recovery {
                case .anonymousDirect:
                    return try await resolvePlayback(videoID: videoID, turn: turn, route: recovery)
                case .anonymousSABR where error as? YouTubeTVError == .streamsUnavailable:
                    return try await resolvePlayback(videoID: videoID, turn: turn, route: recovery)
                case .signedInLegacy where report.stage == .mediaProbe:
                    guard let accountID else { throw YouTubeTVError.notSignedIn }
                    try requireInUse(accountID, inTurn: turn)
                    return try await resolvePlayback(videoID: videoID, turn: turn, route: recovery)
                default: break
                }
            }
            diagnostic?("playback source failed: core \(failure.stage.rawValue) \(failure.category.rawValue)")
            throw ResolutionFailure(original: error, report: failure)
        }
    }

    /// A reset socket or interrupted response can fail before the first fragment arrives.
    /// Give the same signed delivery one more turn before requesting slower direct files.
    private func probeSABR(
        _ playback: YouTubeTVPlayback, delivery: SABRDelivery,
        startingAt seconds: TimeInterval, turn: Int, report: inout YouTubeTVPlaybackFailure
    ) async throws -> MediaProbeResult {
        let startup = playback.sabrStartup(for: startupSelection?(playback))
        let start = ContinuousClock.now
        var startSeconds = delivery.isSignedInVOD ? seconds : 0
        var retried = false
        while true {
            do {
                return try await RustCore.probe(
                    playback, n: delivery.n, startup: startup, startingAt: startSeconds,
                    retryingSABR: retried, report: &report, call: playbackCall
                )
            } catch {
                guard let failure = report.classifying(error) else { throw error }
                let status = failure.httpStatus.flatMap { (100...599).contains($0) ? $0 : nil }
                diagnostic?("SABR probe failed: \(failure.category.rawValue) \(failure.coreCode?.rawValue ?? "-") \(status ?? 0)")
                guard !retried, start.duration(to: .now) < .seconds(1),
                      let accountID = playback.authorizedAccountID, !playback.isLive,
                      failure.playability == .ok, failure.authenticated == true,
                      failure.httpStatus == nil,
                      failure.category == .transport || failure.coreCode == .invalidResponse else { throw error }
                try Task.checkCancellation()
                try requireInUse(accountID, inTurn: turn)
                guard store.loadSession(accountID: accountID) != nil else { throw YouTubeTVError.notSignedIn }
                // An unusable resume fragment can still play from the ordinary startup probe.
                // A transport interruption says nothing about the requested position.
                if failure.coreCode == .invalidResponse { startSeconds = 0 }
                report.coreCode = nil
                retried = true
            }
        }
    }

    private func noteListener(_ response: JSON) {
        if let count = response["delivery_listener_restarts"].int {
            diagnostic?("listener restarts: \(count)")
        }
    }

    private func note(_ source: String, _ playback: YouTubeTVPlayback) {
        let height = playback.hlsManifest?.maxHeight ?? playback.formats.last?.height ?? 0
        diagnostic?("playback source: \(source) hls=\(playback.hlsManifest != nil) height=\(height) formats=\(playback.formats.count)")
    }

    private func remember(_ tracking: YouTubeTVWatchTracking, videoID: String) {
        let issued = tracking.issued(inAccountTurn: accountTurn)
        playbackTracking[videoID] = (issued, accountTurn, clock.now())
    }

    private func signatureSolutions(_ challenges: [String], playerScript: String) async throws -> [String: String] {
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
        route: PlaybackRoute,
        recovery: inout PlaybackRoute?,
        report: inout YouTubeTVPlaybackFailure,
        retriesWithRenewedSession: Bool = true
    ) async throws -> (YouTubeTVPlayback, SABRDelivery?) {
        report = YouTubeTVPlaybackFailure()
        var request: [String: Any] = [
            "type": "player",
            "video_id": videoID,
            "visitor_data": visitorData ?? "",
            "html5_preference": "HTML5_PREF_WANTS",
            "delivery_av1": supportsAV1,
            "config": coreConfig,
        ]
        if route == .anonymousSABR {
            request["anonymous_sabr"] = true
            request["signed_in"] = false
            request["sabr"] = "host"
        } else if let session {
            request["credential"] = coreCredential(session)
            if route == .signedInLegacy {
                request["sabr"] = false
                request["signed_in"] = true
            } else {
                request["sabr"] = "host"
                if playbackAccountPolicy == .anonymousFirst && route == .standard {
                    request["anonymous_first"] = true
                } else {
                    request["signed_in"] = true
                }
            }
        } else if route == .signedInLegacy {
            throw YouTubeTVError.notSignedIn
        } else {
            request["signed_in"] = false
        }
        do {
            report.stage = .player
            let data = try await playbackCall(try JSONSerialization.data(withJSONObject: request))
            try Task.checkCancellation()
            guard accountTurn == turn else { throw YouTubeTVError.notSignedIn }
            let json = try RustCore.object(from: data) { code, status in
                report.coreCode = code
                report.httpStatus = status
            }
            report.observe(json)
            noteListener(json)
            // A legacy retry is still the same viewer's playback. Never cache
            // or report a guest result under an explicitly signed-in request.
            if request["signed_in"] as? Bool == true, report.authenticated != true {
                throw YouTubeTVError.invalidResponse
            }
            if let visitor = json["responseContext"]["visitorData"].string, !visitor.isEmpty {
                visitorData = visitor
            }
            if let direct = report.directCount, let ciphered = report.cipherOnlyCount {
                diagnostic?("player URLs: direct=\(direct) ciphered=\(ciphered)")
            }

            let authenticated = report.authenticated == true
            let delivery: [String]?
            let anonymous = route == .anonymousSABR
            let live = json["videoDetails"]["isLiveContent"].bool == true || json["videoDetails"]["isLive"].bool == true
            if route != .signedInLegacy, (anonymous ? report.authenticated == false : session != nil && authenticated),
               json["delivery_transport"].string == "sabr",
               let manifest = json["delivery_manifest_url"].url, manifest == json["streamingData"]["hlsManifestUrl"].url {
                guard let values = json["delivery_n"].rawValue as? [String] else { throw YouTubeTVError.invalidResponse }
                delivery = values
            } else {
                delivery = nil
            }
            if report.playability == .ok {
                if anonymous, delivery == nil || live { throw YouTubeTVError.streamsUnavailable }
                // Watch tracking can be absent on signed-in answers. Only Core knows which
                // route actually served the media. A fresh signed-in pair still has the
                // signed-in direct route available if its probe or a later open fails.
                if (route == .standard || route == .signedInRefresh), !live {
                    if report.authenticated == false { recovery = .anonymousSABR }
                    if authenticated, delivery != nil { recovery = .signedInLegacy }
                }
            }
            let challenges = delivery ?? PlayerParser.nParameters(in: json)
            let signatures = delivery == nil ? PlayerParser.signatureChallenges(in: json) : []
            var playerScript = ""
            if !challenges.isEmpty || !signatures.isEmpty {
                playerScript = try await playbackScript(for: json, turn: turn)
                try Task.checkCancellation()
                guard accountTurn == turn else { throw YouTubeTVError.notSignedIn }
            } else {
                diagnostic?("player script: unused")
            }
            let solved = challenges.isEmpty ? [:] : try await solveNSig(challenges, playerScript)
            let missing = challenges.filter { solved[$0]?.isEmpty != false }
            guard missing.isEmpty else {
                throw YouTubeTVError.playbackSolverFailed(
                    "The player script did not solve \(missing.count) stream challenge(s)."
                )
            }
            let solvedSignatures = try await signatureSolutions(signatures, playerScript: playerScript)
            // An unavailable optional enrichment must not prevent otherwise valid playback.
            let metadata = try? await RustCore.playbackMetadata(
                JSON.parserRequest("parse_player", json: json, fields: ["video_id": videoID])
            )
            let playback = try PlayerParser.playback(
                from: json,
                now: clock.now(),
                metadata: metadata,
                userAgent: json["request_headers"]["User-Agent"].string ?? TVClient.olderClient.userAgent,
                authorizedAccountID: authenticated ? accountID : nil,
                accountTurn: authenticated ? turn : nil,
                sabrDelivery: delivery != nil,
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
                    return (playback, nil)
                } catch {
                    if !playback.formats.contains(where: { $0.content == .progressive }) {
                        throw error
                    }
                }
            }
            let sabr = delivery == nil ? nil : SABRDelivery(n: solved, isSignedInVOD: authenticated && !live)
            return (playback, sabr)
        } catch let failure as ResolutionFailure {
            // The shared public fetch has no account. Preserve its status for this
            // resolution without renewing a user's credential on a script error.
            try Task.checkCancellation()
            guard accountTurn == turn else { throw YouTubeTVError.notSignedIn }
            report.coreCode = failure.report.coreCode
            report.httpStatus = failure.report.httpStatus
            throw failure.original
        } catch PlayerError.staleSignatureTimestamp {
            throw Self.playerReloadRequested
        } catch YouTubeTVError.requestFailed(401, _) where report.coreCode == .authRequired && retriesWithRenewedSession && route != .anonymousSABR {
            guard let accountID else { throw YouTubeTVError.notSignedIn }
            try requireInUse(accountID, inTurn: turn)
            report = YouTubeTVPlaybackFailure()
            let renewed = try await renewSession(accountID: accountID)
            try requireInUse(accountID, inTurn: turn)
            return try await rustPlayback(
                videoID: videoID,
                session: renewed,
                accountID: accountID,
                turn: turn,
                route: route,
                recovery: &recovery,
                report: &report,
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

    private var freshPlayer: (version: PlayerVersion?, source: String)? {
        guard let cachedPlayer,
              (0..<Self.signatureTimestampLifetime).contains(clock.now().timeIntervalSince(cachedPlayer.fetchedAt))
        else { return nil }
        return (cachedPlayer.version, cachedPlayer.source)
    }

    /// Retrieve the exact public script Core used. A second lookup of the TV page
    /// can select another deployment even immediately after the player request.
    private func playbackScript(for answer: JSON, turn: Int) async throws -> String {
        guard !answer["script"].isNull else {
            diagnostic?("player script: legacy")
            return try await downgradedPlayerScript()
        }
        let version = try PlayerVersion(answer["script"])
        if let timestamp = answer["signature_timestamp"].int, timestamp != version.timestamp {
            throw YouTubeTVError.invalidResponse
        }
        if let scriptPreparation { await scriptPreparation.value }
        try Task.checkCancellation()
        guard accountTurn == turn else { throw YouTubeTVError.notSignedIn }
        if let cached = freshPlayer, cached.version == version {
            diagnostic?("player script: cached")
            return cached.source
        }
        if let cachedPlayer {
            diagnostic?(cachedPlayer.version == version ? "player script: expired" : "player script: changed")
        } else {
            diagnostic?("player script: cold")
        }
        if let load = scriptLoads[version] { return try await load.value }
        let load = Task {
            defer { scriptLoads[version] = nil }
            return try await loadCorePlayer(version: version)
        }
        scriptLoads[version] = load
        return try await load.value
    }

    private func loadCorePlayer(version: PlayerVersion?) async throws -> String {
        var request: [String: Any] = [
            "type": "player_script", "config": coreConfig, "warm": false, "timeout_ms": 5_000,
        ]
        request["player_id"] = version?.id
        request["kind"] = version?.kind
        var report = YouTubeTVPlaybackFailure()
        let answer: JSON
        do {
            let data = try await playbackCall(JSONSerialization.data(withJSONObject: request))
            answer = try RustCore.object(from: data) { code, status in
                report.coreCode = code
                report.httpStatus = status
            }
        } catch {
            throw ResolutionFailure(original: error, report: report)
        }
        let actual = answer["player_id"].isNull ? nil : try PlayerVersion(answer)
        guard let source = answer["source"].string, !source.isEmpty,
              version == nil || actual == version else { throw YouTubeTVError.invalidResponse }
        // Keep sharing the prepared String when a six-hour refresh returns the
        // exact same bytes. A separate copy costs a full comparison on every play.
        if let actual, let cached = cachedPlayer, cached.version == actual,
           cached.source.utf8.elementsEqual(source.utf8) {
            cachedPlayer = (actual, cached.source, clock.now())
            return cached.source
        }
        cachedPlayer = (actual, source, clock.now())
        downgradedSignatureTimestamp = nil
        return source
    }

    /// Watch tracking and older player answers without a script reference.
    private func downgradedPlayerScript() async throws -> String {
        if let scriptPreparation { await scriptPreparation.value }
        if let cached = freshPlayer, cached.version?.kind != "current" {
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
        cachedPlayer = (nil, source, clock.now())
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

    nonisolated func supportsRecommendationFeedback(for video: YouTubeTVVideo) -> Bool {
        video.recommendationFeedback?.viewer.clientID == clientID
    }

    func markNotInterested(in video: YouTubeTVVideo, accountID: String) async throws -> Bool {
        guard let feedback = video.recommendationFeedback else { return false }
        let viewer = feedback.viewer
        guard viewer.clientID == clientID, viewer.accountID == accountID else { throw YouTubeTVError.notSignedIn }
        var session = try await session(of: accountID, inTurn: viewer.turn)
        var action = feedback.action
        var mayRenew = true
        // One renewal across both requests. A rejected submission retries only the submission.
        while true {
            try Task.checkCancellation()
            try requireInUse(accountID, inTurn: viewer.turn)
            var request: [String: Any] = [
                "config": coreConfig, "credential": coreCredential(session),
                "client_version": clientVersion, "user_agent": HTTP.tvUserAgent,
                "visitor_data": visitorData ?? "",
            ]
            switch action {
            case .panel(let params):
                request["type"] = "recommendation_menu"
                request["panel_params"] = params
            case .direct(let token):
                request["type"] = "not_interested"
                request["feedback_token"] = token
            }
            let data = try await controlCall(JSONSerialization.data(withJSONObject: request))
            try requireInUse(accountID, inTurn: viewer.turn)
            do {
                let result = try RustCore.object(from: data)
                switch action {
                case .panel:
                    guard let token = result["feedback_token"].string, !token.isEmpty else { return false }
                    action = .direct(token)
                case .direct:
                    guard result["processed"].bool == true else { throw YouTubeTVError.invalidResponse }
                    return true
                }
            } catch YouTubeTVError.requestFailed(401, _) where mayRenew {
                mayRenew = false
                try Task.checkCancellation()
                session = try await renewSession(accountID: accountID)
            }
        }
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
        request["config"] = coreConfig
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
            authorizedAccountID: authorizedAccountID,
            loudness: loudness
        )
        playback.metadata = metadata
        return playback
    }
}
