import Foundation

/// A terminal playback failure, without any free-form server or account data.
/// A missing value means that the corresponding observation was unavailable.
public struct YouTubeTVPlaybackFailure: Sendable, Equatable {
    public enum Stage: String, Sendable {
        case player, resolution, mediaProbe
    }

    public enum Category: String, Sendable {
        case signInRequired, challenge, refusal, noStreams, cipherOnly, solver, mediaRejected
        case transport, http, invalidResponse, other
    }

    public enum Playability: String, Sendable {
        case ok = "OK"
        case loginRequired = "LOGIN_REQUIRED"
        case unplayable = "UNPLAYABLE"
        case offline = "LIVE_STREAM_OFFLINE"
        case ageCheckRequired = "AGE_CHECK_REQUIRED"
        case contentCheckRequired = "CONTENT_CHECK_REQUIRED"
        case error = "ERROR"
        case other
    }

    public enum CoreCode: String, Sendable {
        case network
        case invalidResponse = "invalid_response"
        case requestFailed = "request_failed"
        case invalidInput = "invalid_input"
        case authRequired = "auth_required"
        case other
    }

    public internal(set) var stage: Stage = .resolution
    public internal(set) var category: Category = .other
    public internal(set) var playability: Playability?
    public internal(set) var coreCode: CoreCode?
    public internal(set) var httpStatus: Int?
    /// The selected answer after any fallback, not the sign-in state of the app.
    public internal(set) var authenticated: Bool?
    /// Whether the raw answer included a manifest, excluding locally generated HLS.
    public internal(set) var hasHLS: Bool?
    public internal(set) var formatCount: Int?
    public internal(set) var directCount: Int?
    public internal(set) var cipherOnlyCount: Int?
    /// Formats with usable addresses after Swift resolution, before the media probe.
    public internal(set) var resolvedCount: Int?
}

public extension YouTubeTVClient {
    // Other client implementations can report the category even without player observations.
    func playback(
        videoID: String, onFailure: @Sendable (YouTubeTVPlaybackFailure) -> Void
    ) async throws -> YouTubeTVPlayback {
        do {
            return try await playback(videoID: videoID)
        } catch {
            if !Task.isCancelled, !(error is CancellationError) {
                onFailure(YouTubeTVPlaybackFailure().classifying(error))
            }
            throw error
        }
    }
}
