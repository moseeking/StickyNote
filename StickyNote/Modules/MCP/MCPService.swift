import Foundation
import Observation

/// Lives in the GUI process. Agents launch a separate --mcp relay with no
/// workspace, editor, automation permission requests or independent save queue.
@MainActor
@Observable
final class MCPService {
    private let settings: AppSettings
    private let server: MCPServer
    @ObservationIgnored private var transport: MCPTransport?
    @ObservationIgnored private var generation = UUID()
    private(set) var isRunning = false
    private var startFailed = false
    var startError: String? {
        startFailed ? localized("无法启动本机 MCP 服务。请检查是否已打开另一个 StickyNote，再重新启用。") : nil
    }

    init(settings: AppSettings, store: WorkspaceStore) {
        self.settings = settings
        self.server = MCPServer(store: store)
    }

    func start(openNote: @escaping (NoteID) -> Void) {
        server.openNote = openNote
        bind()
    }

    func stop() {
        generation = UUID()
        transport?.stop()
        transport = nil
        isRunning = false
        startFailed = false
    }

    private func bind() {
        stop()
        let session = generation
        let token = withObservationTracking {
            settings.mcpToken
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == session else { return }
                self.bind()
            }
        }
        guard let token else { return }
        do {
            transport = try MCPTransport(token: token) { [weak self] request in
                await self?.handle(request, token: token, session: session)
            }
            isRunning = true
        } catch {
            startFailed = true
        }
    }

    private func handle(_ request: Data, token: String, session: UUID) async -> Data? {
        let canWrite = settings.mcpWriteCheckForRequest()
        return await server.response(to: request) { [weak self] in
            guard let self, isRunning, generation == session, settings.mcpToken == token else { return nil }
            return canWrite() ? .write : .read
        }
    }

    // Use the app *on this Mac*, not the developer's export path. Both configs
    // put the secret in the relay's environment rather than the process arguments.
    var configurationJSON: String? {
        guard let path = Bundle.main.executableURL?.path, let token = settings.mcpToken else { return nil }
        let config: [String: Any] = [
            "mcpServers": [
                "stickynote": [
                    "command": path, "args": ["--mcp"],
                    "env": ["STICKYNOTE_MCP_TOKEN": token]
                ] as [String: Any]
            ]
        ]
        guard let data = try? JSONSerialization.data(
            withJSONObject: config, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    var configurationTOML: String? {
        guard let path = Bundle.main.executableURL?.path, let token = settings.mcpToken,
              let quoted = try? JSONSerialization.data(withJSONObject: path, options: [.fragmentsAllowed, .withoutEscapingSlashes])
        else { return nil }
        return """
        [mcp_servers.stickynote]
        command = \(String(decoding: quoted, as: UTF8.self))
        args = ["--mcp"]

        [mcp_servers.stickynote.env]
        STICKYNOTE_MCP_TOKEN = "\(token)"
        """
    }
}
