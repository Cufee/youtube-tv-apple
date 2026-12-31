import Foundation

/// Core selects metadata sources and fields. An empty list requests everything.
public enum YouTubeTVVideoPart: String, Sendable {
    case details, chapters, storyboard, player
    case watchPage = "watch_page"
}

/// Keep new signals intact even when a host doesn't yet recognize the kind.
public struct YouTubeTVContentKind: Decodable, Hashable, Sendable {
    public let kind: String
    public let source: String?

    public init(kind: String, source: String? = nil) {
        self.kind = kind
        self.source = source
    }
}

public struct YouTubeTVThumbnail: Decodable, Hashable, Sendable {
    public struct Sprite: Decodable, Hashable, Sendable {
        public let x, y, width, height: Int
    }

    public let url: URL
    public let width, height: Int?
    /// When present, display this crop of the sheet rather than the whole image.
    public let sprite: Sprite?
}

public struct YouTubeTVStoryboard: Decodable, Hashable, Sendable {
    public let level, count, width, height, columns, rows: Int
    /// The core uses zero for a sheet timeline without a known video duration.
    public let durationSeconds: Double
    public let intervalSeconds: Double
    public let sheets: [URL]
}

public struct YouTubeTVVideoMetadata: Identifiable, Decodable, Hashable, Sendable {
    public struct Availability: Decodable, Hashable, Sendable {
        public let status: String
        public let reason: String?
        public let messages: [String]
    }

    public struct Format: Decodable, Hashable, Sendable {
        public let itag, content, mimeType: String
        public let codecs: String?
        public let width, height, bitrate: Int?
        public let fps, approxDurationMs: Double?
    }

    public struct Chapter: Decodable, Hashable, Sendable {
        public let title: String
        public let startSeconds: Double
        /// Equals startSeconds for a final chapter with no known end.
        public let endSeconds: Double
        public let thumbnails: [YouTubeTVThumbnail]
    }

    public let id: String
    public let title, description, channelTitle: String?
    private let channelId: String?
    public var channelID: String? { channelId }
    public let durationSeconds: Double?
    /// Preserve date-only values. `publishedAt` is present only for a timestamp.
    public let publishedDate: String?
    public let publishedAt, scheduledStart: Date?
    public let contentKind: YouTubeTVContentKind
    public let isPrivate, isLive, isLiveContent, isUpcoming, authenticated: Bool
    public let availability: Availability
    public let thumbnails: [YouTubeTVThumbnail]
    public let formats: [Format]
    public let chapters: [Chapter]
    public let storyboard: YouTubeTVStoryboard?
    /// Supplied by the playback parser, not the separate video lookup.
    public let openingThumbnail: YouTubeTVThumbnail?
    public let sources: [String]
}

public struct YouTubeTVChannelMetadata: Identifiable, Decodable, Hashable, Sendable {
    public let id: String
    public let title, description, handle, subscriberLabel: String?
    public let banner: YouTubeTVThumbnail?
    /// Channel avatars at the sizes YouTube supplied.
    public let thumbnails: [YouTubeTVThumbnail]
    public let url: URL
    public let sources: [String]
}

/// A page from the channel's public Videos tab, in YouTube's order.
public struct YouTubeTVUploadsPage: Decodable, Hashable, Sendable {
    private let channelId: String
    public var channelID: String { channelId }
    public let cards: [YouTubeTVCard]
    /// Pass to `uploads(id:continuation:)`, not `loadMore(_:)`. Nil on the last page.
    public let continuation: String?

    public init(channelID: String, cards: [YouTubeTVCard], continuation: String? = nil) {
        self.channelId = channelID
        self.cards = cards
        self.continuation = continuation
    }
}

/// A gate on the listing, separate from the video's type and the viewer's rights.
public enum YouTubeTVCardAccess: String, Decodable, Hashable, Sendable {
    case offer
    case membersOnly = "members_only"
}

public struct YouTubeTVCard: Identifiable, Decodable, Hashable, Sendable {
    public struct Shelf: Decodable, Hashable, Sendable {
        public let title, kind: String?
    }

    public let id: String
    public let title, channelTitle: String?
    private let channelId: String?
    public var channelID: String? { channelId }
    private let showPlaylistId: String?
    /// The show's playlist, on a card that stands for a show and plays one of its episodes.
    public var showPlaylistID: String? { showPlaylistId }
    public let durationSeconds: Double?
    public let thumbnails: [YouTubeTVThumbnail]
    public let ownerAvatar: YouTubeTVThumbnail?
    public let viewCountLabel, publishedLabel: String?
    public let resumePercent: Int?
    public let contentKind: YouTubeTVContentKind
    public let contentType: String?
    public let isPlayable: Bool?
    public let access: YouTubeTVCardAccess?
    public let badgeLabels: [String]
    public let shelf: Shelf?
}
