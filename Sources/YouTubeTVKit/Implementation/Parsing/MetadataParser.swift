import Foundation

public extension YouTubeTVClient {
    func videoMetadata(id: String) async throws -> YouTubeTVVideoMetadata {
        try await videoMetadata(id: id, parts: [])
    }

    // Older third-party clients can still conform without implementing the new network calls.
    func videoMetadata(id: String, parts: [YouTubeTVVideoPart]) async throws -> YouTubeTVVideoMetadata {
        throw YouTubeTVError.requestFailed(statusCode: nil, message: "This client does not implement video metadata.")
    }

    func channelMetadata(id: String) async throws -> YouTubeTVChannelMetadata {
        throw YouTubeTVError.requestFailed(statusCode: nil, message: "This client does not implement channel metadata.")
    }

    /// Parse a raw browse, search or next response locally, without making a request.
    func parseCards(json: Data) async throws -> [YouTubeTVCard] {
        try await RustCore.cards(JSON(data: json).parserRequest("parse_cards"))
    }
}

extension JSON {
    func parserRequest(_ operation: String, videoID: String? = nil) throws -> Data {
        guard let rawValue, hasObjectValue || isArray else { throw YouTubeTVError.invalidResponse }
        var request: [String: Any] = ["type": operation, "json": rawValue]
        request["video_id"] = videoID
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
    static func cards(_ request: Data) async throws -> [YouTubeTVCard] {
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
