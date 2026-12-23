import CryptoKit
import Foundation
import JavaScriptCore

/// Solves YouTube's n-parameter and encrypted-signature challenges with the solver yt-dlp and
/// SmartTube use, run in JavaScriptCore.
enum NSigSolver {
    enum ChallengeKind {
        case n
        case signature

        var requestType: String { self == .n ? "n" : "sig" }
        var displayName: String { self == .n ? "n-parameter" : "signature" }
    }

    static func solve(
        _ challenges: [String],
        playerScript: String,
        kind: ChallengeKind = .n
    ) async throws -> [String: String] {
        guard !challenges.isEmpty else { return [:] }
        return try await run(challenges, playerScript: playerScript, kind: kind)
    }

    /// Build the extractor before the first account video is requested. No media
    /// challenge, account information or playback request is needed to do this.
    static func prepare(_ playerScript: String) async {
        await withCheckedContinuation { continuation in
            queue.async {
                try? runtime.prepare(playerScript, cache: .live)
                continuation.resume()
            }
        }
    }

    private static func run(
        _ challenges: [String], playerScript: String, kind: ChallengeKind
    ) async throws -> [String: String] {
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try runtime.solve(challenges, playerScript: playerScript, kind: kind))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static let queue = DispatchQueue(label: "YouTubeTVKit.nsig-solver", qos: .userInitiated)
    private static let runtime = NSigRuntime()
}

private final class NSigRuntime: @unchecked Sendable {
    private var context: JSContext?
    private var resources = Data()
    private var preprocessed: (script: String, code: String)?
    private var failure: String?

    /// Only the empty, public preparation may read or populate the persistent cache.
    /// Exercise restored code with that same empty input before using it for a video.
    func prepare(_ script: String, cache: PreparedPlayerCache?) throws {
        guard preprocessed?.script != script else { return }
        _ = try makeContext()
        if let restored = cache?.load(source: script, resources: resources) {
            preprocessed = (script, restored)
            do {
                _ = try solve([], playerScript: script, kind: .n)
                return
            } catch {
                preprocessed = nil
            }
        }
        _ = try solve([], playerScript: script, kind: .n)
        if let prepared = preprocessed, prepared.script == script {
            cache?.save(prepared.code, source: script, resources: resources)
        }
    }

    func solve(
        _ challenges: [String],
        playerScript: String,
        kind: NSigSolver.ChallengeKind
    ) throws -> [String: String] {
        let context = try makeContext()
        context.setObject(playerScript, forKeyedSubscript: "ytPlayerSource" as NSString)
        let challengesData = try JSONSerialization.data(withJSONObject: challenges)
        let challengesText = String(decoding: challengesData, as: UTF8.self)
        let input: String
        if let cached = preprocessed, cached.script == playerScript {
            context.setObject(cached.code, forKeyedSubscript: "ytPreprocessedPlayer" as NSString)
            input = "jsc({type:'preprocessed', preprocessed_player: ytPreprocessedPlayer, "
                + "requests: [{type:'\(kind.requestType)', challenges: \(challengesText)}]})"
        } else {
            input = "jsc({type:'player', player: ytPlayerSource, "
                + "requests: [{type:'\(kind.requestType)', challenges: \(challengesText)}], output_preprocessed: true})"
        }

        failure = nil
        let result = context.evaluateScript(input)
        if let failure {
            throw YouTubeTVError.playbackSolverFailed("The \(kind.displayName) solver failed: \(failure)")
        }
        guard let result, result.isObject, let object = result.toDictionary() else {
            throw YouTubeTVError.invalidResponse
        }
        if object["type"] as? String == "error" {
            throw solverFailure(object["error"] as? String, kind: kind)
        }
        guard let responses = object["responses"] as? [[String: Any]],
              let first = responses.first else {
            throw YouTubeTVError.invalidResponse
        }
        if first["type"] as? String == "error" {
            throw solverFailure(first["error"] as? String, kind: kind)
        }
        guard let data = first["data"] as? [String: String] else {
            throw YouTubeTVError.invalidResponse
        }
        if let code = object["preprocessed_player"] as? String, !code.isEmpty {
            preprocessed = (playerScript, code)
        }
        return data
    }

    private func solverFailure(_ message: String?, kind: NSigSolver.ChallengeKind) -> YouTubeTVError {
        .playbackSolverFailed("The \(kind.displayName) solver failed. \(message ?? "YouTube's player script changed.")")
    }

    private func makeContext() throws -> JSContext {
        if let context { return context }
        guard let context = JSContext() else {
            throw YouTubeTVError.playbackSolverFailed("JavaScript could not be started.")
        }
        context.exceptionHandler = { [weak self] _, exception in
            self?.failure = exception?.toString()
        }
        var fingerprints = Data()
        for name in ["polyfill", "meriyah-6.1.4.min", "astring-1.9.0.min", "yt.solver.core"] {
            guard let url = Bundle.module.url(forResource: name, withExtension: "js", subdirectory: "NSig"),
                  let source = try? String(contentsOf: url, encoding: .utf8) else {
                throw YouTubeTVError.playbackSolverFailed("The n-parameter solver is missing.")
            }
            fingerprints.append(contentsOf: SHA256.hash(data: Data(source.utf8)))
            failure = nil
            context.evaluateScript(source)
            if let failure {
                throw YouTubeTVError.playbackSolverFailed("The n-parameter solver failed: \(failure)")
            }
        }
        resources = fingerprints
        self.context = context
        return context
    }
}
