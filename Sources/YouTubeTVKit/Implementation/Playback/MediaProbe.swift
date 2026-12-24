import Foundation

struct MediaProbeResult: Decodable, Sendable {
    let served: Bool
    let status: Int?
    let attempts: Int
    var kind: String? = nil
    var itag: String? = nil
}

extension URL {
    var isUsableMediaURL: Bool {
        if isFileURL { return FileManager.default.fileExists(atPath: path) }
        return ["https", "http"].contains(scheme?.lowercased()) && host?.isEmpty == false
    }
}

extension RustCore {
    static func probe(_ playback: YouTubeTVPlayback) async throws -> MediaProbeResult {
        var report = YouTubeTVPlaybackFailure()
        return try await probe(playback, n: nil, report: &report, call: player)
    }

    static func probe(
        _ playback: YouTubeTVPlayback, n: [String: String]?,
        startup: (video: URL, audio: URL)? = nil,
        retryingSABR: Bool = false,
        report: inout YouTubeTVPlaybackFailure,
        call: @Sendable (Data) async throws -> Data
    ) async throws -> MediaProbeResult {
        var input: [String: Any] = [
            "video_id": playback.videoID,
            "is_live": playback.isLive,
            "request_headers": playback.requestHeaders,
        ]
        let formats: [YouTubeTVStreamFormat]
        let localCandidate: URL?
        if playback.playableAsset != nil {
            // The local manifest belongs to AVFoundation. Give Core only the renditions it serves.
            let (video, audio) = try HLSPlaylistGenerator.renditions(for: playback)
            formats = video + audio
            localCandidate = video.first?.url
            input["duration_seconds"] = playback.durationSeconds
        } else {
            formats = playback.formats.filter { $0.content == .progressive }
            localCandidate = playback.hlsManifest?.url ?? formats.last?.url
            input["hls_manifest_url"] = playback.hlsManifest?.url.absoluteString
        }
        if let url = localCandidate, url.isFileURL {
            return MediaProbeResult(served: FileManager.default.fileExists(atPath: url.path), status: nil, attempts: 0)
        }
        input["formats"] = formats.map { format -> [String: Any] in
            var stream: [String: Any] = [
                "itag": format.id, "url": format.url.absoluteString, "mime_type": format.mimeType ?? "",
            ]
            switch format.content {
            case .progressive: stream["content"] = "progressive"
            case .videoOnly: stream["content"] = "video_only"
            case .audioOnly: stream["content"] = "audio_only"
            }
            stream["codecs"] = format.codecs
            stream["init_range"] = format.initRange
            stream["index_range"] = format.indexRange
            stream["content_length"] = format.contentLength
            return stream
        }
        var fields: [String: Any] = [
            "playback": input,
            "options": ["codecs": formats.compactMap(\.codecs), "preferred_languages": Locale.preferredLanguages],
            "retry_ms": retryingSABR ? 0 : 20_000,
            // Cap the extra attempt across all redirects, including a stalled reconnect.
            "timeout_ms": retryingSABR ? 1_500 : 25_000,
        ]
        fields["n"] = n
        if n != nil, let startup, playback.startupVideoID(for: startup) != nil {
            fields["sabr_startup"] = [
                "video_url": startup.video.absoluteString,
                "audio_url": startup.audio.absoluteString,
            ]
        }
        let request = try JSON.parserRequest("probe", json: nil, fields: fields)
        let data = try await call(request)
        do {
            return try object(from: data) { code, status in
                report.coreCode = code
                report.httpStatus = status
            }.decodeMetadata()
        } catch where n != nil && report.coreCode == .authRequired {
            throw YouTubeTVError.notSignedIn
        }
    }
}

extension YouTubeTVPlayback {
    func startupVideoID(for files: (video: URL, audio: URL)) -> String? {
        guard files.video != files.audio,
              formats.contains(where: { $0.content == .audioOnly && $0.url == files.audio }) else { return nil }
        return formats.first { $0.content == .videoOnly && $0.url == files.video }?.id
    }
}
