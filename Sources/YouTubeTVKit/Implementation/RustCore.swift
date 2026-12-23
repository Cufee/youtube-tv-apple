import Foundation
import YouTubeTVCore

/// Calls the portable core through its player and control C APIs.
enum RustCore {
    static func player(_ body: Data) async throws -> Data {
        try await call(body, surface: .player)
    }

    static func control(_ body: Data) async throws -> Data {
        try await call(body, surface: .control)
    }

    private enum Surface {
        case player
        case control
    }

    private static func call(_ body: Data, surface: Surface) async throws -> Data {
        try await Task.detached(priority: .userInitiated) {
            try invoke(body, surface: surface)
        }.value
    }

    private static func invoke(_ body: Data, surface: Surface) throws -> Data {
        let text = String(decoding: body, as: UTF8.self)
        let answer: UnsafeMutablePointer<CChar>?
        switch surface {
        case .player:
            answer = yttv_player_call(text)
        case .control:
            answer = yttv_control_call(text)
        }
        guard let answer else { throw YouTubeTVError.invalidResponse }
        defer { yttv_string_free(answer) }
        return Data(String(cString: answer).utf8)
    }

    /// Parse just this renderer locally. Two occurrences of a video can carry different signals.
    struct CardSignals: Decodable {
        let contentKind: YouTubeTVContentKind
        let access: YouTubeTVCardAccess?
        let isPlayable: Bool?
    }

    static func cardSignals(renderer: String, node: JSON, videoID: String) throws -> CardSignals? {
        let body = try JSON.parserRequest("parse_cards", json: JSON([renderer: node.rawValue]))
        let card = try object(from: invoke(body, surface: .control))[0]
        guard card["id"].string == videoID else { return nil }
        return try card.decodeMetadata()
    }

    static func object(
        from data: Data, onError: (YouTubeTVPlaybackFailure.CoreCode?, Int?) -> Void = { _, _ in }
    ) throws -> JSON {
        let json = JSON(data: data)
        guard json["ok"].bool == true else {
            let code = json["error"]["code"].string
            let status = json["error"]["status"].int
            onError(code.map { YouTubeTVPlaybackFailure.CoreCode(rawValue: $0) ?? .other }, status)
            let message = json["error"]["message"].string ?? "The core refused the request."
            if code == "auth_required", status == nil {
                throw YouTubeTVError.notSignedIn
            }
            if code == "network" {
                throw YouTubeTVError.network(message)
            }
            if code == "invalid_response" {
                throw YouTubeTVError.invalidResponse
            }
            throw YouTubeTVError.requestFailed(statusCode: status, message: message)
        }
        return json["result"]
    }
}
