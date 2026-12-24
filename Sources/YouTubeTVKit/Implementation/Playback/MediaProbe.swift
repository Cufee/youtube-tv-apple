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
    private static let sabrRetryTimeoutMs = 1_500

    /// A system DNS lookup or TCP connect can outlast Core's request deadline. Stop
    /// waiting for the retry even if the blocking call cannot observe cancellation.
    private static func retryProbe(
        _ request: Data, call: @escaping @Sendable (Data) async throws -> Data
    ) async throws -> Data {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(sabrRetryTimeoutMs))
        let (answers, reply) = AsyncStream<Result<Data, Error>>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let worker = Task {
            do {
                try Task.checkCancellation()
                let data = try await call(request)
                reply.yield(.success(data))
            } catch { reply.yield(.failure(error)) }
        }
        let timer = Task {
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            reply.finish()
        }
        defer {
            reply.finish()
            timer.cancel()
            worker.cancel()
        }
        var iterator = answers.makeAsyncIterator()
        let answer = await iterator.next()
        try Task.checkCancellation()
        guard let answer else { throw YouTubeTVError.network("SABR retry timed out.") }
        return try answer.get()
    }

    static func probe(_ playback: YouTubeTVPlayback) async throws -> MediaProbeResult {
        var report = YouTubeTVPlaybackFailure()
        return try await probe(playback, n: nil, report: &report, call: player)
    }

    static func probe(
        _ playback: YouTubeTVPlayback, n: [String: String]?,
        startup: (video: URL, audio: URL)? = nil,
        startingAt seconds: TimeInterval = 0,
        retryingSABR: Bool = false,
        report: inout YouTubeTVPlaybackFailure,
        call: @escaping @Sendable (Data) async throws -> Data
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
            "timeout_ms": retryingSABR ? sabrRetryTimeoutMs : 25_000,
        ]
        fields["n"] = n
        if n != nil, let startup, playback.startupVideoID(for: startup) != nil {
            fields["sabr_startup"] = [
                "video_url": startup.video.absoluteString,
                "audio_url": startup.audio.absoluteString,
            ]
        } else if n != nil, let duration = playback.durationSeconds, duration.isFinite,
                  seconds.isFinite, seconds > 0.5, seconds < duration - 0.5,
                  let milliseconds = Int(exactly: (seconds * 1_000).rounded(.down)) {
            fields["sabr_start_ms"] = milliseconds
        }
        let request = try JSON.parserRequest("probe", json: nil, fields: fields)
        let data = try await retryingSABR ? retryProbe(request, call: call) : call(request)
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
