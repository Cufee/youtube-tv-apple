import AVFoundation
import Foundation

/// Only the multivariant playlist is replaced. AVFoundation still requests media from its
/// original URLs, including live updates, byte ranges and alternate audio.
final class HLSVariantResourceLoader: NSObject, AVAssetResourceLoaderDelegate, Sendable {
    private let queue = DispatchQueue(label: "YouTubeTVKit.hls-variants")
    private let url: URL
    let master: String
    let baseURL: URL
    let generated: ServedHLSResourceLoader?
    let userAgent: String?

    init(master: String, baseURL: URL, generated: ServedHLSResourceLoader?, userAgent: String?) {
        let scheme = generated == nil ? "yttv-variants" : "yttv-hls"
        url = URL(string: "\(scheme)://local/\(UUID().uuidString)/master.m3u8")!
        self.master = master
        self.baseURL = baseURL
        self.generated = generated
        self.userAgent = userAgent
    }

    func makeAsset() -> AVURLAsset {
        let asset = AVURLAsset(url: url, options: userAgent.map { [AVURLAssetHTTPUserAgentKey: $0] })
        asset.resourceLoader.setDelegate(self, queue: queue)
        return asset
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest
    ) -> Bool {
        if request.request.url == url {
            request.finishPlaylist(master)
            return true
        }
        return generated?.resourceLoader(resourceLoader, shouldWaitForLoadingOfRequestedResource: request) ?? false
    }

    static func allows(_ url: URL, after previous: URL? = nil) -> Bool {
        guard url.user == nil, url.password == nil, url.host?.isEmpty == false else { return false }
        return url.scheme == "https" || (url.scheme == "http" && previous?.scheme != "https")
    }

    private final class Redirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            guard let from = response.url, let target = request.url, allows(target, after: from) else { return nil }
            return request
        }
    }

    static func readMaster(at url: URL, userAgent: String?) async throws -> (String, URL) {
        guard allows(url) else { throw YouTubeTVError.invalidResponse }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 4
        configuration.timeoutIntervalForResource = 8
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let (bytes, response) = try await session.bytes(for: request, delegate: Redirects())
        let limit = 2 * 1024 * 1024
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let base = http.url, allows(base, after: url),
              http.expectedContentLength <= limit else {
            throw YouTubeTVError.invalidResponse
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw YouTubeTVError.invalidResponse }
            data.append(byte)
        }
        guard let text = String(data: data, encoding: .utf8) else { throw YouTubeTVError.invalidResponse }
        return (text, base)
    }
}
