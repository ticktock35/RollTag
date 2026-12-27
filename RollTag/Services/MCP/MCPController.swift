import Foundation
import Observation

/// Owns the socket server inside the running app and turns socket requests into tool answers.
@MainActor
@Observable
final class MCPController {
    enum State: Equatable {
        case off
        case listening
        case failed(MCPSocketServerError)
    }

    private(set) var state: State = .off
    @ObservationIgnored private var server: MCPSocketServer?
    @ObservationIgnored private let socketPath: String
    @ObservationIgnored private let allowsListening: Bool

    /// Unit tests host the app: they must never listen on the user's real socket. A test that wants a server
    /// passes its own temporary path.
    init(socketPath: String? = nil) {
        self.socketPath = socketPath ?? MCPSocket.defaultURL().path
        self.allowsListening = socketPath != nil || !AppEnvironment.isRunningTests
    }

    func sync(enabled: Bool, snapshot: @escaping @MainActor @Sendable () -> MCPSnapshot) {
        guard enabled, allowsListening else {
            stop()
            if allowsListening { MCPSocketServer.removeStaleSocket(at: socketPath) }
            return
        }
        if server?.isListening == true { return }
        let server = MCPSocketServer(path: socketPath) { tool, arguments in
            await MCPController.answer(tool: tool, arguments: arguments, snapshot: snapshot)
        }
        do {
            try server.start()
            self.server = server
            state = .listening
        } catch let error as MCPSocketServerError {
            state = .failed(error)
        } catch {
            state = .failed(.system(error.localizedDescription))
        }
    }

    func stop() {
        server?.stop()
        server = nil
        state = .off
    }

    /// Takes the snapshot on the main actor (cheap: copy-on-write arrays), does the work off it, and checks the
    /// permissions once more before the answer leaves, so a switch flipped or a disk ejected meanwhile wins.
    nonisolated static func answer(
        tool: String,
        arguments: [String: Any],
        snapshot: @escaping @MainActor @Sendable () -> MCPSnapshot
    ) async -> MCPToolResult {
        let before = await snapshot()
        let result = MCPTools.call(tool, arguments: arguments, snapshot: before)
        let after = await snapshot()
        guard after.enabled else { return .error(MCPMessages.disabled) }
        guard after.samePermissions(as: before) else { return .error(MCPMessages.changed) }
        return result
    }
}
