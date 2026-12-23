import Foundation

/// Carries the observations with the shared task's failure, never across unrelated resolutions.
struct ResolutionFailure: Error {
    let original: any Error
    let report: YouTubeTVPlaybackFailure
}

extension YouTubeTVPlaybackFailure {
    mutating func observe(_ answer: JSON) {
        stage = .resolution
        playability = answer["playabilityStatus"]["status"].string.map { Playability(rawValue: $0) ?? .other }
        authenticated = answer["authenticated"].bool
        let streams = answer["streamingData"]
        hasHLS = streams["hlsManifestUrl"].string?.isEmpty == false
        let formats = streams["formats"].array + streams["adaptiveFormats"].array
        formatCount = formats.count
        directCount = formats.filter { $0["url"].string?.isEmpty == false }.count
        cipherOnlyCount = formats.filter {
            $0["url"].string?.isEmpty != false && $0["signatureCipher"].string?.isEmpty == false
        }.count
    }

    func classifying(_ error: any Error) -> Self? {
        guard !(error is CancellationError), (error as? URLError)?.code != .cancelled else { return nil }
        var report = self
        switch error {
        case YouTubeTVError.playbackVerificationRequired:
            report.stage = .player
            report.category = .challenge
        case YouTubeTVError.playbackBlocked(.requiresSignIn):
            report.stage = .player
            report.category = .signInRequired
        case YouTubeTVError.notSignedIn, YouTubeTVError.sessionExpired:
            report.category = .signInRequired
        case YouTubeTVError.playbackBlocked:
            report.stage = .player
            report.category = .refusal
        case YouTubeTVError.network, is URLError:
            report.category = .transport
        case YouTubeTVError.requestFailed(let status, _):
            report.httpStatus = status
            if coreCode == .authRequired { report.category = .signInRequired }
            else if status != nil { report.category = .http }
        case YouTubeTVError.invalidResponse:
            report.category = .invalidResponse
        case YouTubeTVError.streamsUnavailable, YouTubeTVError.playbackSolverFailed:
            if stage == .mediaProbe {
                report.category = .mediaRejected
            } else if hasHLS == false, directCount == 0, (cipherOnlyCount ?? 0) > 0 {
                report.category = .cipherOnly
            } else if case YouTubeTVError.playbackSolverFailed = error {
                report.category = .solver
            } else {
                report.category = .noStreams
            }
        default:
            break
        }
        return report
    }
}
