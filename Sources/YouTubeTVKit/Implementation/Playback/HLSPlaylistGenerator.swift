import Foundation
import VideoToolbox

/// Builds an HLS master playlist from the separate video and audio streams YouTube gives the TV
/// client, so a player that plays one address can still play the full range of qualities.
enum HLSPlaylistGenerator {
    struct Playlist {
        let url: URL
        let maxHeight: Int
        let maxFPS: Double
        let audio: [YouTubeTVHLSManifest.AudioRendition]
        /// Relative media playlist names and their contents, for the host's HLS resource loader.
        let media: [String: String]
        /// The exact stream each media playlist and its segment route resolves to.
        let formats: [String: YouTubeTVStreamFormat]
    }

    static func renditions(
        for playback: YouTubeTVPlayback
    ) throws -> (video: [YouTubeTVStreamFormat], audio: [YouTubeTVStreamFormat]) {
        guard !playback.isLive else { throw YouTubeTVError.streamsUnavailable }
        let videoFormats = playback.formats.filter { format in
            format.content == .videoOnly
                && (format.mimeType ?? "").hasPrefix("video/mp4")
                && Self.isPlayable(format)
                && mediaRanges(format) != nil
                && format.url.isUsableMediaURL
        }.sorted { lhs, rhs in
            (lhs.height ?? 0, lhs.fps ?? 0) < (rhs.height ?? 0, rhs.fps ?? 0)
        }
        // One entry per distinct audio track, not just the highest-bitrate track. Language and
        // originality are what lets AVPlayer follow the viewer and lets the host offer a switch.
        let audioFormats = playback.formats.filter { format in
            format.content == .audioOnly
                && (format.mimeType ?? "").hasPrefix("audio/mp4")
                && Self.isPlayableAudio(format)
                && mediaRanges(format) != nil
                && format.url.isUsableMediaURL
        }
        guard !videoFormats.isEmpty, !audioFormats.isEmpty else {
            throw YouTubeTVError.streamsUnavailable
        }
        return (videoFormats, audioFormats)
    }

    static func master(
        for playback: YouTubeTVPlayback,
        preferredLanguages: [String] = Locale.preferredLanguages
    ) throws -> Playlist {
        guard let duration = playback.durationSeconds, duration.isFinite, duration > 0 else {
            throw YouTubeTVError.streamsUnavailable
        }
        let (videoFormats, audioFormats) = try renditions(for: playback)
        let languagePreferences = preferredLanguages.map { $0.lowercased() }
        func languageRank(_ format: YouTubeTVStreamFormat) -> Int {
            guard let language = format.audioTrack?.languageCode?.lowercased() else { return languagePreferences.count + 1 }
            return languagePreferences.firstIndex(where: { $0 == language || $0.hasPrefix(language + "-") || language.hasPrefix($0 + "-") })
                ?? languagePreferences.count
        }
        let defaultAudioIndex = audioFormats.indices.min { lhs, rhs in
            let left = audioFormats[lhs]
            let right = audioFormats[rhs]
            return (languageRank(left), left.audioTrack?.isOriginal == true ? 0 : 1, left.isAlteredMix ? 1 : 0, -(left.bitrate ?? 0))
                < (languageRank(right), right.audioTrack?.isOriginal == true ? 0 : 1, right.isAlteredMix ? 1 : 0, -(right.bitrate ?? 0))
        } ?? 0
        let defaultAudio = audioFormats[defaultAudioIndex]

        var media: [String: String] = [:]
        var formats: [String: YouTubeTVStreamFormat] = [:]
        var master = "#EXTM3U\n#EXT-X-VERSION:7\n"
        let baseTitles = audioFormats.map { audio in
            let language = audio.audioTrack?.languageCode ?? "und"
            return (audio.audioTrack?.displayName ?? language).replacingOccurrences(of: "\"", with: "'")
        }
        let titleCounts = Dictionary(baseTitles.map { ($0, 1) }, uniquingKeysWith: +)
        var reservedTitles = Set(baseTitles)
        var titleOccurrences: [String: Int] = [:]
        var renditions: [YouTubeTVHLSManifest.AudioRendition] = []
        for (index, audio) in audioFormats.enumerated() {
            // Itags identify encodings, not language tracks. The position distinguishes repeated
            // languages as well as different languages that share an itag.
            let name = "audio-\(audio.id)-\(index).m3u8"
            media[name] = try mediaPlaylistText(for: audio, duration: duration)
            formats[name] = audio
            let language = audio.audioTrack?.languageCode ?? "und"
            let baseTitle = baseTitles[index]
            var title = baseTitle
            if (titleCounts[baseTitle] ?? 0) > 1 {
                var occurrence = titleOccurrences[baseTitle] ?? 1
                // Reserve upstream names as well as generated ones: an upstream "English (1)"
                // must not collide with the suffix assigned to a duplicate "English".
                repeat {
                    title = "\(baseTitle) (\(occurrence))"
                    occurrence += 1
                } while reservedTitles.contains(title)
                titleOccurrences[baseTitle] = occurrence
            }
            reservedTitles.insert(title)
            renditions.append(.init(name: title, languageCode: audio.audioTrack?.languageCode, loudness: audio.loudness))
            // RFC 8216 requires unique rendition names within a group. Duplicate renditions do
            // not compete for automatic selection.
            let isDefault = index == defaultAudioIndex ? "YES" : "NO"
            let autoSelect = titleCounts[baseTitle] == 1 || index == defaultAudioIndex ? "YES" : "NO"
            master += "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"audio\",NAME=\"\(title)\",LANGUAGE=\"\(language)\",DEFAULT=\(isDefault),AUTOSELECT=\(autoSelect),URI=\"\(name)\"\n"
        }
        renditions.insert(renditions.remove(at: defaultAudioIndex), at: 0)
        for video in videoFormats {
            let name = "video-\(video.id).m3u8"
            media[name] = try mediaPlaylistText(for: video, duration: duration)
            formats[name] = video
            let codecs = [video.codecs, defaultAudio.codecs].compactMap { $0 }.joined(separator: ",")
            let bandwidth = max(1, (video.bitrate ?? 0) + (defaultAudio.bitrate ?? 0))
            master += "\n#EXT-X-STREAM-INF:BANDWIDTH=\(bandwidth),"
            master += "RESOLUTION=\(video.width ?? 0)x\(video.height ?? 0),"
            master += "CODECS=\"\(codecs)\",AUDIO=\"audio\"\n\(name)"
        }
        let best = videoFormats.last
        return Playlist(url: URL(string: "yttv-hls://local/master.m3u8")!, maxHeight: best?.height ?? 0, maxFPS: best?.fps ?? 0, audio: renditions,
                        media: media.merging(["master.m3u8": master]) { _, new in new }, formats: formats)
    }

    /// AVPlayer's HLS engine can open AAC in MP4 on every supported Apple platform. Other audio
    /// codecs, including IAMF, cannot be advertised as interchangeable tracks in the same playlist.
    private static func isPlayableAudio(_ format: YouTubeTVStreamFormat) -> Bool {
        format.codecs?.hasPrefix("mp4a") == true
    }

    /// AVPlayer starts H.264 and HEVC at once; AV1 only where the device decodes it. VP9 is left
    /// out: YouTube serves it as WebM, which HLS byte ranges cannot describe.
    private static func isPlayable(_ format: YouTubeTVStreamFormat) -> Bool {
        guard let codecs = format.codecs else { return false }
        if codecs.hasPrefix("avc1") || codecs.hasPrefix("hvc1") || codecs.hasPrefix("hev1") {
            return true
        }
        if codecs.hasPrefix("av01") {
            return VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)
        }
        return false
    }

    /// One segment, the whole stream after its index, as HLS byte ranges of the same address.
    private static func mediaPlaylist(
        for format: YouTubeTVStreamFormat,
        in directory: URL,
        name: String,
        duration: Double
    ) throws -> URL {
        let playlist = try mediaPlaylistText(for: format, duration: duration)
        let url = directory.appendingPathComponent(name)
        try playlist.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private static func mediaRanges(_ format: YouTubeTVStreamFormat) -> (Int, Int, Int, Int)? {
        guard let initRange = format.initRange, let indexRange = format.indexRange,
              let length = format.contentLength, length > 0,
              let initial = try? MP4Index.byteRange(initRange), let index = try? MP4Index.byteRange(indexRange),
              index.start > initial.end, index.end < length - 1 else { return nil }
        let mediaStart = index.end + 1
        return (initial.start, initial.end - initial.start + 1, mediaStart, length - mediaStart)
    }

    static func mediaPlaylistText(
        for format: YouTubeTVStreamFormat,
        duration: Double,
        streamURL: URL? = nil
    ) throws -> String {
        guard let (initStart, initLength, mediaStart, mediaLength) = mediaRanges(format) else {
            throw YouTubeTVError.streamsUnavailable
        }
        let target = max(1, Int(duration.rounded(.up)))
        let seconds = String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), duration)
        let address = (streamURL ?? format.url).absoluteString
        let playlist = """
        #EXTM3U
        #EXT-X-VERSION:7
        #EXT-X-TARGETDURATION:\(target)
        #EXT-X-MEDIA-SEQUENCE:0
        #EXT-X-PLAYLIST-TYPE:VOD
        #EXT-X-MAP:URI="\(address)",BYTERANGE="\(initLength)@\(initStart)"
        #EXTINF:\(seconds),
        #EXT-X-BYTERANGE:\(mediaLength)@\(mediaStart)
        \(address)
        #EXT-X-ENDLIST
        """
        return playlist
    }
}
