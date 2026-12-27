import Foundation

/// Process entry point. `RollTag --mcp` is the stdio MCP bridge and must never reach SwiftUI: no window,
/// no Dock icon, no `AppModel`, no preference writes, no scans. Everything else starts the app as usual.
@main
enum RollTagMain {
    static func main() {
        if MCPBridge.isRequested(arguments: CommandLine.arguments) {
            exit(MCPBridge.run())
        }
        RollTagApp.main()
    }
}

enum MCPBridge {
    static let maxLineBytes = 4 << 20

    static func isRequested(arguments: [String]) -> Bool {
        arguments.dropFirst().contains("--mcp")
    }

    static func run() -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        // Keep the real stdout for protocol messages only; anything else that prints goes to stderr.
        let output = dup(STDOUT_FILENO)
        guard output >= 0 else { return 1 }
        dup2(STDERR_FILENO, STDOUT_FILENO)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let socketPath = MCPSocket.defaultURL().path
        let handler = MCPProtocolHandler(serverVersion: version) { tool, arguments in
            MCPSocketClient.call(tool: tool, arguments: arguments, socketPath: socketPath) {
                unreachableMessage(store: PreferenceStore())
            }
        }
        serve(input: STDIN_FILENO, output: output, handler: handler)
        return 0
    }

    /// Reads newline-delimited messages from `input` until EOF, or until the client stops reading `output`.
    static func serve(input: Int32, output: Int32, handler: MCPProtocolHandler) {
        var pending = Data()
        var discarding = false
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)

        func emit(_ message: Data) -> Bool {
            var line = message
            line.append(0x0A)
            return MCPSocket.writeAll(output, line)
        }
        func process(_ line: Data) -> Bool {
            var line = line
            if line.last == 0x0D { line.removeLast() }
            guard !line.isEmpty else { return true }
            let response = autoreleasepool { handler.handle(line: line) }
            guard let response else { return true }
            return emit(response)
        }

        while true {
            let count = read(input, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else {
                if !discarding, !pending.isEmpty { _ = process(pending) }
                return
            }
            var chunk = buffer[0..<count]
            while let newline = chunk.firstIndex(of: 0x0A) {
                if discarding {
                    discarding = false
                } else {
                    pending.append(contentsOf: chunk[chunk.startIndex..<newline])
                    let line = pending
                    pending = Data()
                    if line.count > maxLineBytes {
                        guard emit(tooLarge) else { return }
                    } else {
                        guard process(line) else { return }
                    }
                }
                chunk = chunk[(newline + 1)...]
            }
            if !discarding {
                pending.append(contentsOf: chunk)
                if pending.count > maxLineBytes {
                    pending = Data()
                    discarding = true
                    guard emit(tooLarge) else { return }
                }
            }
        }
    }

    private static var tooLarge: Data {
        MCPProtocolHandler.failure(id: NSNull(), code: -32600, message: "Invalid Request: message too large")
    }

    /// Picks the more useful of the two explanations. Only reads the preference file.
    static func unreachableMessage(store: PreferenceStore) -> String {
        if let file = try? store.load(), !file.mcp.enabled {
            return MCPMessages.disabled
        }
        return MCPMessages.notRunning
    }
}
