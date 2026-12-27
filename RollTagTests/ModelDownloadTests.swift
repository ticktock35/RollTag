import CryptoKit
import Network
import XCTest
@testable import RollTag

/// The downloader against a server on this Mac. Nothing leaves it.
final class ModelDownloadTests: XCTestCase {
    /// One request per connection. `handle` gets the path and the Range header's start.
    private final class Server: @unchecked Sendable {
        struct Reply {
            var status = "200 OK"
            var headers: [String] = []
            var body = Data()
            /// Announced length, when it is not the body's: the connection is cut off early.
            var length: Int?
            var hangs = false
        }

        private let listener: NWListener
        private let queue = DispatchQueue(label: "stub")
        private let handle: (String, Int) -> Reply
        private let lock = NSLock()
        private var seen: [String] = []
        var requests: [String] { lock.withLock { seen } }

        init(_ handle: @escaping (String, Int) -> Reply) throws {
            self.handle = handle
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            listener = try NWListener(using: parameters)
        }

        func start() async throws -> URL {
            listener.newConnectionHandler = { [weak self] in self?.serve($0) }
            return try await withCheckedThrowingContinuation { waiting in
                listener.stateUpdateHandler = { [listener] state in
                    switch state {
                    case .ready:
                        listener.stateUpdateHandler = nil
                        waiting.resume(returning: URL(string: "http://127.0.0.1:\(listener.port!.rawValue)")!)
                    case .failed(let error):
                        listener.stateUpdateHandler = nil
                        waiting.resume(throwing: error)
                    default: break
                    }
                }
                listener.start(queue: queue)
            }
        }

        func stop() { listener.cancel() }

        private func serve(_ connection: NWConnection) {
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] data, _, _, _ in
                let text = String(decoding: data ?? Data(), as: UTF8.self)
                let path = text.split(separator: " ").dropFirst().first.map(String.init) ?? ""
                let range = text.lowercased().components(separatedBy: "range: bytes=").dropFirst().first
                let start = range.flatMap { Int($0.prefix { $0.isNumber }) } ?? 0
                lock.withLock { seen.append("\(path) \(start)") }
                let reply = handle(path, start)
                let head = (["HTTP/1.1 \(reply.status)", "Content-Length: \(reply.length ?? reply.body.count)", "Connection: close"]
                    + reply.headers).joined(separator: "\r\n") + "\r\n\r\n"
                connection.send(content: Data(head.utf8) + reply.body, completion: .contentProcessed { _ in
                    if !reply.hangs { connection.cancel() }
                })
            }
        }
    }

    private let files = [
        "config.json": Data("{\"a\":1}".utf8),
        "model.safetensors": Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }),
        "tokenizer.json": Data(repeating: 9, count: 3000),
    ]
    private var temp: URL!
    private var server: Server?
    private var store: LocalAIStore!
    private var folder: URL { temp.appendingPathComponent("home/models/m") }

    override func setUpWithError() throws {
        temp = URL(fileURLWithPath: LocalModelPath.resolved(FileManager.default.temporaryDirectory.path))
            .appendingPathComponent("rolltag-download-\(UUID().uuidString)")
        let home = temp.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        store = LocalAIStore(home: home)
    }

    override func tearDown() {
        server?.stop()
        try? FileManager.default.removeItem(at: temp)
    }

    private func sha(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    private func spec(_ host: URL) -> LocalModelSpec {
        LocalModelSpec(folderName: "m", download: LocalModelDownload(
            repository: "o/r", revision: "abc",
            files: files.sorted { $0.key < $1.key }.map { .init(path: $0.key, bytes: Int64($0.value.count), sha256: sha($0.value)) },
            host: host
        ))
    }

    /// Serves the right files, ranges included, unless `change` has something else for a request.
    private func start(_ change: @escaping (String, Int) -> Server.Reply? = { _, _ in nil }) async throws -> LocalModelSpec {
        let files = files
        let server = try Server { path, start in
            let name = (path as NSString).lastPathComponent
            if let reply = change(name, start) { return reply }
            guard let data = files[name] else { return .init(status: "404 Not Found") }
            guard start > 0 else { return .init(body: data) }
            return .init(
                status: "206 Partial Content", headers: ["Content-Range: bytes \(start)-\(data.count - 1)/\(data.count)"],
                body: data.dropFirst(start)
            )
        }
        self.server?.stop()
        self.server = server
        return spec(try await server.start())
    }

    private final class Progress: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Double] = []
        func add(_ value: Double) { lock.withLock { values.append(value) } }
        var all: [Double] { lock.withLock { values } }
    }

    private func install(_ spec: LocalModelSpec, progress: Progress = Progress()) async throws {
        try await LocalAIInstaller(spec: { _ in spec }).ensureInstalled(scheme: .qwen4B, store: store) { progress.add($0) }
    }

    private func contents() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    func testDownloadsEveryFileFromThePinnedRevision() async throws {
        let spec = try await start()
        let progress = Progress()
        try await install(spec, progress: progress)
        XCTAssertEqual(contents(), files.keys.sorted())
        for (name, data) in files { XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(name)), data) }
        XCTAssertNotNil(store.installedBytes(of: spec))
        XCTAssertEqual(server?.requests, files.keys.sorted().map { "/o/r/resolve/abc/\($0) 0" })
        XCTAssertEqual(progress.all, progress.all.sorted(), "one bar over all files")
        XCTAssertEqual(progress.all.last, 1)
        // Nothing to do the second time.
        try await install(spec)
        XCTAssertEqual(server?.requests.count, 3)
    }

    func testCutOffDownloadGoesOnWhereItStopped() async throws {
        let data = files["model.safetensors"]!
        var spec = try await start { name, start in
            name == "model.safetensors" ? .init(body: data.prefix(70_000), length: data.count) : nil
        }
        do {
            try await install(spec)
            XCTFail("expected an error")
        } catch {
            XCTAssertFalse(error is LocalModelsError, "\(error)")
        }
        XCTAssertNil(store.installedBytes(of: spec), "one file short is not downloaded")
        let partial = folder.appendingPathComponent(try XCTUnwrap(spec.download).files[1].partialPath)
        let kept = try Data(contentsOf: partial).count
        XCTAssertGreaterThan(kept, 0)

        spec = try await start()
        try await install(spec)
        XCTAssertEqual(server?.requests, ["/o/r/resolve/abc/model.safetensors \(kept)", "/o/r/resolve/abc/tokenizer.json 0"])
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("model.safetensors")), data)
        XCTAssertEqual(contents(), files.keys.sorted())
    }

    func testServerWithoutRangesStartsTheFileOver() async throws {
        let data = files["model.safetensors"]!
        let spec = try await start { name, _ in name == "model.safetensors" ? .init(body: data) : nil }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.prefix(500).write(to: folder.appendingPathComponent(try XCTUnwrap(spec.download).files[1].partialPath))
        try await install(spec)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("model.safetensors")), data)
    }

    func testWrongContentsFailThatFile() async throws {
        let count = files["model.safetensors"]!.count
        for body in [Data(repeating: 0, count: count), Data(repeating: 0, count: count + 10)] {
            let spec = try await start { name, _ in name == "model.safetensors" ? .init(body: body) : nil }
            do {
                try await install(spec)
                XCTFail("expected an error")
            } catch {
                XCTAssertEqual(error as? LocalModelsError, .downloadCorrupt("model.safetensors"))
            }
            XCTAssertNil(store.installedBytes(of: spec))
            XCTAssertFalse(contents().contains("model.safetensors"))
        }
    }

    /// The list is built in today, but no name in one may ever reach outside the model's folder.
    func testUnsafeFileNamesAreRefused() async throws {
        let outside = temp.appendingPathComponent("home/models/outside")
        for path in ["../outside", outside.path, "a/../../outside", "..", "", "a//b", "./a"] {
            var spec = try await start()
            spec.download?.files[1].path = path
            spec.requiredFiles[1] = path
            do {
                try await install(spec)
                XCTFail("expected an error for \(path)")
            } catch {
                XCTAssertEqual(error as? LocalModelsError, .unsafePath(path))
            }
            XCTAssertEqual(server?.requests, [], path)
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "nothing is made for \(path)")
        }
    }

    func testServerErrorIsNotSavedAsAFile() async throws {
        let spec = try await start { name, _ in
            name == "model.safetensors" ? .init(status: "503 Service Unavailable", body: Data("busy".utf8)) : nil
        }
        do {
            try await install(spec)
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? LocalModelsError, .downloadHTTP(503))
        }
        XCTAssertNil(store.installedBytes(of: spec))
    }

    /// The model host answers with a redirect to where the file is.
    func testFollowsARedirectAndKeepsTheRange() async throws {
        let spec = try await start { name, _ in
            name == "model.safetensors" ? .init(status: "302 Found", headers: ["Location: /elsewhere/blob"]) : nil
        }
        let data = files["model.safetensors"]!
        let files = files
        let redirecting = try Server { path, start in
            if path == "/elsewhere/blob" {
                return start == 0 ? .init(body: data) : .init(
                    status: "206 Partial Content", headers: ["Content-Range: bytes \(start)-\(data.count - 1)/\(data.count)"],
                    body: data.dropFirst(start)
                )
            }
            if path.hasSuffix("model.safetensors") { return .init(status: "302 Found", headers: ["Location: /elsewhere/blob"]) }
            return .init(body: files[(path as NSString).lastPathComponent]!)
        }
        server?.stop()
        server = redirecting
        var moved = spec
        moved.download?.host = try await redirecting.start()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.prefix(500).write(to: folder.appendingPathComponent(try XCTUnwrap(spec.download).files[1].partialPath))
        try await install(moved)
        XCTAssertTrue(redirecting.requests.contains("/elsewhere/blob 500"), "\(redirecting.requests)")
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("model.safetensors")), data)
    }

    func testCancelKeepsWhatArrived() async throws {
        let data = files["model.safetensors"]!
        let spec = try await start { name, _ in
            name == "model.safetensors" ? .init(body: data.prefix(50_000), length: data.count, hangs: true) : nil
        }
        let installer = LocalAIInstaller(spec: { _ in spec })
        let store = store!
        let task = Task { try await installer.ensureInstalled(scheme: .qwen4B, store: store) { _ in } }
        let partial = folder.appendingPathComponent(try XCTUnwrap(spec.download).files[1].partialPath).path
        for _ in 0..<250 where (try? FileManager.default.attributesOfItem(atPath: partial)[.size] as? Int) != 50_000 {
            try await Task.sleep(for: .milliseconds(20))
        }
        let cancelled = Date()
        await installer.cancel(scheme: .qwen4B)
        XCTAssertLessThan(Date().timeIntervalSince(cancelled), 5)
        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: partial)).count, 50_000)
        XCTAssertNil(store.installedBytes(of: spec))
        XCTAssertEqual(store.unfinishedBytes(of: spec), Int64(50_000 + files["config.json"]!.count))
    }
}
