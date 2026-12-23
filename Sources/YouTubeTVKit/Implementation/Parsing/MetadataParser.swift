import Foundation

public extension YouTubeTVMetadataClient {
    func videoMetadata(id: String) async throws -> YouTubeTVVideoMetadata {
        try await videoMetadata(id: id, parts: [])
    }

    /// The first page of a channel's public Videos tab, newest first.
    func uploads(id: String) async throws -> YouTubeTVUploadsPage {
        try await uploads(id: id, continuation: nil)
    }

    // Older third-party clients can still conform without implementing the new network calls.
    func uploads(id: String, continuation: String?) async throws -> YouTubeTVUploadsPage {
        throw YouTubeTVError.requestFailed(statusCode: nil, message: "This client does not implement channel uploads.")
    }

    func videoMetadata(id: String, parts: [YouTubeTVVideoPart]) async throws -> YouTubeTVVideoMetadata {
        throw YouTubeTVError.requestFailed(statusCode: nil, message: "This client does not implement video metadata.")
    }

    func channelMetadata(id: String) async throws -> YouTubeTVChannelMetadata {
        throw YouTubeTVError.requestFailed(statusCode: nil, message: "This client does not implement channel metadata.")
    }

    /// Read a player response and optional watch page without making a request.
    func parseVideo(
        json: Data, html: String? = nil, videoID: String? = nil, parts: [YouTubeTVVideoPart] = []
    ) async throws -> YouTubeTVVideoMetadata {
        var fields: [String: Any] = ["parts": parts.map(\.rawValue)]
        fields["video_id"] = videoID
        fields["html"] = html
        let request = try JSON.parserRequest("parse_video", json: JSON(data: json), fields: fields)
        return try await RustCore.parse(request)
    }

    /// Read a browse response or channel page without making a request.
    func parseChannel(
        channelID: String, json: Data? = nil, html: String? = nil
    ) async throws -> YouTubeTVChannelMetadata {
        var fields: [String: Any] = ["channel_id": channelID]
        fields["html"] = html
        let request = try JSON.parserRequest("parse_channel", json: json.map(JSON.init(data:)), fields: fields)
        return try await RustCore.parse(request)
    }

    /// Parse a raw browse, search or next response locally, without making a request.
    func parseCards(json: Data) async throws -> [YouTubeTVCard] {
        try await RustCore.parse(JSON.parserRequest("parse_cards", json: JSON(data: json)))
    }
}

extension JSON {
    static func parserRequest(_ operation: String, json: JSON?, fields: [String: Any] = [:]) throws -> Data {
        var request = fields
        request["type"] = operation
        if let json {
            guard json.hasObjectValue || json.isArray else { throw YouTubeTVError.invalidResponse }
            request["json"] = json.rawValue
        }
        return try JSONSerialization.data(withJSONObject: request)
    }

    func decodeMetadata<T: Decodable>() throws -> T {
        guard let rawValue, hasObjectValue || isArray else { throw YouTubeTVError.invalidResponse }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .secondsSince1970
        do {
            return try decoder.decode(T.self, from: JSONSerialization.data(withJSONObject: rawValue))
        } catch is DecodingError {
            throw YouTubeTVError.invalidResponse
        }
    }
}

extension RustCore {
    static func parse<T: Decodable>(_ request: Data) async throws -> T {
        try object(from: await control(request)).decodeMetadata()
    }

    static func playbackMetadata(_ request: Data) async throws -> YouTubeTVVideoMetadata {
        let result = try object(from: await player(request))
        guard var record = result.rawValue as? [String: Any] else { throw YouTubeTVError.invalidResponse }
        // The player and video records use different names for these two fields.
        record["id"] = record["video_id"]
        record["availability"] = record["playability"]
        return try JSON(record).decodeMetadata()
    }
}
