import Foundation

// The complete public interface of YouTubeTVKit.
// Everything else in this module is implementation detail.

// MARK: - Creating a client

/// Namespace for creating clients.
public enum YouTubeTV {
    /// Returns a client that signs in to YouTube and calls it as the YouTube TV app does.
    public static func client(_ configuration: YouTubeTVConfiguration = .standard) -> any YouTubeTVClient {
        TVClientCore.live(configuration)
    }
}

/// Optional overrides for a client. `.standard` needs no setup.
/// The portable core uses its own network transport. These overrides do not isolate a live
/// client for offline tests; use a scripted `YouTubeTVClient` instead.
public struct YouTubeTVConfiguration: Sendable {
    /// Controls which identity asks for playback. Browsing and watch reporting are unchanged.
    public enum PlaybackAccountPolicy: Sendable {
        /// Use the active session when available.
        case accountFirst
        /// Ask as a guest first, allowing Core to use the active session for gated media.
        case anonymousFirst
        /// Always request media without an account credential.
        case anonymous
    }

    public var playbackAccountPolicy: PlaybackAccountPolicy
    /// Prefer TV SABR when playing without a session or with the anonymous policy.
    /// Unsupported streams can fall back once to direct anonymous playback.
    public var preferAnonymousSABR: Bool
    /// Session for requests issued by the Swift adapter.
    public var urlSession: URLSession
    /// Keychain service that holds sign-in sessions, one per account.
    public var keychainServiceName: String
    /// Folder that holds sign-in sessions in place of the Keychain, readable only by the user.
    ///
    /// For Mac apps signed without a developer team. The Keychain ties their items to one build and
    /// shows a permission dialog after every update.
    public var sessionDirectory: URL?
    /// Host that issues and refreshes sign-in tokens.
    public var authBaseURL: URL
    /// Trusted API endpoint ending in /youtubei/v1. Its site root also serves the player,
    /// metadata pages, TV scripts and watch reports. Use a separate Keychain service for tests.
    public var apiBaseURL: URL
    /// Selects separate video and audio files from this SABR delivery for the initial probe.
    /// Returning nil or a pair absent from the playback keeps the default probe.
    public var startupSelection: (@Sendable (YouTubeTVPlayback) -> (video: URL, audio: URL)?)?
    /// Receives sanitized playback-source decisions, for host diagnostics. Contains no tokens
    /// or signed stream URLs.
    public var diagnostic: (@Sendable (String) -> Void)?

    public static var standard: YouTubeTVConfiguration {
        YouTubeTVConfiguration()
    }

    public init(
        urlSession: URLSession = .shared,
        keychainServiceName: String = "YouTubeTVKit.sessions",
        sessionDirectory: URL? = nil,
        authBaseURL: URL = URL(string: "https://www.youtube.com")!,
        apiBaseURL: URL = URL(string: "https://www.youtube.com/youtubei/v1")!,
        playbackAccountPolicy: PlaybackAccountPolicy = .accountFirst,
        preferAnonymousSABR: Bool = false,
        startupSelection: (@Sendable (YouTubeTVPlayback) -> (video: URL, audio: URL)?)? = nil,
        diagnostic: (@Sendable (String) -> Void)? = nil
    ) {
        self.urlSession = urlSession
        self.keychainServiceName = keychainServiceName
        self.sessionDirectory = sessionDirectory
        self.authBaseURL = authBaseURL
        self.apiBaseURL = apiBaseURL
        self.playbackAccountPolicy = playbackAccountPolicy
        self.preferAnonymousSABR = preferAnonymousSABR
        self.startupSelection = startupSelection
        self.diagnostic = diagnostic
    }
}

// MARK: - Client

/// Actions on behalf of the signed-in account.
public protocol YouTubeTVAccountActions: Sendable {
    /// Likes, dislikes or clears the active account's rating of a video.
    func setRating(_ rating: YouTubeTVRating, forVideo videoID: YouTubeTVVideo.ID) async throws

    /// Subscribes the active account to a channel.
    func subscribe(toChannelID channelID: YouTubeTVChannel.ID) async throws

    /// Unsubscribes the active account from a channel.
    func unsubscribe(fromChannelID channelID: YouTubeTVChannel.ID) async throws

    /// Adds a video to the active account's Watch later list.
    func addToWatchLater(videoID: YouTubeTVVideo.ID) async throws

    /// Removes a video from the active account's Watch later list.
    func removeFromWatchLater(videoID: YouTubeTVVideo.ID) async throws

    /// Whether this client can offer “Not interested” on this Home card. No lookup is made.
    /// YouTube may still omit the action when its menu is requested.
    func supportsRecommendationFeedback(for video: YouTubeTVVideo) -> Bool

    /// Sends “Not interested” for this occurrence of a Home recommendation. Returns false
    /// when YouTube does not offer the action. A change of account invalidates the card.
    func markNotInterested(in video: YouTubeTVVideo, accountID: String) async throws -> Bool
}

public extension YouTubeTVAccountActions {
    func supportsRecommendationFeedback(for video: YouTubeTVVideo) -> Bool { false }
    func markNotInterested(in video: YouTubeTVVideo, accountID: String) async throws -> Bool { false }
}

/// A client for YouTube that signs in and calls YouTube as the YouTube TV app does.
///
/// Methods marked "requires sign-in" throw `YouTubeTVError.notSignedIn` when nobody is signed in.
/// Methods marked "personal" also work signed out, but only return the account's content when signed in.
public protocol YouTubeTVClient: YouTubeTVAccountActions, YouTubeTVMetadataClient,
                                  YouTubeTVPlaybackClient, YouTubeTVWatchReporting {
    // MARK: Accounts

    /// Signed-in accounts, most recently used first.
    func accounts() async throws -> [YouTubeTVAccount]

    /// The account used for signed-in requests.
    func activeAccount() async throws -> YouTubeTVAccount?

    /// The channels the active account subscribes to. Requires sign-in.
    func subscribedChannels() async throws -> [YouTubeTVChannel]

    /// Makes `account` the active account. Requires sign-in.
    func selectAccount(_ account: YouTubeTVAccount) async throws

    /// Removes `account` from this device and revokes its access at YouTube. Requires sign-in.
    /// No other account becomes active in its place; call `selectAccount(_:)` to choose one.
    func signOut(_ account: YouTubeTVAccount) async throws

    // MARK: Sign-in

    /// Starts sign-in. Show `userCode` and `verificationURL` to the user, then call
    /// `completeSignIn(_:)` with the returned value.
    func beginSignIn() async throws -> any YouTubeTVSignIn

    /// Waits until the user approves the sign-in on another device, then signs the account in
    /// and makes it active. Cancel the surrounding task to stop waiting.
    func completeSignIn(_ signIn: YouTubeTVSignIn) async throws -> YouTubeTVAccount

    // MARK: Personal content (requires sign-in)

    /// The active account's home feed: rows of recommended videos, in the order and with the
    /// titles YouTube's own TV home screen gives them. Requires sign-in.
    func homeFeed() async throws -> YouTubeTVPage

    /// Latest uploads from the channels the active account subscribes to.
    func subscriptions() async throws -> YouTubeTVPage

    /// The active account's library: its playlists, liked videos and watch history.
    func library() async throws -> YouTubeTVPage

    /// Videos the active account watched, most recent first.
    func watchHistory() async throws -> YouTubeTVPage

    /// Videos the active account liked.
    func likedVideos() async throws -> YouTubeTVPage

    /// Videos the active account saved for later.
    func watchLater() async throws -> YouTubeTVPage

    /// Playlists owned by the active account.
    func savedPlaylists() async throws -> YouTubeTVPage
}

/// Catalog pages and metadata, including local parsing of responses supplied by a host.
public protocol YouTubeTVMetadataClient: Sendable {

    /// Videos in a playlist.
    func playlist(id: YouTubeTVPlaylist.ID) async throws -> YouTubeTVPage

    /// A channel's header and Home shelves. Use `uploads(id:)` for the newest videos.
    func channel(id: YouTubeTVChannel.ID) async throws -> YouTubeTVChannelPage

    /// The public Videos tab, newest first. Pass the previous page's continuation for the same channel.
    func uploads(id: YouTubeTVChannel.ID, continuation: String?) async throws -> YouTubeTVUploadsPage

    /// Search results for `text`.
    func search(_ text: String) async throws -> YouTubeTVPage

    /// A video's details, the active account's rating and subscription state, and related videos.
    func video(id: YouTubeTVVideo.ID) async throws -> YouTubeTVVideoDetails

    /// Public or personalized metadata. A refusal is a record with an availability status.
    func videoMetadata(id: YouTubeTVVideo.ID, parts: [YouTubeTVVideoPart]) async throws -> YouTubeTVVideoMetadata

    /// Public or personalized channel header, with a channel page fallback.
    func channelMetadata(id: YouTubeTVChannel.ID) async throws -> YouTubeTVChannelMetadata

    /// Loads the page that follows a `continuation`.
    func loadMore(_ continuation: YouTubeTVContinuation) async throws -> YouTubeTVPage

    /// Check a members-only listing for this account without requesting streams or reporting a watch.
    func canPlayMembersOnlyVideo(videoID: String, accountID: String) async throws -> Bool
}

/// Stream selection, preparation and recovery for the current viewer.
public protocol YouTubeTVPlaybackClient: Sendable {
    /// A video's HLS manifest, the streams that can be played directly, and its captions.
    /// Works signed in and signed out.
    ///
    /// When playback needs the account, the client checks that the selected media
    /// is being served before returning it.
    func playback(videoID: YouTubeTVVideo.ID) async throws -> YouTubeTVPlayback

    /// Reports the terminal failure to this caller before rethrowing the original error.
    /// Shared resolutions report once per failed caller. Cancellations are not failures.
    func playback(
        videoID: YouTubeTVVideo.ID, onFailure: @Sendable (YouTubeTVPlaybackFailure) -> Void
    ) async throws -> YouTubeTVPlayback

    /// Hints where to start signed-in SABR playback. The player still needs to seek.
    /// Callers share any existing preparation or cached result regardless of the hint.
    func playback(
        videoID: YouTubeTVVideo.ID, startingAt seconds: TimeInterval,
        onFailure: @Sendable (YouTubeTVPlaybackFailure) -> Void
    ) async throws -> YouTubeTVPlayback

    /// Starts resolving a video without changing the active account or beginning playback. A
    /// later `playback(videoID:)` shares the same in-flight work and its completed result. This
    /// is an optional latency hint and returns after scheduling, not after the network finishes.
    func prepare(videoID: YouTubeTVVideo.ID) async

    /// Discards failed media for this video in the current account. The next resolution
    /// can refresh a primed file pair once before switching to an alternative delivery.
    func invalidatePlayback(videoID: YouTubeTVVideo.ID) async
}

/// History reporting uses the identity and tracking data from actual playback.
public protocol YouTubeTVWatchReporting: Sendable {
    /// What YouTube credits a watch of this video to the account by. Ask once for each playing
    /// of a video, then send `report(_:accountID:)` what was watched. Nil when YouTube issued
    /// none, in which case the watch cannot be reported.
    ///
    /// `accountID` names the account that watched. It must be the active one, from the request
    /// through its answer: when it is not, this throws `notSignedIn` and nothing of one account's
    /// is asked or told as another.
    ///
    /// The client can reuse tracking from signed-in playback or ask for it separately.
    func watchTracking(videoID: YouTubeTVVideo.ID, accountID: YouTubeTVAccount.ID) async throws -> YouTubeTVWatchTracking?

    /// Tells YouTube that the account started a video or watched a stretch of it, which puts the
    /// video in the account's watch history with the place reached. The request is signed in as
    /// `accountID` and no other: when that is not the active account, or the account in use has
    /// changed since the ping's tracking was issued, this throws `notSignedIn`.
    func report(_ ping: YouTubeTVWatchPing, accountID: YouTubeTVAccount.ID) async throws
}

public extension YouTubeTVPlaybackClient {
    func playback(videoID: YouTubeTVVideo.ID, startingAt seconds: TimeInterval) async throws -> YouTubeTVPlayback {
        try await playback(videoID: videoID, startingAt: seconds, onFailure: { _ in })
    }

    func playback(
        videoID: YouTubeTVVideo.ID, startingAt seconds: TimeInterval,
        onFailure: @Sendable (YouTubeTVPlaybackFailure) -> Void
    ) async throws -> YouTubeTVPlayback {
        try await playback(videoID: videoID, onFailure: onFailure)
    }

    func invalidatePlayback(videoID: YouTubeTVVideo.ID) async {}
}

public extension YouTubeTVMetadataClient {
    func canPlayMembersOnlyVideo(videoID: String, accountID: String) async throws -> Bool { false }
}

// MARK: - Watch history

/// The values YouTube issues with a signed-in player answer and credits a watch by.
public struct YouTubeTVWatchTracking: Hashable, Sendable {
    public let videoID: String
    /// `ei`, `vm` and `of` in YouTube's own tracking addresses. A report without all three is ignored.
    public let eventID: String
    public let visitorMonitoring: String
    public let origin: String
    /// Which turn of the account in use these were issued in. Each sign-in, switch and sign-out
    /// starts another, so a report of a playing begun before one is refused after it, also when
    /// the same account is in use again.
    public let accountTurn: Int

    public init(videoID: String, eventID: String, visitorMonitoring: String, origin: String, accountTurn: Int = 0) {
        self.videoID = videoID
        self.eventID = eventID
        self.visitorMonitoring = visitorMonitoring
        self.origin = origin
        self.accountTurn = accountTurn
    }

    /// The same values, as issued in `accountTurn`.
    public func issued(inAccountTurn accountTurn: Int) -> YouTubeTVWatchTracking {
        YouTubeTVWatchTracking(videoID: videoID, eventID: eventID, visitorMonitoring: visitorMonitoring, origin: origin, accountTurn: accountTurn)
    }

    /// Reads them from the address YouTube gives for reporting watch time
    /// (`playbackTracking.videostatsWatchtimeUrl.baseUrl`). Nil when any is missing.
    public init?(videoID: String, watchtimeAddress: String) {
        let items = URLComponents(string: watchtimeAddress)?.queryItems ?? []
        func value(_ name: String) -> String? {
            items.first { $0.name == name }?.value.flatMap { $0.isEmpty ? nil : $0 }
        }
        guard let eventID = value("ei"), let visitorMonitoring = value("vm"), let origin = value("of") else {
            return nil
        }
        self.init(videoID: videoID, eventID: eventID, visitorMonitoring: visitorMonitoring, origin: origin)
    }
}

/// One report to YouTube about a playing of a video.
public struct YouTubeTVWatchPing: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        /// The video started playing at this place. It creates the entry in the watch history,
        /// and YouTube ignores `watched` reports that no `started` came before.
        case started(atSeconds: Double)
        /// The stretch played since the last report. Its end is the place to resume from.
        case watched(fromSeconds: Double, toSeconds: Double)
    }

    public let tracking: YouTubeTVWatchTracking
    /// A random name for this playing of the video, the same in every report about it
    /// (YouTube's client playback nonce). See `makePlaybackNonce()`.
    public let playbackNonce: String
    public let durationSeconds: Double
    public let kind: Kind
    /// Marks the video as watched to its end.
    public let isFinal: Bool

    public init(tracking: YouTubeTVWatchTracking, playbackNonce: String, durationSeconds: Double, kind: Kind, isFinal: Bool = false) {
        self.tracking = tracking
        self.playbackNonce = playbackNonce
        self.durationSeconds = durationSeconds
        self.kind = kind
        self.isFinal = isFinal
    }

    /// Sixteen characters of YouTube's nonce alphabet.
    public static func makePlaybackNonce() -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        return String((0..<16).map { _ in alphabet.randomElement()! })
    }

    /// The path under YouTube's site this report is sent to with GET.
    public var path: String {
        switch kind {
        case .started: "api/stats/playback"
        case .watched: "api/stats/watchtime"
        }
    }

    /// The query YouTube's stats server reads, as its TV clients send it. A final report names
    /// no length or place: YouTube takes the video as watched to its end.
    public var queryItems: [URLQueryItem] {
        var items = [URLQueryItem(name: "ns", value: "yt"), URLQueryItem(name: "ver", value: "2")]
        if isFinal {
            items.append(URLQueryItem(name: "final", value: "1"))
        }
        items.append(URLQueryItem(name: "docid", value: tracking.videoID))
        if !isFinal {
            items.append(URLQueryItem(name: "len", value: Self.seconds(durationSeconds)))
        }
        switch kind {
        case .started(let place):
            if !isFinal {
                items.append(URLQueryItem(name: "cmt", value: Self.seconds(place)))
            }
        case .watched(let from, let to):
            items.append(URLQueryItem(name: "st", value: Self.seconds(from)))
            items.append(URLQueryItem(name: "et", value: Self.seconds(to)))
            if !isFinal {
                items.append(URLQueryItem(name: "cmt", value: Self.seconds(to)))
            }
        }
        items += [
            URLQueryItem(name: "cpn", value: playbackNonce),
            URLQueryItem(name: "ei", value: tracking.eventID),
            URLQueryItem(name: "vm", value: tracking.visitorMonitoring),
            URLQueryItem(name: "of", value: tracking.origin),
        ]
        return items
    }

    private static func seconds(_ value: Double) -> String {
        String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), max(0, value))
    }
}

// MARK: - Accounts and sign-in

/// A signed-in YouTube account.
public struct YouTubeTVAccount: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let name: String
    public let email: String?
    public let handle: String?
    public let avatarURL: URL?

    public init(id: String, name: String, email: String? = nil, handle: String? = nil, avatarURL: URL? = nil) {
        self.id = id
        self.name = name
        self.email = email
        self.handle = handle
        self.avatarURL = avatarURL
    }
}

/// An in-progress sign-in.
public protocol YouTubeTVSignIn: Sendable {
    /// Code the user enters at `verificationURL`, for example `"ABC-DEF-GHIJ"`.
    var userCode: String { get }
    /// Page where the user enters `userCode`. Also the payload to show as a QR code.
    var verificationURL: URL { get }
    /// Time after which the code is no longer accepted.
    var expiresAt: Date { get }
}

// MARK: - Content

/// A video.
public struct YouTubeTVVideo: Identifiable, Hashable, Sendable {
    public let id: String
    public internal(set) var title: String
    public internal(set) var channelID: String?
    /// All the names of a video that several channels share, as in "A, B and C". The ID is the uploader's.
    public internal(set) var channelTitle: String?
    /// The show's playlist, on a card that stands for a show and plays one of its episodes. Such
    /// a card has no length, view count or date of the episode.
    public internal(set) var showPlaylistID: String?
    public let thumbnailURL: URL?
    /// Nil for live and upcoming streams.
    public let durationSeconds: Double?
    /// As YouTube shows it, for example `"1.2M views"`, `"7.6K watching"` or a bare count like `"1.3M"`.
    public internal(set) var viewCountLabel: String?
    /// As YouTube shows it, for example `"3 days ago"`.
    public internal(set) var publishedLabel: String?
    public let isLive: Bool
    public let isShort: Bool
    /// Core's classification of this card. Missing signals stay unknown.
    public internal(set) var contentKind = YouTubeTVContentKind(kind: "unknown")
    public internal(set) var access: YouTubeTVCardAccess?
    /// The listing's explicit playability flag, when present. A watch link alone is inconclusive.
    public internal(set) var isPlayable: Bool?
    /// True only when the card explicitly identifies a movie.
    public var isMovie: Bool { contentKind.kind == "movie" }
    /// True for a premiere or a live stream that has not started yet.
    public let isUpcoming: Bool
    /// How much of the video the active account has already watched, as a percentage.
    /// Nil when it has not been watched or nobody is signed in.
    public let watchPercent: Int?
    /// Where YouTube suggests resuming the video, in seconds. Nil to start from the beginning.
    public let resumePositionSeconds: Double?
    /// Labels YouTube shows on the video, such as `"New"`, `"4K"` or `"CC"`.
    public internal(set) var badgeLabels: [String]
    var recommendationFeedback: RecommendationFeedback?

    public init(
        id: String,
        title: String,
        channelID: String? = nil,
        channelTitle: String? = nil,
        thumbnailURL: URL? = nil,
        durationSeconds: Double? = nil,
        viewCountLabel: String? = nil,
        publishedLabel: String? = nil,
        isLive: Bool = false,
        isShort: Bool = false,
        isUpcoming: Bool = false,
        watchPercent: Int? = nil,
        resumePositionSeconds: Double? = nil,
        badgeLabels: [String] = []
    ) {
        self.id = id
        self.title = title
        self.channelID = channelID
        self.channelTitle = channelTitle
        self.thumbnailURL = thumbnailURL
        self.durationSeconds = durationSeconds
        self.viewCountLabel = viewCountLabel
        self.publishedLabel = publishedLabel
        self.isLive = isLive
        self.isShort = isShort
        self.isUpcoming = isUpcoming
        self.watchPercent = watchPercent
        self.resumePositionSeconds = resumePositionSeconds
        self.badgeLabels = badgeLabels
    }

    public init(
        id: String,
        title: String,
        channelID: String? = nil,
        channelTitle: String? = nil,
        thumbnailURL: URL? = nil,
        durationSeconds: Double? = nil,
        viewCountLabel: String? = nil,
        publishedLabel: String? = nil,
        isLive: Bool = false,
        isShort: Bool = false,
        isUpcoming: Bool = false,
        watchPercent: Int? = nil,
        resumePositionSeconds: Double? = nil,
        badgeLabels: [String] = [],
        contentKind: YouTubeTVContentKind,
        access: YouTubeTVCardAccess? = nil,
        isPlayable: Bool? = nil,
        showPlaylistID: String? = nil
    ) {
        self.init(
            id: id, title: title, channelID: channelID, channelTitle: channelTitle, thumbnailURL: thumbnailURL,
            durationSeconds: durationSeconds, viewCountLabel: viewCountLabel, publishedLabel: publishedLabel,
            isLive: isLive, isShort: isShort, isUpcoming: isUpcoming, watchPercent: watchPercent,
            resumePositionSeconds: resumePositionSeconds, badgeLabels: badgeLabels
        )
        self.contentKind = contentKind
        self.access = access
        self.isPlayable = isPlayable
        self.showPlaylistID = showPlaylistID
    }
}

/// A playlist.
public struct YouTubeTVPlaylist: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let videoCount: Int?
    public let thumbnailURL: URL?
    public let channelTitle: String?

    public init(id: String, title: String, videoCount: Int? = nil, thumbnailURL: URL? = nil, channelTitle: String? = nil) {
        self.id = id
        self.title = title
        self.videoCount = videoCount
        self.thumbnailURL = thumbnailURL
        self.channelTitle = channelTitle
    }
}

/// A channel.
public struct YouTubeTVChannel: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let handle: String?
    public let avatarURL: URL?
    /// As YouTube shows it, for example `"1.2M subscribers"`.
    public let subscriberCountLabel: String?
    public let videoCountLabel: String?

    public init(
        id: String,
        title: String,
        handle: String? = nil,
        avatarURL: URL? = nil,
        subscriberCountLabel: String? = nil,
        videoCountLabel: String? = nil
    ) {
        self.id = id
        self.title = title
        self.handle = handle
        self.avatarURL = avatarURL
        self.subscriberCountLabel = subscriberCountLabel
        self.videoCountLabel = videoCountLabel
    }
}

/// An item on a page.
public enum YouTubeTVItem: Hashable, Sendable {
    case video(YouTubeTVVideo)
    case playlist(YouTubeTVPlaylist)
    case channel(YouTubeTVChannel)
}

/// A titled group of items, such as a shelf or row.
public struct YouTubeTVSection: Hashable, Sendable {
    /// Nil when the page is a single untitled list.
    public let title: String?
    public let items: [YouTubeTVItem]
    /// Loads more items for this section. Nil when the section is complete.
    public let continuation: YouTubeTVContinuation?

    public init(title: String?, items: [YouTubeTVItem], continuation: YouTubeTVContinuation? = nil) {
        self.title = title
        self.items = items
        self.continuation = continuation
    }
}

/// One page of results, grouped into sections as YouTube groups them.
public struct YouTubeTVPage: Hashable, Sendable {
    public let sections: [YouTubeTVSection]
    // A continuation of the whole page, which YouTube offers on some pages. Not part of the interface.
    let pageContinuation: YouTubeTVContinuation?

    public init(sections: [YouTubeTVSection]) {
        self.sections = sections
        self.pageContinuation = nil
    }

    init(sections: [YouTubeTVSection], pageContinuation: YouTubeTVContinuation?) {
        self.sections = sections
        self.pageContinuation = pageContinuation
    }

    /// Every item on the page, in order.
    public var items: [YouTubeTVItem] {
        sections.flatMap(\.items)
    }

    public var videos: [YouTubeTVVideo] {
        items.compactMap(\.video)
    }

    public var playlists: [YouTubeTVPlaylist] {
        items.compactMap(\.playlist)
    }

    public var channels: [YouTubeTVChannel] {
        items.compactMap(\.channel)
    }

    /// Loads the next page. Nil on the last page. On a page with several sections this continues
    /// the page when YouTube offers that, and otherwise the first section; to continue another
    /// section use its own `continuation`.
    public var continuation: YouTubeTVContinuation? {
        pageContinuation ?? sections.first?.continuation
    }

    /// This page's sections followed by those of a page loaded with its `continuation`. The
    /// result continues from where `more` ends.
    public func appending(_ more: YouTubeTVPage) -> YouTubeTVPage {
        var sections = self.sections
        if let last = sections.last, let first = more.sections.first,
           last.title == first.title, last.continuation == nil {
            // A section that carries on keeps its videos together.
            sections[sections.count - 1] = YouTubeTVSection(title: last.title, items: last.items + first.items, continuation: first.continuation)
            sections.append(contentsOf: more.sections.dropFirst())
        } else {
            sections.append(contentsOf: more.sections)
        }
        return YouTubeTVPage(sections: sections, pageContinuation: more.pageContinuation)
    }

    /// Appends a page loaded with this page's `continuation`, at the end, without repeating a
    /// video already on the page: YouTube may overlap the end of one page with the start of the
    /// next. The result continues from where `more` ends. Its first section's own token is
    /// dropped, because it was either what was continued or is not the page's continuation.
    /// Preserve classification and access from repeated cards without replacing watch state.
    public func appendingUniqueVideos(_ more: YouTubeTVPage) -> YouTubeTVPage {
        var seen = Set(videos.map(\.id))
        var movies: [String: YouTubeTVContentKind] = [:]
        var restrictions: [String: (access: YouTubeTVCardAccess, playable: Bool?)] = [:]
        let unique = YouTubeTVPage(
            sections: more.sections.map { section in
                YouTubeTVSection(
                    title: section.title,
                    items: section.items.filter { item in
                        guard case .video(let video) = item else { return true }
                        if seen.insert(video.id).inserted { return true }
                        if video.isMovie { movies[video.id] = video.contentKind }
                        if let access = video.access {
                            let previous = restrictions[video.id]
                            if previous?.access != .offer || access == .offer {
                                let known = previous?.access == access ? previous?.playable : nil
                                restrictions[video.id] = (access, video.isPlayable ?? known)
                            }
                        }
                        return false
                    },
                    continuation: section.continuation
                )
            },
            pageContinuation: more.pageContinuation
        )
        var joined = YouTubeTVPage(sections: sections).appending(unique).sections
        if !movies.isEmpty || !restrictions.isEmpty {
            joined = joined.map { section in
                let items = section.items.map { item in
                    guard case .video(var video) = item else { return item }
                    if !video.isMovie, let kind = movies[video.id] { video.contentKind = kind }
                    if let other = restrictions[video.id], video.access != .offer || other.access == .offer {
                        if video.access != other.access || other.playable != nil { video.isPlayable = other.playable }
                        video.access = other.access
                    }
                    return .video(video)
                }
                return YouTubeTVSection(title: section.title, items: items, continuation: section.continuation)
            }
        }
        if let first = joined.first {
            joined[0] = YouTubeTVSection(title: first.title, items: first.items)
        }
        return YouTubeTVPage(sections: joined, pageContinuation: unique.continuation)
    }
}

/// A handle for the page that follows. Pass it to `YouTubeTVClient.loadMore(_:)`.
public struct YouTubeTVContinuation: Hashable, Sendable {
    // Opaque to callers: the request to repeat and the token that continues it.
    let request: ContinuationRequest
    var homeViewer: HomeViewer?

    /// Creates an opaque continuation for a client fixture without exposing live request details.
    /// Creates a continuation for a caller that has the request and opaque token supplied by
    /// YouTube. This is useful for custom transports and deterministic host tests.
    public static func continuation(command: String = "browse", token: String) -> YouTubeTVContinuation {
        let operation = InnerTubeCommand(rawValue: command) ?? .browse
        let catalog: InnerTubeCommand = operation == .video || operation == .channel ? .browse : operation
        return YouTubeTVContinuation(request: ContinuationRequest(command: catalog, token: token))
    }
}

/// A channel's header and Home shelves.
public struct YouTubeTVChannelPage: Hashable, Sendable {
    public let channel: YouTubeTVChannel
    public let description: String?
    public let bannerURL: URL?
    public let page: YouTubeTVPage
    /// Cards from the Home shelves, including recommendations. Use `uploads(id:)` for uploads.
    public internal(set) var uploadCards: [YouTubeTVCard] = []

    public init(channel: YouTubeTVChannel, description: String? = nil, bannerURL: URL? = nil, page: YouTubeTVPage) {
        self.channel = channel
        self.description = description
        self.bannerURL = bannerURL
        self.page = page
    }

    public init(
        channel: YouTubeTVChannel,
        description: String? = nil,
        bannerURL: URL? = nil,
        page: YouTubeTVPage,
        uploadCards: [YouTubeTVCard]
    ) {
        self.init(channel: channel, description: description, bannerURL: bannerURL, page: page)
        self.uploadCards = uploadCards
    }
}

/// A video's details.
public struct YouTubeTVVideoDetails: Hashable, Sendable {
    public let videoID: String
    public let title: String
    public let channel: YouTubeTVChannel?
    public let viewCountLabel: String?
    public let publishedLabel: String?
    public let isLive: Bool
    /// The active account's rating of the video. Nil when signed out.
    public let rating: YouTubeTVRating?
    /// Whether the active account subscribes to `channel`. Nil when signed out or unknown.
    public let isSubscribed: Bool?
    /// Videos related to the video.
    public let related: YouTubeTVPage
    /// Video cards from the same next response, without another request.
    public internal(set) var relatedCards: [YouTubeTVCard] = []

    public init(
        videoID: String,
        title: String,
        channel: YouTubeTVChannel? = nil,
        viewCountLabel: String? = nil,
        publishedLabel: String? = nil,
        isLive: Bool = false,
        rating: YouTubeTVRating? = nil,
        isSubscribed: Bool? = nil,
        related: YouTubeTVPage
    ) {
        self.videoID = videoID
        self.title = title
        self.channel = channel
        self.viewCountLabel = viewCountLabel
        self.publishedLabel = publishedLabel
        self.isLive = isLive
        self.rating = rating
        self.isSubscribed = isSubscribed
        self.related = related
    }

    public init(
        videoID: String,
        title: String,
        channel: YouTubeTVChannel? = nil,
        viewCountLabel: String? = nil,
        publishedLabel: String? = nil,
        isLive: Bool = false,
        rating: YouTubeTVRating? = nil,
        isSubscribed: Bool? = nil,
        related: YouTubeTVPage,
        relatedCards: [YouTubeTVCard]
    ) {
        self.init(
            videoID: videoID, title: title, channel: channel, viewCountLabel: viewCountLabel,
            publishedLabel: publishedLabel, isLive: isLive, rating: rating, isSubscribed: isSubscribed,
            related: related
        )
        self.relatedCards = relatedCards
    }
}

// MARK: - Playback

/// An HLS manifest that switches quality automatically while playing.
public struct YouTubeTVHLSManifest: Hashable, Sendable {
    public let url: URL
    /// The tallest resolution known for this manifest, when available.
    public let maxHeight: Int?
    /// The highest frame rate known for this manifest, when available.
    public let maxFPS: Double?
    /// The manifest's audio, the default first. Empty when unknown, as for a live stream.
    public let audio: [AudioRendition]

    public struct AudioRendition: Hashable, Sendable {
        /// Unique in the manifest, and the name a player shows.
        public let name: String
        public let languageCode: String?
        /// Integrated loudness in LUFS, as YouTube measured it.
        public let loudness: Double?

        public init(name: String, languageCode: String? = nil, loudness: Double? = nil) {
            self.name = name
            self.languageCode = languageCode
            self.loudness = loudness
        }
    }

    public init(url: URL, maxHeight: Int? = nil, maxFPS: Double? = nil, audio: [AudioRendition] = []) {
        self.url = url
        self.maxHeight = maxHeight
        self.maxFPS = maxFPS
        self.audio = audio
    }
}

/// A titled section of a video, such as an intro.
public struct YouTubeTVChapter: Identifiable, Hashable, Sendable {
    public var id: String { "\(Int(startSeconds)):\(title)" }
    public let title: String
    public let startSeconds: Double
    public let endSeconds: Double
    /// YouTube's own frame for the chapter, where the watch page lists one.
    public let thumbnailURL: URL?

    public init(title: String, startSeconds: Double, endSeconds: Double, thumbnailURL: URL? = nil) {
        self.title = title
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.thumbnailURL = thumbnailURL
    }
}

/// How YouTube serves a video to this client.
public struct YouTubeTVPlayback: Hashable, Sendable {
    public let videoID: String
    /// Nil when YouTube does not repeat it in the player response.
    public let title: String?
    public let channelID: String?
    public let channelTitle: String?
    public let durationSeconds: Double?
    public let description: String?
    public let isLive: Bool
    /// The HLS address for this playback. Core can serve separate streams over loopback.
    public let hlsManifest: YouTubeTVHLSManifest?
    /// Streams with a direct URL, best quality last. Does not include the HLS manifest.
    /// Video-only and audio-only streams cannot be played on their own.
    public let formats: [YouTubeTVStreamFormat]
    /// Caption tracks in WebVTT format.
    public let captions: [YouTubeTVCaptionTrack]
    public let chapters: [YouTubeTVChapter]
    /// The core's typed view of this player answer. No watch page is fetched.
    public internal(set) var metadata: YouTubeTVVideoMetadata?
    /// YouTube's storyboard spec for the video: where its sprite sheets of small preview frames
    /// are and how they are laid out. Nil when YouTube offers none, such as for live streams.
    public let storyboardSpec: String?
    /// HTTP headers to send when loading the manifest, the streams and the captions.
    public let requestHeaders: [String: String]
    /// After this time, resolve again before starting a new playback session.
    public let expiresAt: Date
    /// The values YouTube credits a watch of this video to the active account by, from the answer
    /// that also served these streams. Nil when nobody is signed in or YouTube issued none.
    public let watchTracking: YouTubeTVWatchTracking?
    /// The account whose sign-in asked YouTube for these streams. Nil when YouTube served them
    /// to a viewer without an account.
    public let authorizedAccountID: String?
    /// The integrated loudness of the video's own audio in LUFS, as YouTube measured it. Prefer the value
    /// of the format or HLS rendition that plays.
    public let loudness: Double?
    /// The separate SABR files whose first fragments Core fetched for this playback.
    /// A host may use this to distinguish a primed open from a cold quality change.
    public internal(set) var primedFiles: (video: URL, audio: URL)?
    /// The signed-in SABR HLS video segment containing the requested start time, in seconds.
    /// Nil when the segment is unknown. The player chooses where to seek.
    public internal(set) var sabrVideoSegment: Range<TimeInterval>?
    /// The WebM cue interval containing the requested start time for the signed-in SABR
    /// video in `primedFiles`, in seconds. Nil when unknown. The player chooses where to seek.
    public internal(set) var sabrFileSegment: Range<TimeInterval>?
    /// Opaque transport of a generated HLS manifest. Keep the playback value alive while playing.
    public var playableAsset: YouTubeTVPlayableAsset?

    public init(
        videoID: String,
        title: String? = nil,
        channelID: String? = nil,
        channelTitle: String? = nil,
        durationSeconds: Double? = nil,
        description: String? = nil,
        isLive: Bool = false,
        hlsManifest: YouTubeTVHLSManifest? = nil,
        formats: [YouTubeTVStreamFormat],
        captions: [YouTubeTVCaptionTrack] = [],
        chapters: [YouTubeTVChapter] = [],
        storyboardSpec: String? = nil,
        requestHeaders: [String: String] = [:],
        expiresAt: Date,
        watchTracking: YouTubeTVWatchTracking? = nil,
        authorizedAccountID: String? = nil,
        loudness: Double? = nil
    ) {
        self.videoID = videoID
        self.title = title
        self.channelID = channelID
        self.channelTitle = channelTitle
        self.durationSeconds = durationSeconds
        self.description = description
        self.isLive = isLive
        self.hlsManifest = hlsManifest
        self.formats = formats
        self.captions = captions
        self.chapters = chapters
        self.storyboardSpec = storyboardSpec
        self.requestHeaders = requestHeaders
        self.expiresAt = expiresAt
        self.watchTracking = watchTracking
        self.authorizedAccountID = authorizedAccountID
        self.loudness = loudness
    }
    public static func == (lhs: YouTubeTVPlayback, rhs: YouTubeTVPlayback) -> Bool {
        lhs.videoID == rhs.videoID && lhs.title == rhs.title && lhs.channelID == rhs.channelID
            && lhs.channelTitle == rhs.channelTitle && lhs.durationSeconds == rhs.durationSeconds
            && lhs.description == rhs.description && lhs.isLive == rhs.isLive
            && lhs.hlsManifest == rhs.hlsManifest && lhs.formats == rhs.formats
            && lhs.captions == rhs.captions && lhs.chapters == rhs.chapters
            && lhs.metadata == rhs.metadata
            && lhs.storyboardSpec == rhs.storyboardSpec && lhs.requestHeaders == rhs.requestHeaders
            && lhs.expiresAt == rhs.expiresAt
            && lhs.watchTracking == rhs.watchTracking && lhs.authorizedAccountID == rhs.authorizedAccountID
            && lhs.loudness == rhs.loudness
            && lhs.primedFiles?.video == rhs.primedFiles?.video && lhs.primedFiles?.audio == rhs.primedFiles?.audio
            && lhs.sabrVideoSegment == rhs.sabrVideoSegment
            && lhs.sabrFileSegment == rhs.sabrFileSegment
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(videoID)
        hasher.combine(hlsManifest)
        hasher.combine(formats)
        hasher.combine(expiresAt)
        hasher.combine(authorizedAccountID)
        hasher.combine(sabrVideoSegment)
        hasher.combine(sabrFileSegment)
    }

}

/// A stream that can be played directly.
public struct YouTubeTVStreamFormat: Identifiable, Hashable, Sendable {
    public enum Content: Hashable, Sendable {
        /// Video with sound.
        case progressive
        /// Video without sound.
        case videoOnly
        /// Sound only.
        case audioOnly
    }

    /// YouTube's format number, unique within a video.
    public let id: String
    public let url: URL
    public let content: Content
    public let mimeType: String?
    public let width: Int?
    public let height: Int?
    public let fps: Double?
    public let bitrate: Int?
    /// For example `"AUDIO_QUALITY_MEDIUM"`.
    public let audioQuality: String?
    /// YouTube's audio-track metadata, when this is an audio-only format.
    public let audioTrack: AudioTrack?

    public struct AudioTrack: Hashable, Sendable {
        public let displayName: String?
        public let languageCode: String?
        public let isOriginal: Bool
        public let isDefault: Bool
        public let isDubbed: Bool
        public let isAutoDubbed: Bool
        public let isDescriptive: Bool

        public init(displayName: String? = nil, languageCode: String? = nil, isOriginal: Bool = false, isDefault: Bool = false, isDubbed: Bool = false, isAutoDubbed: Bool = false, isDescriptive: Bool = false) {
            self.displayName = displayName
            self.languageCode = languageCode
            self.isOriginal = isOriginal
            self.isDefault = isDefault
            self.isDubbed = isDubbed
            self.isAutoDubbed = isAutoDubbed
            self.isDescriptive = isDescriptive
        }
    }
    /// For example `"1080p"`.
    public let qualityLabel: String?
    /// The byte range of the stream's initialization segment, as YouTube gives it.
    public let initRange: String?
    /// The byte range of the stream's index, as YouTube gives it.
    public let indexRange: String?
    /// The stream's length in bytes.
    public let contentLength: Int?
    /// The codecs of the stream, from its MIME type.
    public let codecs: String?
    /// The integrated loudness of its audio in LUFS, as YouTube measured it.
    public let loudness: Double?
    /// A copy of a track with its dynamic range compressed (DRC) or its voices boosted.
    public let isAlteredMix: Bool

    public init(
        id: String,
        url: URL,
        content: Content,
        mimeType: String? = nil,
        width: Int? = nil,
        height: Int? = nil,
        fps: Double? = nil,
        bitrate: Int? = nil,
        audioQuality: String? = nil,
        audioTrack: AudioTrack? = nil,
        qualityLabel: String? = nil,
        initRange: String? = nil,
        indexRange: String? = nil,
        contentLength: Int? = nil,
        codecs: String? = nil,
        loudness: Double? = nil,
        isAlteredMix: Bool = false
    ) {
        self.id = id
        self.url = url
        self.content = content
        self.mimeType = mimeType
        self.width = width
        self.height = height
        self.fps = fps
        self.bitrate = bitrate
        self.audioQuality = audioQuality
        self.audioTrack = audioTrack
        self.qualityLabel = qualityLabel
        self.initRange = initRange
        self.indexRange = indexRange
        self.contentLength = contentLength
        self.codecs = codecs
        self.loudness = loudness
        self.isAlteredMix = isAlteredMix
    }
}

/// A caption track of a video.
public struct YouTubeTVCaptionTrack: Identifiable, Hashable, Sendable {
    public let id: String
    public let languageCode: String
    public let label: String
    public let url: URL
    public let isAutoGenerated: Bool

    public init(id: String, languageCode: String, label: String, url: URL, isAutoGenerated: Bool = false) {
        self.id = id
        self.languageCode = languageCode
        self.label = label
        self.url = url
        self.isAutoGenerated = isAutoGenerated
    }
}

// MARK: - Actions

/// A user's rating of a video.
public enum YouTubeTVRating: Hashable, Sendable {
    case like
    case dislike
    case none
}

// MARK: - Errors

/// Why a call to `YouTubeTVClient` failed.
public enum YouTubeTVError: Error, Equatable, Sendable {
    /// The call requires sign-in and nobody is signed in.
    case notSignedIn
    /// The account is not signed in on this device.
    case unknownAccount
    /// The sign-in code expired before the user approved it. Call `beginSignIn()` again.
    case signInExpired
    /// The user declined the sign-in.
    case signInDeclined
    /// YouTube rejected the saved sign-in. Sign in again.
    case sessionExpired
    /// The request could not reach YouTube.
    case network(String)
    /// YouTube refused the request.
    case requestFailed(statusCode: Int?, message: String)
    /// YouTube answered with something this library could not read.
    case invalidResponse
    /// YouTube asked an anonymous client to verify it is not a bot. This is a request-trust
    /// challenge, not proof that this video requires an account.
    case playbackVerificationRequired
    /// YouTube will not play the video.
    case playbackBlocked(YouTubeTVPlaybackBlock)
    /// The player-script solver failed. The message says how.
    case playbackSolverFailed(String)
    /// YouTube offered no stream with a direct URL for the video.
    case streamsUnavailable
}

/// Why YouTube will not play a video.
public enum YouTubeTVPlaybackBlock: Hashable, Sendable {
    case ageRestricted
    /// This video explicitly requires an account. Anonymous bot-verification challenges use
    /// `YouTubeTVError.playbackVerificationRequired` instead.
    case requiresSignIn
    /// The video is not available in the viewer's country.
    case regionBlocked
    case membersOnly
    /// The video is private, removed or otherwise unavailable.
    case unavailable
    /// A live stream that has not started or has ended.
    case offline
    case other(String)
}

extension YouTubeTVItem {
    public var video: YouTubeTVVideo? {
        if case .video(let video) = self { return video }
        return nil
    }

    public var playlist: YouTubeTVPlaylist? {
        if case .playlist(let playlist) = self { return playlist }
        return nil
    }

    public var channel: YouTubeTVChannel? {
        if case .channel(let channel) = self { return channel }
        return nil
    }
}

/// A library-owned playable transport. It is opaque so portable hosts need no AVFoundation type,
/// and a generated HLS loader cannot be confused with another playback of the same video.
public final class YouTubeTVPlayableAsset: @unchecked Sendable {
    private let loader: AnyObject
    let assetFactory: @Sendable () -> AnyObject

    init(loader: AnyObject, makeAVAsset: @escaping @Sendable () -> AnyObject) {
        self.loader = loader
        self.assetFactory = makeAVAsset
    }
}

#if canImport(AVFoundation)
import AVFoundation

extension YouTubeTVPlayableAsset {
    /// A fresh AVFoundation asset whose loader is retained by this handle.
    public func makeAVAsset() -> AVURLAsset { assetFactory() as! AVURLAsset }

    /// Restricts an HLS master to the selected media playlist URLs from AVAssetVariant.
    /// Retain the returned handle while playing. Keep the original asset for Auto and subsequent
    /// selections. Only the playback user agent is forwarded to the media hosts.
    public static func selectingHLSVariants(
        _ variants: Set<URL>, in asset: AVURLAsset, userAgent: String? = nil
    ) async throws -> YouTubeTVPlayableAsset {
        try Task.checkCancellation()
        guard !variants.isEmpty else { throw YouTubeTVError.streamsUnavailable }
        let delegate = asset.resourceLoader.delegate
        let previous = delegate as? HLSVariantResourceLoader
        let generated = previous?.generated ?? delegate as? ServedHLSResourceLoader
        let source: (String, URL)
        if let previous {
            // Apply manual quality inside an existing restriction, such as SDR-only Auto.
            source = (previous.master, previous.baseURL)
        } else if let generated {
            source = (generated.master, asset.url)
        } else {
            source = try await HLSVariantResourceLoader.readMaster(at: asset.url, userAgent: userAgent)
        }
        let master = try HLSVariantPlaylist.filtered(source.0, baseURL: source.1, variants: variants)
        try Task.checkCancellation()
        let loader = HLSVariantResourceLoader(master: master, baseURL: source.1, generated: generated,
                                              userAgent: userAgent ?? previous?.userAgent)
        return YouTubeTVPlayableAsset(loader: loader) { loader.makeAsset() }
    }
}

extension YouTubeTVPlayback {
    var directAssetURL: URL? {
        if hlsManifest?.url.scheme == "yttv-hls" { return nil }
        return hlsManifest?.url ?? formats.last(where: { $0.content == .progressive })?.url
    }

    /// A ready AVFoundation asset. Throws when the playback has no directly playable stream.
    public func makeAVAsset() throws -> AVURLAsset {
        if let playableAsset { return playableAsset.makeAVAsset() }
        guard let url = directAssetURL else { throw YouTubeTVError.streamsUnavailable }
        return AVURLAsset(url: url, options: requestHeaders.isEmpty ? nil : [
            "AVURLAssetHTTPHeaderFieldsKey": requestHeaders,
        ])
    }
}
#endif
