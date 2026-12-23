import CryptoKit
import Foundation

/// One purgeable tvOS entry for the work done before a video is requested.
/// The caller must still obtain the current public script. Verify the bytes against
/// a separate, device-local Keychain record before handing any cached code to JS.
struct PreparedPlayerCache {
    let file: URL
    let readDigest: () -> Data?
    let writeDigest: (Data) -> Bool
    private static let limit = 8 * 1024 * 1024

    static var live: Self? {
        #if os(tvOS)
        guard let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
              let bundle = Bundle.main.bundleIdentifier else { return nil }
        let records = KeychainRecords(service: bundle + ".YouTubeTVKit.prepared-player")
        return Self(
            file: directory.appendingPathComponent("YouTubeTVKit.prepared-player"),
            readDigest: { records.read(account: "digest") },
            writeDigest: { records.set($0, account: "digest") }
        )
        #else
        return nil
        #endif
    }

    // Each input has a fixed-length digest. An update to any bundled resource,
    // the player source or the prepared bytes invalidates the entry.
    private func digest(source: String, resources: Data, code: Data) -> Data {
        var hash = SHA256()
        hash.update(data: Data("YouTubeTVKit.prepared-player.v1".utf8))
        for bytes in [Data(source.utf8), resources, code] {
            hash.update(data: Data(SHA256.hash(data: bytes)))
        }
        return Data(hash.finalize())
    }

    func load(source: String, resources: Data) -> String? {
        guard let file = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: Self.limit + 1), !data.isEmpty, data.count <= Self.limit,
              let expected = readDigest(), expected == digest(source: source, resources: resources, code: data)
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func save(_ code: String, source: String, resources: Data) {
        guard !code.isEmpty, code.utf8.count <= Self.limit else { return }
        let data = Data(code.utf8)
        do {
            try data.write(to: file, options: .atomic)
            if !writeDigest(digest(source: source, resources: resources, code: data)) {
                try? FileManager.default.removeItem(at: file)
            }
        } catch {
            // A full or unavailable cache must never hold up playback.
        }
    }
}
