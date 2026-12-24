import Foundation

struct MediaProbeResult: Decodable, Sendable {
    // Optional startup metadata is decoded separately. It cannot invalidate a served probe.
    private enum CodingKeys: CodingKey { case served, status, attempts }

    let served: Bool
    let status: Int?
    let attempts: Int
    var confirmedStartup: SABRStartup?
    var sabrSegment: Range<TimeInterval>?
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
        startup: SABRStartup? = nil,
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
        let startMs = playback.sabrStartMilliseconds(at: seconds)
        startup?.addFields(to: &fields, startMs: startMs)
        let request = try JSON.parserRequest("probe", json: nil, fields: fields)
        let data = try await retryingSABR ? retryProbe(request, call: call) : call(request)
        do {
            let response = try object(from: data) { code, status in
                report.coreCode = code
                report.httpStatus = status
            }
            var result: MediaProbeResult = try response.decodeMetadata()
            if let startup, result.served {
                if case .files(_, let itag) = startup,
                   response["kind"].string != "sabr" || response["itag"].string != itag { return result }
                result.confirmedStartup = startup
                result.sabrSegment = startup.segment(in: response, requestedMs: startMs, duration: playback.durationSeconds)
            }
            return result
        } catch where n != nil && report.coreCode == .authRequired {
            throw YouTubeTVError.notSignedIn
        }
    }
}

extension YouTubeTVPlayback {
    func sabrStartMilliseconds(at seconds: TimeInterval) -> Int? {
        guard let durationSeconds, durationSeconds.isFinite,
              seconds.isFinite, seconds > 0.5, seconds < durationSeconds - 0.5 else { return nil }
        return Int(exactly: (seconds * 1_000).rounded(.down))
    }

    func sabrStartup(for files: (video: URL, audio: URL)?) -> SABRStartup {
        guard let files, files.video != files.audio,
              formats.contains(where: { $0.content == .audioOnly && $0.url == files.audio }),
              let video = formats.first(where: { $0.content == .videoOnly && $0.url == files.video }) else { return .hls }
        return .files(files, itag: video.id)
    }
}

/// A cached delivery can query the original probe's confirmed selection without probing again.
enum SABRStartup: Sendable {
    case hls
    case files((video: URL, audio: URL), itag: String)

    func addFields(to fields: inout [String: Any], startMs: Int?) {
        switch self {
        case .hls:
            fields["sabr_start_ms"] = startMs
        case .files(let files, _):
            fields["sabr_startup"] = [
                "video_url": files.video.absoluteString,
                "audio_url": files.audio.absoluteString,
            ]
            fields["sabr_file_start_ms"] = startMs
        }
    }

    func segment(in response: JSON, requestedMs: Int?, duration: TimeInterval?) -> Range<TimeInterval>? {
        struct Segment: Decodable {
            let startMs: Int
            let endMs: Int
        }
        guard let requestedMs, requestedMs > 0, let duration, duration.isFinite else { return nil }
        let raw: JSON
        switch self {
        case .hls:
            raw = response["sabr_video_segment"]
        case .files(_, let itag):
            raw = response["sabr_file_segment"]
            guard UInt(itag) != nil, raw["itag"].string == itag else { return nil }
        }
        guard let segment: Segment = try? raw.decodeMetadata(),
              segment.startMs >= 0, segment.startMs <= requestedMs, requestedMs < segment.endMs else { return nil }
        let start = TimeInterval(segment.startMs) / 1_000
        let end = TimeInterval(segment.endMs) / 1_000
        // The player response reports duration in whole seconds.
        guard start < end, end <= duration + 1 else { return nil }
        return start..<end
    }

    func setSegment(_ segment: Range<TimeInterval>?, on playback: inout YouTubeTVPlayback) {
        switch self {
        case .hls: playback.sabrVideoSegment = segment
        case .files: playback.sabrFileSegment = segment
        }
    }
}
