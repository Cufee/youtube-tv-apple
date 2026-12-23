import Foundation
import XCTest
@testable import YouTubeTVKit

final class PreparedPlayerCacheTests: XCTestCase {
    private let source = "public player"
    private let resources = Data("bundled resources".utf8)
    private let code = "prepared program"

    private func temporaryFile() -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        return file
    }

    func testRestoresOnlyForTheSameSourceAndBundledResources() throws {
        let file = temporaryFile()
        var digest: Data?
        let writer = PreparedPlayerCache(file: file, readDigest: { nil }, writeDigest: { digest = $0; return true })
        writer.save(code, source: source, resources: resources)
        XCTAssertEqual(digest?.count, 32)
        XCTAssertEqual(try Data(contentsOf: file), Data(code.utf8))

        let reader = PreparedPlayerCache(file: file, readDigest: { digest }, writeDigest: { _ in false })
        XCTAssertEqual(reader.load(source: source, resources: resources), code)
        XCTAssertNil(reader.load(source: source + " ", resources: resources))
        XCTAssertNil(reader.load(source: source, resources: resources + Data([1])))
        try FileManager.default.removeItem(at: file)
        XCTAssertNil(reader.load(source: source, resources: resources))
    }

    func testRejectsDifferentBytesAndMissingOrStaleKeychainRecord() throws {
        let file = temporaryFile()
        var digest: Data?
        let entry = PreparedPlayerCache(file: file, readDigest: { digest }, writeDigest: { digest = $0; return true })
        entry.save(code, source: source, resources: resources)
        let oldDigest = digest
        try Data("modified".utf8).write(to: file)
        XCTAssertNil(entry.load(source: source, resources: resources))
        entry.save("new", source: source, resources: resources)
        XCTAssertEqual(entry.load(source: source, resources: resources), "new")
        digest = oldDigest
        XCTAssertNil(entry.load(source: source, resources: resources))
        digest = nil
        XCTAssertNil(entry.load(source: source, resources: resources))
    }

    func testFailedWritesAndOversizedInputsDoNotCreateUsableEntries() throws {
        let file = temporaryFile()
        var writes = 0
        let entry = PreparedPlayerCache(file: file, readDigest: { nil }, writeDigest: { _ in writes += 1; return false })
        entry.save("", source: source, resources: resources)
        entry.save(String(repeating: "x", count: 8 * 1024 * 1024 + 1), source: source, resources: resources)
        XCTAssertEqual(writes, 0)
        entry.save(code, source: source, resources: resources)
        XCTAssertEqual(writes, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        try Data(repeating: 0, count: 8 * 1024 * 1024 + 1).write(to: file)
        let reader = PreparedPlayerCache(file: file, readDigest: {
            XCTFail("Size should be checked before querying the Keychain")
            return nil
        }, writeDigest: { _ in false })
        XCTAssertNil(reader.load(source: source, resources: resources))
    }
}
