import Foundation

/// Unix domain socket between the running app (server) and `RollTag --mcp` (client).
/// One request per connection: a JSON line in, a JSON line out.
enum MCPSocket {
    static let maxRequestBytes = 1 << 20
    static let maxResponseBytes = 16 << 20
    /// How long the app works on one request before it cancels it and answers "busy".
    static let workDeadline: TimeInterval = 25
    /// How long the bridge waits for that answer. Longer than `workDeadline`, so the app normally answers first.
    static let clientTimeout = 40

    enum ReadResult: Equatable {
        case line(Data)
        case closed
        case timedOut
    }

    static func defaultURL(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        homeDirectory.appendingPathComponent("Library/Application Support/RollTag/mcp/rolltag.sock")
    }

    static func address(for path: String) -> sockaddr_un? {
        var address = sockaddr_un()
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard !bytes.isEmpty, bytes.count < capacity else { return nil }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
        }
        return address
    }

    static func makeSocket(timeout: Int) -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        configure(fd, timeout: timeout)
        return fd
    }

    static func configure(_ fd: Int32, timeout: Int) {
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var interval = timeval(tv_sec: timeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &interval, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &interval, socklen_t(MemoryLayout<timeval>.size))
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    }

    static func connect(fd: Int32, to address: sockaddr_un) -> Bool {
        var address = address
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
    }

    static func peerIsCurrentUser(_ fd: Int32) -> Bool {
        var uid: uid_t = 0
        var gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 && uid == getuid()
    }

    static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard var pointer = raw.baseAddress else { return true }
            var left = raw.count
            while left > 0 {
                let written = write(fd, pointer, left)
                if written < 0, errno == EINTR { continue }
                guard written > 0 else { return false }
                left -= written
                pointer += written
            }
            return true
        }
    }

    /// Reads up to the first newline (not included). nil on EOF before a newline, timeout, error or overflow.
    static func readLine(_ fd: Int32, limit: Int) -> Data? {
        if case .line(let data) = read(fd, lineLimit: limit) { return data }
        return nil
    }

    /// Like `readLine`, but tells a peer that hung up (or sent garbage) apart from one that is just slow.
    static func read(_ fd: Int32, lineLimit limit: Int) -> ReadResult {
        var line = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            if count < 0, errno == EAGAIN || errno == EWOULDBLOCK { return .timedOut }
            guard count > 0 else { return .closed }
            if let newline = buffer[0..<count].firstIndex(of: 0x0A) {
                line.append(contentsOf: buffer[0..<newline])
                return line.count <= limit ? .line(line) : .closed
            }
            line.append(contentsOf: buffer[0..<count])
            if line.count > limit { return .closed }
        }
    }

    /// True once the other end has closed. Does not block or consume anything.
    static func peerHasHungUp(_ fd: Int32) -> Bool {
        var byte: UInt8 = 0
        let count = recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
        if count == 0 { return true }
        return count < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR
    }
}

enum MCPSocketClient {
    /// Sends one tool call to the app. Always returns a `CallToolResult`; connection problems become tool errors.
    static func call(
        tool: String,
        arguments: [String: Any],
        socketPath: String,
        timeout: Int = MCPSocket.clientTimeout,
        unreachableMessage: () -> String = { MCPMessages.notRunning }
    ) -> [String: Any] {
        guard let address = MCPSocket.address(for: socketPath) else {
            return MCPToolResult.error("RollTag's socket path is too long for macOS: \(socketPath)").json
        }
        let fd = MCPSocket.makeSocket(timeout: timeout)
        guard fd >= 0 else { return MCPToolResult.error(unreachableMessage()).json }
        defer { close(fd) }
        guard MCPSocket.connect(fd: fd, to: address), MCPSocket.peerIsCurrentUser(fd) else {
            return MCPToolResult.error(unreachableMessage()).json
        }
        let request: [String: Any] = ["tool": tool, "arguments": arguments]
        guard var payload = try? JSONSerialization.data(withJSONObject: request) else {
            return MCPToolResult.error("The tool arguments could not be encoded.").json
        }
        guard payload.count < MCPSocket.maxRequestBytes else {
            return MCPToolResult.error("The tool arguments are too large.").json
        }
        payload.append(0x0A)
        // A server that turns us away may answer and close before reading the request, so read even if this fails.
        _ = MCPSocket.writeAll(fd, payload)
        switch MCPSocket.read(fd, lineLimit: MCPSocket.maxResponseBytes) {
        case .timedOut:
            return MCPToolResult.error(MCPMessages.busy).json
        case .closed:
            return MCPToolResult.error(unreachableMessage()).json
        case .line(let line):
            guard let result = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  result["content"] is [Any]
            else { return MCPToolResult.error(unreachableMessage()).json }
            return result
        }
    }
}

enum MCPSocketServerError: Error, Equatable {
    case pathTooLong
    case unsafeDirectory
    case alreadyServing
    case system(String)
}

/// Listens on the socket while the user has MCP switched on. `stop()` closes the listener and every open
/// connection, so switching off takes effect for bridges that are already connected.
final class MCPSocketServer: @unchecked Sendable {
    typealias Handler = @Sendable (_ tool: String, _ arguments: [String: Any]) async -> MCPToolResult

    let path: String
    private let handler: Handler
    private let deadline: TimeInterval
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var source: DispatchSourceRead?
    private var connections: Set<Int32> = []
    private var socketInode: ino_t = 0
    private let acceptQueue = DispatchQueue(label: "app.rolltag.mcp.accept")
    private let workQueue = DispatchQueue(label: "app.rolltag.mcp.connections", qos: .userInitiated, attributes: .concurrent)
    private static let maxConnections = 8

    init(path: String, deadline: TimeInterval = MCPSocket.workDeadline, handler: @escaping Handler) {
        self.path = path
        self.deadline = deadline
        self.handler = handler
    }

    /// Deletes a socket file left behind by a crash or a kill. Leaves anything that is not our socket, and any
    /// socket that somebody is still listening on.
    static func removeStaleSocket(at path: String) {
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFSOCK, info.st_uid == getuid(),
              let address = MCPSocket.address(for: path)
        else { return }
        let probe = MCPSocket.makeSocket(timeout: 2)
        guard probe >= 0 else { return }
        defer { close(probe) }
        if !MCPSocket.connect(fd: probe, to: address), errno == ECONNREFUSED {
            unlink(path)
        }
    }

    deinit {
        stop()
    }

    var isListening: Bool {
        lock.lock()
        defer { lock.unlock() }
        return listenFD >= 0
    }

    func start() throws {
        lock.lock()
        defer { lock.unlock() }
        guard listenFD < 0 else { return }
        guard var address = MCPSocket.address(for: path) else { throw MCPSocketServerError.pathTooLong }

        let directory = (path as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(
                atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw MCPSocketServerError.system(error.localizedDescription)
        }
        var info = stat()
        guard lstat(directory, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid() else {
            throw MCPSocketServerError.unsafeDirectory
        }
        guard chmod(directory, 0o700) == 0 else { throw MCPSocketServerError.unsafeDirectory }

        if lstat(path, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFSOCK, info.st_uid == getuid() else {
                throw MCPSocketServerError.unsafeDirectory
            }
            // Another RollTag answering here keeps the socket; a leftover from a crash is replaced.
            let probe = MCPSocket.makeSocket(timeout: 2)
            let live = probe >= 0 && MCPSocket.connect(fd: probe, to: address)
            if probe >= 0 { close(probe) }
            if live { throw MCPSocketServerError.alreadyServing }
            unlink(path)
        }

        let fd = MCPSocket.makeSocket(timeout: 10)
        guard fd >= 0 else { throw MCPSocketServerError.system(String(cString: strerror(errno))) }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
        guard bound else {
            let message = String(cString: strerror(errno))
            close(fd)
            throw MCPSocketServerError.system(message)
        }
        guard chmod(path, 0o600) == 0, listen(fd, 16) == 0 else {
            let message = String(cString: strerror(errno))
            close(fd)
            unlink(path)
            throw MCPSocketServerError.system(message)
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        socketInode = lstat(path, &info) == 0 ? info.st_ino : 0
        listenFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        source.setEventHandler { [weak self] in self?.acceptPending(fd) }
        source.setCancelHandler { close(fd) }
        self.source = source
        source.resume()
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        guard listenFD >= 0 else { return }
        var info = stat()
        if lstat(path, &info) == 0, info.st_ino == socketInode {
            unlink(path)
        }
        listenFD = -1
        source?.cancel()
        source = nil
        // shutdown, not close: the connection's own worker still owns the descriptor and closes it.
        for fd in connections {
            shutdown(fd, SHUT_RDWR)
        }
    }

    private func acceptPending(_ listener: Int32) {
        while true {
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { return }
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
            MCPSocket.configure(fd, timeout: 10)
            lock.lock()
            let admitted = listenFD >= 0 && connections.count < Self.maxConnections && MCPSocket.peerIsCurrentUser(fd)
            if admitted { connections.insert(fd) }
            lock.unlock()
            guard admitted else {
                if MCPSocket.peerIsCurrentUser(fd), isListening {
                    send(fd, .error(MCPMessages.busy))
                }
                close(fd)
                continue
            }
            workQueue.async { [weak self] in
                guard let self else {
                    close(fd)
                    return
                }
                self.serve(fd)
            }
        }
    }

    private func finish(_ fd: Int32) {
        lock.lock()
        connections.remove(fd)
        lock.unlock()
        close(fd)
    }

    private func serve(_ fd: Int32) {
        guard let line = MCPSocket.readLine(fd, limit: MCPSocket.maxRequestBytes) else {
            finish(fd)
            return
        }
        guard let request = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let tool = request["tool"] as? String
        else {
            reply(fd, .error("Malformed request."))
            return
        }
        let arguments = request["arguments"] as? [String: Any] ?? [:]
        let box = UncheckedBox(arguments)
        let handler = self.handler
        let answer = PendingAnswer()
        let task = Task.detached(priority: .userInitiated) {
            answer.fulfill(await handler(tool, box.value))
        }
        // This worker owns the connection until there is an answer, the deadline passes, or the client goes away.
        let giveUpAt = Date().addingTimeInterval(deadline)
        while true {
            if let result = answer.wait(seconds: 0.05) {
                reply(fd, result)
                return
            }
            if MCPSocket.peerHasHungUp(fd) {
                task.cancel()
                finish(fd)
                return
            }
            if Date() >= giveUpAt {
                task.cancel()
                reply(fd, .error(MCPMessages.busy))
                return
            }
        }
    }

    private func reply(_ fd: Int32, _ result: MCPToolResult) {
        send(fd, result)
        finish(fd)
    }

    private func send(_ fd: Int32, _ result: MCPToolResult) {
        var data = (try? JSONSerialization.data(withJSONObject: result.json, options: [.withoutEscapingSlashes])) ?? Data()
        if data.isEmpty || data.count >= MCPSocket.maxResponseBytes {
            data = (try? JSONSerialization.data(withJSONObject: MCPToolResult.error("The answer was too large. Ask for fewer items.").json)) ?? Data()
        }
        data.append(0x0A)
        _ = MCPSocket.writeAll(fd, data)
    }
}

private final class PendingAnswer: @unchecked Sendable {
    private let lock = NSLock()
    private let ready = DispatchSemaphore(value: 0)
    private var result: MCPToolResult?

    func fulfill(_ value: MCPToolResult) {
        lock.lock()
        result = value
        lock.unlock()
        ready.signal()
    }

    func wait(seconds: Double) -> MCPToolResult? {
        guard ready.wait(timeout: .now() + seconds) == .success else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return result
    }
}

private struct UncheckedBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}
