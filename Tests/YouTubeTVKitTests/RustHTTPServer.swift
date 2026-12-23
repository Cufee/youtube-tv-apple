import Foundation
import YouTubeTVKit

/// A loopback HTTP server with a file of the requests Rust actually sent.
final class RustHTTPServer: @unchecked Sendable {
    private let process: Process
    private let directory: URL
    private let responseGate: Pipe?
    let port: UInt16

    init(
        answers: [Int], bodies: [[String: Any]]? = nil, gatedPlayback: Bool = false,
        holdResponse: Bool = false
    ) throws {
        responseGate = holdResponse ? Pipe() : nil
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let records = directory.appendingPathComponent("requests.jsonl")
        FileManager.default.createFile(atPath: records.path, contents: nil)
        let answer = [
            "playabilityStatus": ["status": "OK"],
            "videoDetails": ["videoId": "v1", "lengthSeconds": "600"],
            "streamingData": [
                "hlsManifestUrl": "https://manifest.example.invalid/live.m3u8?n=challenge",
                "formats": [[
                    "itag": 18, "url": "https://stream.example.invalid/360.mp4",
                    "mimeType": "video/mp4", "height": 360,
                ]],
            ],
            "playbackTracking": ["videostatsWatchtimeUrl": ["baseUrl": "https://s.youtube.com/api/stats/watchtime?ei=e&vm=v&of=o"]],
        ]
        let script = #"""
        import socket, json, sys
        records, answers, bodies = sys.argv[1], json.loads(sys.argv[2]), json.loads(sys.argv[3])
        gated = sys.argv[4] == 'true'
        def record(value):
            with open(records, 'a') as file:
                file.write(json.dumps(value) + '\n')
        s = socket.socket()
        s.bind(('127.0.0.1', 0))
        s.listen()
        print(s.getsockname()[1], flush=True)
        pending = list(zip(answers, bodies))
        while pending:
            connection, _ = s.accept()
            request = b''
            while b'\r\n\r\n' not in request:
                request += connection.recv(16384)
            head, _, body = request.partition(b'\r\n\r\n')
            length = next((int(line.split(b':', 1)[1]) for line in head.splitlines() if line.lower().startswith(b'content-length:')), 0)
            while len(body) < length:
                body += connection.recv(16384)
            request = (head + b'\r\n\r\n' + body).decode()
            lines = request.splitlines()
            authorization = next((line.split(':', 1)[1].strip() for line in lines if line.lower().startswith('authorization:')), None)
            page_id = next((line.split(':', 1)[1].strip() for line in lines if line.lower().startswith('x-goog-pageid:')), None)
            path = lines[0].split(' ')[1]
            record({'authorization': authorization, 'page_id': page_id, 'path': path, 'body': lines[-1]})
            # The number of visitor and script requests depends on Core's caches.
            if gated and not authorization and path.startswith('/youtubei/v1/visitor_id'):
                status, body_answer = 200, {'responseContext': {'visitorData': 'anonymous-visitor'}}
            elif gated and not authorization and path.startswith('/youtubei/v1/player?'):
                status, body_answer = 200, {'playabilityStatus': {'status': 'LOGIN_REQUIRED'}}
            elif gated and path == '/tv':
                status, body_answer = 200, {'page': '/s/player/abc12345/'}
            elif gated and path.startswith('/s/player/'):
                status, body_answer = 200, {'script': 'var s={signatureTimestamp:20788};'}
            else:
                status, body_answer = pending.pop(0)
                if sys.argv[5] == 'true':
                    sys.stdin.read(1)
            payload = json.dumps(body_answer).encode() if status == 200 or body_answer else b''
            connection.sendall(('HTTP/1.1 %d OK\r\nContent-Length: %d\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n' % (status, len(payload))).encode() + payload)
            connection.close()
        s.close()
        """#
        let responseBodies = bodies ?? Array(repeating: answer, count: answers.count)
        let bodiesJSON = try String(data: JSONSerialization.data(withJSONObject: responseBodies), encoding: .utf8).unwrap()
        let answersJSON = try String(data: JSONSerialization.data(withJSONObject: answers), encoding: .utf8).unwrap()
        process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", script, records.path, answersJSON, bodiesJSON, String(gatedPlayback), String(holdResponse)]
        if let responseGate { process.standardInput = responseGate }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        guard let text = output.fileHandleForReading.line,
              let port = UInt16(text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            process.terminate()
            throw YouTubeTVError.invalidResponse
        }
        self.port = port
    }

    func releaseResponse() throws {
        try responseGate?.fileHandleForWriting.write(contentsOf: Data([1]))
    }

    private var requests: [[String: Any]] {
        (try? String(contentsOf: directory.appendingPathComponent("requests.jsonl"), encoding: .utf8))?
            .split(separator: "\n")
            .compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } ?? []
    }

    var authorizations: [String?] {
        requests.map { $0["authorization"] as? String }
    }

    var paths: [String] {
        requests.compactMap { $0["path"] as? String }
    }

    var pageIDs: [String?] {
        requests.map { $0["page_id"] as? String }
    }

    var bodies: [[String: Any]] {
        requests.compactMap {
            guard let body = $0["body"] as? String else { return nil }
            return try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any]
        }
    }

    /// Waits for the finite list of answers to be served, so the assertions below see every
    /// request, not only the first one that happened to arrive.
    func waitForRequests() {
        process.waitUntilExit()
    }

    deinit {
        if process.isRunning { process.terminate() }
        try? FileManager.default.removeItem(at: directory)
    }
}

private extension FileHandle {
    var line: String? {
        var data = Data()
        while let byte = try? read(upToCount: 1), !byte.isEmpty {
            if byte == Data([10]) { break }
            data.append(byte)
        }
        return data.isEmpty ? nil : String(decoding: data, as: UTF8.self)
    }
}

private extension Optional where Wrapped == String {
    func unwrap() throws -> String {
        guard let self else { throw YouTubeTVError.invalidResponse }
        return self
    }
}
