import Foundation

/// The client and account turn that received a Home page, including its continuations.
struct HomeViewer: Hashable, Sendable, CustomStringConvertible, CustomReflectable {
    let clientID: UUID
    let accountID: String
    let turn: Int

    var description: String { "HomeViewer(redacted)" }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// Opaque, in-memory authority for one card. A second occurrence can have a different menu.
struct RecommendationFeedback: Hashable, Sendable, CustomStringConvertible, CustomReflectable {
    enum Action: Hashable, Sendable {
        case direct(String)
        case panel(String)
    }

    let viewer: HomeViewer
    let action: Action

    var description: String { "RecommendationFeedback(redacted)" }
    var customMirror: Mirror { Mirror(self, children: [:]) }

    init?(tile: JSON, viewer: HomeViewer) {
        self.viewer = viewer
        let command = tile["onLongPressCommand"]
        if command.hasKey("showMenuCommand") {
            guard !command.hasKey("showEngagementPanelEndpoint") else { return nil }
            // Other feedback endpoints on the same tile can affect the whole channel.
            let matches = command["showMenuCommand"]["menu"]["menuRenderer"]["items"].array
                .map { $0["menuServiceItemRenderer"] }
                .filter { $0["text"].text == "Not interested" }
            guard matches.count == 1 else { return nil }
            let endpoint = matches[0]["serviceEndpoint"]["feedbackEndpoint"]
            guard endpoint["actions"].array.contains(where: {
                $0["openClientOverlayAction"]["type"].string == "CLIENT_OVERLAY_TYPE_DISMISSAL_FOLLOW_UP"
            }), let token = Self.opaque(endpoint["feedbackToken"]) else { return nil }
            action = .direct(token)
            return
        }
        let panel = command["showEngagementPanelEndpoint"]
        guard panel["identifier"]["tag"].string == "PAcontext_menu",
              let params = Self.opaque(panel["globalConfiguration"]["params"]) else { return nil }
        action = .panel(params)
    }

    private static func opaque(_ value: JSON) -> String? {
        guard let text = value.string, !text.isEmpty, !text.unicodeScalars.contains(where: {
            $0.properties.isWhitespace || $0.properties.generalCategory == .control
        }) else { return nil }
        return text
    }
}
