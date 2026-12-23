import Foundation

/// A multivariant playlist for one viewer-selected quality. The player identifies eligible
/// encodings by their media playlist URLs. Their audio and subtitle groups stay selectable.
enum HLSVariantPlaylist {
    private struct Group: Hashable {
        let type: Substring
        let id: Substring
    }

    static func filtered(_ text: String, baseURL: URL, variants: Set<URL>) throws -> String {
        guard !variants.isEmpty else { throw YouTubeTVError.streamsUnavailable }
        let selected = Set(variants.map(\.absoluteURL))
        var lines = text.split(whereSeparator: \.isNewline).makeIterator()
        guard lines.next() == "#EXTM3U" else { throw YouTubeTVError.invalidResponse }

        var header = ["#EXTM3U"]
        var media: [(group: Group, line: String)] = []
        var groups = Set<Group>()
        var streams: [String] = []
        var seen = Set<String>()
        while let line = lines.next() {
            switch line.prefix(while: { $0 != ":" }) {
            case "#EXT-X-STREAM-INF":
                let fields = try attributes(line)
                guard let uri = lines.next(), !uri.hasPrefix("#"),
                      let bandwidth = fields["BANDWIDTH"], UInt64(bandwidth) != nil else {
                    throw YouTubeTVError.invalidResponse
                }
                let url = try resolve(uri, against: baseURL)
                guard selected.contains(url) else { continue }
                for type: Substring in ["AUDIO", "SUBTITLES", "CLOSED-CAPTIONS", "VIDEO"] {
                    if let id = fields[type], !(type == "CLOSED-CAPTIONS" && id == "NONE") {
                        groups.insert(Group(type: type, id: id))
                    }
                }
                // The same video URI may appear with different audio groups.
                let stream = "\(line)\n\(url.absoluteString)"
                if seen.insert(stream).inserted { streams.append(stream) }
            case "#EXT-X-MEDIA":
                let fields = try attributes(line)
                guard let type = fields["TYPE"], let id = fields["GROUP-ID"],
                      type != "SUBTITLES" || fields["URI"] != nil else {
                    throw YouTubeTVError.invalidResponse
                }
                let entry = try resolvedTag(line, uri: fields["URI"], baseURL: baseURL)
                if type == "VIDEO", let url = entry.url, !selected.contains(url) { continue }
                media.append((Group(type: type, id: id), entry.text))
            case "#EXT-X-SESSION-DATA", "#EXT-X-SESSION-KEY":
                header.append(try resolvedTag(line, uri: attributes(line)["URI"], baseURL: baseURL).text)
            case "#EXT-X-VERSION", "#EXT-X-INDEPENDENT-SEGMENTS", "#EXT-X-START", "#EXT-X-DEFINE":
                header.append(String(line))
            default:
                // Ignore comments, trick-play playlists and steering to other variants.
                guard line.hasPrefix("#"), line != "#EXTM3U", !line.hasPrefix("#EXTINF:") else {
                    throw YouTubeTVError.invalidResponse
                }
            }
        }
        guard !streams.isEmpty else { throw YouTubeTVError.streamsUnavailable }
        guard groups.isSubset(of: media.map(\.group)) else { throw YouTubeTVError.invalidResponse }
        let tracks = media.filter { groups.contains($0.group) }.map(\.line)
        return (header + tracks + streams).joined(separator: "\n") + "\n"
    }

    /// Retain the original slices so replacing a URI never rewrites CODECS, quoted commas,
    /// or a display name containing text that looks like an attribute.
    private static func attributes(_ line: Substring) throws -> [Substring: Substring] {
        guard let colon = line.firstIndex(of: ":"), !line.hasSuffix(",") else { throw YouTubeTVError.invalidResponse }
        var rest = line[line.index(after: colon)...]
        var fields: [Substring: Substring] = [:]
        while !rest.isEmpty {
            guard let match = rest.prefixMatch(of: /([A-Z0-9-]+)=("[^"]*"|[^",]+)(,|$)/),
                  fields.updateValue(match.2, forKey: match.1) == nil else {
                throw YouTubeTVError.invalidResponse
            }
            rest = rest[match.range.upperBound...]
        }
        return fields
    }

    private static func resolvedTag(_ line: Substring, uri: Substring?, baseURL: URL) throws -> (text: String, url: URL?) {
        guard let uri else { return (String(line), nil) } // In-band audio and closed captions.
        guard uri.hasPrefix("\""), uri.hasSuffix("\"") else { throw YouTubeTVError.invalidResponse }
        let value = uri.dropFirst().dropLast()
        let url = try resolve(value, against: baseURL)
        return ("\(line[..<value.startIndex])\(url.absoluteString)\(line[value.endIndex...])", url)
    }

    private static func resolve(_ uri: Substring, against baseURL: URL) throws -> URL {
        guard !uri.isEmpty, !uri.contains("{$"),
              let url = URL(string: String(uri), relativeTo: baseURL)?.absoluteURL,
              url.user == nil, url.password == nil, url.host?.isEmpty == false else {
            throw YouTubeTVError.invalidResponse
        }
        switch (baseURL.scheme, url.scheme) {
        case ("http", "http"), ("http", "https"), ("https", "https"): return url
        case ("yttv-hls", "yttv-hls") where url.host == "local" && url.port == nil: return url
        default: throw YouTubeTVError.invalidResponse
        }
    }
}
