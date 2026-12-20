import ClaudemanKit
import Foundation

/// The sessions API of one computer: this Mac (handled in-process) or a linked computer (over HTTP).
private protocol Peer: Sendable {
    func status() async throws -> StatusResponse
    func startSession(projectID: UUID, mode: RemoteLaunchMode) async throws -> SessionResponse
    func stop(sessionID: UUID) async throws -> SessionResponse
    func chat(sessionID: UUID, after cursor: Int?) async throws -> ChatResponse
    func input(sessionID: UUID, _ input: InputRequest) async throws
    func answer(sessionID: UUID, _ answer: AnswerRequest) async throws
}

extension RemoteClient: Peer {}

/// This Mac's own sessions, through the same handler the remote API uses, without a token.
private struct LocalPeer: Peer {
    func status() async throws -> StatusResponse { try await send("GET", RemoteAPI.Path.status) }

    func startSession(projectID: UUID, mode: RemoteLaunchMode) async throws -> SessionResponse {
        try await send("POST", RemoteAPI.Path.projectSessions(projectID), body: LaunchRequest(mode: mode))
    }

    func stop(sessionID: UUID) async throws -> SessionResponse { try await send("POST", RemoteAPI.Path.stop(sessionID)) }

    func chat(sessionID: UUID, after cursor: Int?) async throws -> ChatResponse {
        try await send("GET", RemoteAPI.Path.chat(sessionID), query: cursor.map { ["after": String($0)] } ?? [:])
    }

    func input(sessionID: UUID, _ input: InputRequest) async throws {
        let _: [String: Bool] = try await send("POST", RemoteAPI.Path.input(sessionID), body: input)
    }

    func answer(sessionID: UUID, _ answer: AnswerRequest) async throws {
        let _: [String: Bool] = try await send("POST", RemoteAPI.Path.answer(sessionID), body: answer)
    }

    private func send<Response: Decodable>(_ method: String, _ path: String, query: [String: String] = [:]) async throws -> Response {
        try await send(method, path, query: query, body: Optional<ErrorResponse>.none)
    }

    private func send<Body: Encodable, Response: Decodable>(
        _ method: String, _ path: String, query: [String: String] = [:], body: Body?
    ) async throws -> Response {
        let data = try body.map { try RemoteAPI.makeEncoder().encode($0) } ?? Data()
        let request = HTTPRequest(method: method, path: path, query: query, headers: [:], body: data)
        let response = await RemoteAccess.shared.handle(request, trusted: true)
        guard (200..<300).contains(response.status) else {
            let message = (try? RemoteAPI.makeDecoder().decode(ErrorResponse.self, from: response.body))?.error ?? "Error \(response.status)"
            throw RemoteError.server(message, status: response.status)
        }
        return try RemoteAPI.makeDecoder().decode(Response.self, from: response.body)
    }
}

private struct ToolError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// An MCP server on 127.0.0.1 that Claudeman passes to every Claude session it starts, so Claude can
/// find sessions on this Mac and on linked computers, start them, message them and read their replies.
/// This is how two Claude sessions on different computers work together, with no cloud service involved.
@MainActor
final class AgentBridge {
    static let shared = AgentBridge()

    private static let protocolVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]
    private static let defaultWait = 300
    private static let maxWait = 1800

    private(set) var port: UInt16?
    private let secret = AgentBridge.randomToken()
    /// Last transcript position read per "computer/session", so replies aren't returned twice.
    private var cursors: [String: Int] = [:]
    /// Message ids that existed before the last message was sent, per "computer/session". Replies are
    /// whatever is new compared with these, which doesn't depend on how the other computer counts cursors.
    private var baselines: [String: Set<String>] = [:]
    private let configDirectory = AgentBridge.makeConfigDirectory()

    private lazy var server = HTTPServer(
        connectionLifetime: TimeInterval(Self.maxWait + 120),
        handler: { request in await AgentBridge.shared.handle(request) },
        onStateChange: { state in
            Task { @MainActor in
                if case .listening(let port) = state {
                    AgentBridge.shared.port = port
                    AgentBridge.shared.writeSharedConfig()
                }
                if case .failed = state { AgentBridge.shared.port = nil }
            }
        }
    )

    func start() {
        server.start(port: 0, serviceName: nil, loopbackOnly: true)
    }

    // MARK: Session launch

    /// Arguments that give a new Claude session the Claudeman tools, or none when they're off.
    /// The config (with the secret) goes in a file only this user can read, not on the command line.
    func launchArguments(for sessionID: UUID) -> [String] {
        guard UserDefaults.standard.agentTools, let config = config(sessionID: sessionID) else { return [] }
        let url = configDirectory.appendingPathComponent("\(sessionID.uuidString).json")
        guard let data = try? JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .withoutEscapingSlashes]) else { return [] }
        FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600])
        return ["--mcp-config", url.path]
    }

    /// Config file for a `claude` started outside Claudeman, e.g. in Terminal:
    /// `claude --mcp-config "~/Library/Application Support/Claudeman/agent/claudeman.json"`.
    /// Rewritten on every launch, because the port and secret change.
    var sharedConfigURL: URL { configDirectory.appendingPathComponent("claudeman.json") }

    private func writeSharedConfig() {
        guard let config = config(sessionID: nil),
              let data = try? JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .withoutEscapingSlashes]) else { return }
        try? FileManager.default.removeItem(at: sharedConfigURL)
        FileManager.default.createFile(atPath: sharedConfigURL.path, contents: data, attributes: [.posixPermissions: 0o600])
    }

    private func config(sessionID: UUID?) -> [String: Any]? {
        guard let port else { return nil }
        var headers = ["Authorization": "Bearer \(secret)"]
        if let sessionID { headers["X-Claudeman-Session"] = sessionID.uuidString }
        return [
            "mcpServers": [
                "claudeman": [
                    "type": "http",
                    "url": "http://127.0.0.1:\(port)/mcp",
                    "headers": headers,
                ],
            ],
        ]
    }

    func sessionEnded(_ sessionID: UUID) {
        try? FileManager.default.removeItem(at: configDirectory.appendingPathComponent("\(sessionID.uuidString).json"))
    }

    private static func makeConfigDirectory() -> URL {
        let directory = AppModel.supportDirectory.appendingPathComponent("agent", isDirectory: true)
        // Old configs hold secrets from earlier launches, which no longer work anyway.
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        return directory
    }

    private static func randomToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: HTTP / JSON-RPC

    private func handle(_ request: HTTPRequest) async -> HTTPResponse {
        guard request.path == "/mcp" else { return .error("Not found.", status: 404) }
        guard request.bearerToken == secret else { return .error("Unauthorized.", status: 401) }
        guard request.method == "POST" else {
            // No server-initiated stream: every reply comes back in the POST response.
            return HTTPResponse(status: 405, body: Data())
        }
        guard let json = try? JSONSerialization.jsonObject(with: request.body) else {
            return Self.rpcResponse(Self.rpcError(id: NSNull(), code: -32700, message: "Parse error"))
        }
        let caller = request.headers["x-claudeman-session"].flatMap(UUID.init(uuidString:))

        if let batch = json as? [[String: Any]] {
            var replies: [[String: Any]] = []
            for message in batch {
                if let reply = await handleMessage(message, caller: caller) { replies.append(reply) }
            }
            return replies.isEmpty ? HTTPResponse(status: 202, body: Data()) : Self.rpcResponse(replies)
        }
        guard let message = json as? [String: Any] else {
            return Self.rpcResponse(Self.rpcError(id: NSNull(), code: -32600, message: "Invalid request"))
        }
        guard let reply = await handleMessage(message, caller: caller) else { return HTTPResponse(status: 202, body: Data()) }
        return Self.rpcResponse(reply)
    }

    /// Returns nil for notifications, which get no reply.
    private func handleMessage(_ message: [String: Any], caller: UUID?) async -> [String: Any]? {
        guard let method = message["method"] as? String else { return nil }
        guard let id = message["id"] else { return nil }
        let params = message["params"] as? [String: Any] ?? [:]

        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String ?? ""
            let version = Self.protocolVersions.contains(requested) ? requested : Self.protocolVersions[0]
            return Self.rpcResult(id: id, [
                "protocolVersion": version,
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": ["name": "claudeman", "version": RemoteAccess.shared.serverInfo.appVersion],
                "instructions": Self.instructions,
            ])
        case "ping":
            return Self.rpcResult(id: id, [String: Any]())
        case "tools/list":
            return Self.rpcResult(id: id, ["tools": Self.tools])
        case "tools/call":
            let name = params["name"] as? String ?? ""
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            do {
                let text = try await call(name, arguments, caller: caller)
                return Self.rpcResult(id: id, ["content": [["type": "text", "text": text]], "isError": false])
            } catch {
                return Self.rpcResult(id: id, ["content": [["type": "text", "text": error.localizedDescription]], "isError": true])
            }
        default:
            return Self.rpcError(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    private static func rpcResult(id: Any, _ result: Any) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    private static func rpcError(id: Any, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }

    private static func rpcResponse(_ object: Any) -> HTTPResponse {
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        return HTTPResponse(status: 200, body: data)
    }

    // MARK: Tools

    private static let instructions = """
    Claudeman runs Claude Code sessions on this computer and on computers linked to it (Mac or Windows). \
    Use these tools to work with another Claude session, for example to have the session on the Windows \
    machine build and test its side while you test this side. Call list_sessions to find computers, projects \
    and sessions, start_session if none is running, then send_message, which waits for the reply. \
    Write messages the way you'd brief a colleague: what to do, how to report back. The other session has \
    its own permissions; if it stops on a permission prompt, send_message returns the prompt, and \
    answer_prompt can answer it if the user has allowed you to.
    """

    private static let computerProperty: [String: Any] = [
        "type": "string",
        "description": "Computer name or id from list_sessions. Use \"this\" for this computer.",
    ]
    private static let sessionProperty: [String: Any] = [
        "type": "string",
        "description": "Session id from list_sessions or start_session.",
    ]
    private static let waitProperty: [String: Any] = [
        "type": "integer",
        "description": "Longest time to wait for the reply, in seconds (default \(defaultWait), at most \(maxWait)). If Claude is still working then, call wait_for_reply.",
    ]

    private static func schema(_ properties: [String: Any], required: [String]) -> [String: Any] {
        ["type": "object", "properties": properties, "required": required]
    }

    private static let tools: [[String: Any]] = [
        [
            "name": "list_sessions",
            "description": "Lists this computer and every linked computer, with their projects (and folders) and the Claude sessions in each: id, name, title, whether it's running, working or waiting on a question.",
            "inputSchema": schema(["computer": [
                "type": "string", "description": "Only this computer (name, id or \"this\"). Leave out for all.",
            ]], required: []),
        ],
        [
            "name": "start_session",
            "description": "Starts a Claude Code session in a project on a computer and returns its session id.",
            "inputSchema": schema([
                "computer": computerProperty,
                "project": ["type": "string", "description": "Project name or id."],
                "mode": ["type": "string", "enum": ["new", "continue"], "description": "new (default) or continue the project's last conversation."],
            ], required: ["computer", "project"]),
        ],
        [
            "name": "send_message",
            "description": "Types a message into a session and submits it, then waits until Claude there finishes and returns its reply (and the tools it used). It's labelled as coming from you, so the other session knows who it's talking to.",
            "inputSchema": schema([
                "computer": computerProperty,
                "session": sessionProperty,
                "text": ["type": "string", "description": "The message."],
                "wait": ["type": "boolean", "description": "Wait for the reply (default true)."],
                "timeout_seconds": waitProperty,
            ], required: ["computer", "session", "text"]),
        ],
        [
            "name": "wait_for_reply",
            "description": "Waits until Claude in a session finishes its current turn, and returns what it wrote since you last read.",
            "inputSchema": schema(["computer": computerProperty, "session": sessionProperty, "timeout_seconds": waitProperty],
                                  required: ["computer", "session"]),
        ],
        [
            "name": "read_messages",
            "description": "Returns the most recent messages of a session's conversation.",
            "inputSchema": schema([
                "computer": computerProperty,
                "session": sessionProperty,
                "count": ["type": "integer", "description": "How many messages (default 20)."],
            ], required: ["computer", "session"]),
        ],
        [
            "name": "get_screen",
            "description": "Returns the text currently on a session's terminal screen. Useful when a reply looks stuck.",
            "inputSchema": schema(["computer": computerProperty, "session": sessionProperty], required: ["computer", "session"]),
        ],
        [
            "name": "answer_prompt",
            "description": "Answers the question or permission prompt a session is waiting on, by option number or label. Only answer permission prompts the user has allowed you to.",
            "inputSchema": schema([
                "computer": computerProperty,
                "session": sessionProperty,
                "option": ["type": "string", "description": "Option number as shown (\"1\") or its label."],
                "text": ["type": "string", "description": "Your own answer, for options that accept text."],
            ], required: ["computer", "session", "option"]),
        ],
        [
            "name": "press_keys",
            "description": "Presses keys in a session's terminal, e.g. [\"escape\"] to interrupt Claude.",
            "inputSchema": schema([
                "computer": computerProperty,
                "session": sessionProperty,
                "keys": ["type": "array", "items": ["type": "string", "enum": TerminalKey.allCases.map(\.rawValue)]],
            ], required: ["computer", "session", "keys"]),
        ],
        [
            "name": "stop_session",
            "description": "Ends Claude Code in a session. Its conversation can be continued later.",
            "inputSchema": schema(["computer": computerProperty, "session": sessionProperty], required: ["computer", "session"]),
        ],
    ]

    private func call(_ name: String, _ args: [String: Any], caller: UUID?) async throws -> String {
        switch name {
        case "list_sessions":
            return try await listSessions(only: args["computer"] as? String)
        case "start_session":
            let (computer, peer) = try target(args)
            let status = try await peer.status()
            let project = try findProject(args["project"] as? String ?? "", in: status, computer: computer)
            let mode: RemoteLaunchMode = (args["mode"] as? String) == "continue" ? .continueLast : .new
            let session = try await peer.startSession(projectID: project.id, mode: mode).session
            if computer != Self.thisComputer { await refreshLinked(computer) }
            let place = computer == Self.thisComputer ? "this computer" : computer
            return "Started \(session.name) in \(project.name) on \(place). Session id: \(session.id.uuidString)"
        case "send_message":
            let (computer, peer) = try target(args)
            let sessionID = try sessionID(args)
            let text = (args["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw ToolError("text is empty.") }
            let before = try await Self.retrying { try await peer.chat(sessionID: sessionID, after: nil) }
            guard before.session.isRunning else {
                throw ToolError("\(before.session.name) has ended. Start a new session or continue it with start_session (mode: continue).")
            }
            if let prompt = before.prompt {
                throw ToolError("The session is waiting on a prompt, so the message wasn't sent. Answer it first with answer_prompt.\n\n" + Self.describe(prompt))
            }
            let key = cursorKey(computer, sessionID)
            cursors[key] = before.cursor
            baselines[key] = Set(before.messages.map(\.id))
            do {
                try await peer.input(sessionID: sessionID, InputRequest(text: header(for: caller) + text, submit: true))
            } catch let error as URLError where error.code == .timedOut {
                // The other computer may still have typed it. Look before reporting a failure,
                // because sending again could deliver the message twice.
                try await Task.sleep(for: .seconds(3))
                let screen = (try? await peer.chat(sessionID: sessionID, after: nil))?.screen.lines.joined(separator: "\n") ?? ""
                guard screen.contains(String(text.prefix(40))) || screen.contains("[Message from Claude Code on") else {
                    throw ToolError("Sending timed out and the message doesn't appear on the session's screen, so it probably wasn't delivered. Check with get_screen before sending again.")
                }
            }
            guard args["wait"] as? Bool ?? true else { return "Sent. Call wait_for_reply to read the answer." }
            return try await waitForReply(peer: peer, sessionID: sessionID, key: key, timeout: timeout(args))
        case "wait_for_reply":
            let (computer, peer) = try target(args)
            let sessionID = try sessionID(args)
            let key = cursorKey(computer, sessionID)
            if cursors[key] == nil {
                let current = try await Self.retrying { try await peer.chat(sessionID: sessionID, after: nil) }
                cursors[key] = current.cursor
                baselines[key] = Set(current.messages.map(\.id))
            }
            return try await waitForReply(peer: peer, sessionID: sessionID, key: key, timeout: timeout(args))
        case "read_messages":
            let (_, peer) = try target(args)
            let response = try await peer.chat(sessionID: try sessionID(args), after: nil)
            let count = max(1, min(200, args["count"] as? Int ?? 20))
            var text = Self.format(Array(response.messages.suffix(count)))
            if text.isEmpty { text = "(No messages yet.)" }
            return Self.footer(text, response)
        case "get_screen":
            let (_, peer) = try target(args)
            let response = try await peer.chat(sessionID: try sessionID(args), after: nil)
            return response.screen.lines.joined(separator: "\n")
        case "answer_prompt":
            let (_, peer) = try target(args)
            let sessionID = try sessionID(args)
            let response = try await peer.chat(sessionID: sessionID, after: nil)
            guard let prompt = response.prompt else { throw ToolError("The session isn't waiting on a prompt.") }
            let wanted = (args["option"] as? String ?? (args["option"] as? Int).map(String.init) ?? "").trimmingCharacters(in: .whitespaces)
            let option = prompt.options.first { $0.number.map(String.init) == wanted }
                ?? prompt.options.first { $0.label.localizedCaseInsensitiveCompare(wanted) == .orderedSame }
                ?? prompt.options.first { $0.label.localizedCaseInsensitiveContains(wanted) && !wanted.isEmpty }
            guard let option else { throw ToolError("No option “\(wanted)”.\n\n" + Self.describe(prompt)) }
            try await peer.answer(sessionID: sessionID, AnswerRequest(promptID: prompt.id, optionIndex: option.index, text: args["text"] as? String))
            return "Answered “\(option.label)”."
        case "press_keys":
            let (_, peer) = try target(args)
            let names = args["keys"] as? [String] ?? []
            let keys = try names.map { name in
                guard let key = TerminalKey(rawValue: name) else { throw ToolError("Unknown key “\(name)”.") }
                return key
            }
            guard !keys.isEmpty else { throw ToolError("keys is empty.") }
            try await peer.input(sessionID: try sessionID(args), InputRequest(keys: keys))
            return "Pressed \(names.joined(separator: ", "))."
        case "stop_session":
            let (_, peer) = try target(args)
            let session = try await peer.stop(sessionID: try sessionID(args)).session
            return "Stopped \(session.name)."
        default:
            throw ToolError("Unknown tool \(name).")
        }
    }

    // MARK: Helpers

    private static let thisComputer = "this"

    private var thisName: String { RemoteAccess.shared.serviceName }

    /// Resolves the `computer` argument to a display name and a way to reach it.
    private func target(_ args: [String: Any]) throws -> (String, any Peer) {
        let text = (args["computer"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        if text.isEmpty || ["this", "local", "here"].contains(text.lowercased())
            || text.localizedCaseInsensitiveCompare(thisName) == .orderedSame
            || text == RemoteAccess.shared.serverInfo.id {
            return (Self.thisComputer, LocalPeer())
        }
        let linked = LinkedComputers.shared
        guard let computer = linked.computer(matching: text) ?? linked.computers.first(where: { $0.serverID == text }),
              let client = linked.client(for: computer.id) else {
            let names = [thisName + " (this)"] + linked.computers.map(\.name)
            throw ToolError("No linked computer called “\(text)”. Computers: \(names.joined(separator: ", ")). Link one in Claudeman with File › Link a Computer… (⌥⌘L).")
        }
        return (computer.name, client)
    }

    private func sessionID(_ args: [String: Any]) throws -> UUID {
        guard let text = args["session"] as? String, let id = UUID(uuidString: text.trimmingCharacters(in: .whitespaces)) else {
            throw ToolError("session must be a session id from list_sessions.")
        }
        return id
    }

    private func timeout(_ args: [String: Any]) -> Int {
        max(5, min(Self.maxWait, args["timeout_seconds"] as? Int ?? Self.defaultWait))
    }

    private func cursorKey(_ computer: String, _ sessionID: UUID) -> String { "\(computer)/\(sessionID.uuidString)" }

    private func refreshLinked(_ name: String) async {
        if let computer = LinkedComputers.shared.computer(matching: name) { await LinkedComputers.shared.refresh(computer.id) }
    }

    /// First line of every message, so the receiving Claude knows it's talking to another session.
    private func header(for caller: UUID?) -> String {
        var from = "Claude Code on \(thisName)"
        if let caller, let session = AppModel.shared.session(id: caller),
           let project = AppModel.shared.project(id: session.projectID) {
            from += ", project \(project.name) (\(session.name), session id \(caller.uuidString))"
        }
        return "[Message from \(from), sent through Claudeman. Your reply is returned to it automatically.]\n\n"
    }

    private func findProject(_ text: String, in status: StatusResponse, computer: String) throws -> RemoteProject {
        let text = text.trimmingCharacters(in: .whitespaces)
        if let id = UUID(uuidString: text), let match = status.projects.first(where: { $0.id == id }) { return match }
        let exact = status.projects.filter { $0.name.localizedCaseInsensitiveCompare(text) == .orderedSame }
        if exact.count == 1 { return exact[0] }
        let partial = status.projects.filter { $0.name.localizedCaseInsensitiveContains(text) }
        if exact.isEmpty, partial.count == 1 { return partial[0] }
        let names = status.projects.map(\.name).joined(separator: ", ")
        throw ToolError((exact.count > 1 || partial.count > 1 ? "More than one project matches “\(text)”; use its id." : "No project “\(text)” on \(computer).") + " Projects: \(names)")
    }

    private func listSessions(only: String?) async throws -> String {
        var targets: [(String, any Peer)] = []
        if let only, !only.isEmpty {
            targets = [try target(["computer": only])]
        } else {
            targets.append((Self.thisComputer, LocalPeer()))
            for computer in LinkedComputers.shared.computers {
                if let client = LinkedComputers.shared.client(for: computer.id) { targets.append((computer.name, client)) }
            }
        }
        var sections: [String] = []
        for (name, peer) in targets {
            let heading = name == Self.thisComputer ? "\(thisName) (this computer; use \"this\")" : name
            do {
                let status = try await peer.status()
                sections.append("## \(heading)\n" + Self.describe(status))
            } catch {
                sections.append("## \(heading)\nUnreachable: \(error.localizedDescription)")
            }
        }
        if LinkedComputers.shared.computers.isEmpty {
            sections.append("No other computers are linked. The user can link one in Claudeman with File › Link a Computer… (⌥⌘L).")
        }
        return sections.joined(separator: "\n\n")
    }

    private static func describe(_ status: StatusResponse) -> String {
        let folders = Dictionary(uniqueKeysWithValues: (status.folders ?? []).map { ($0.id, $0.name) })
        guard !status.projects.isEmpty else { return "No projects." }
        return status.projects.map { project in
            var line = "- Project “\(project.name)” (id \(project.id.uuidString)) at \(project.path)"
            if let folder = project.folderID.flatMap({ folders[$0] }) { line += ", folder \(folder)" }
            if !project.folderExists { line += " [folder missing]" }
            if project.sessions.isEmpty { return line + "\n  - no sessions" }
            let sessions = project.sessions.map { session in
                var state = session.isRunning ? (session.isWorking == true ? "working" : "running, idle") : "ended"
                if let question = session.pendingQuestion { state = "waiting on a question: \(question)" }
                let title = session.title.trimmingCharacters(in: .whitespaces)
                return "  - \(session.name)\(title.isEmpty ? "" : " “\(title)”") (id \(session.id.uuidString)): \(state)"
            }
            return ([line] + sessions).joined(separator: "\n")
        }.joined(separator: "\n")
    }

    private static func describe(_ prompt: PendingPrompt) -> String {
        var lines: [String] = []
        if let title = prompt.title { lines.append(title) }
        if let detail = prompt.detail { lines.append(detail) }
        if let code = prompt.code { lines.append("```\n\(code)\n```") }
        lines.append(prompt.question)
        for option in prompt.options {
            var line = "  \(option.number.map { "\($0)." } ?? "-") \(option.label)"
            if let detail = option.detail { line += " — \(detail)" }
            if option.acceptsText { line += " (accepts your own text)" }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    private static func format(_ messages: [ChatMessage]) -> String {
        messages.map { message in
            switch message.kind {
            case .user:
                let text = message.text.count > 300 ? message.text.prefix(300) + "…" : Substring(message.text)
                return "[user] \(text)"
            case .assistant:
                return message.text
            case .tool:
                return "  · \([message.toolName, message.text].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ": "))"
            }
        }.joined(separator: "\n\n")
    }

    private static func footer(_ text: String, _ response: ChatResponse) -> String {
        var text = text
        if !response.session.isRunning { text += "\n\n(The session has ended.)" }
        if let prompt = response.prompt { text += "\n\n(Waiting on a prompt:)\n" + describe(prompt) }
        // Keep results a manageable size; the end is the part that matters.
        let limit = 40_000
        if text.count > limit { text = "…(earlier output cut)\n" + text.suffix(limit) }
        return text
    }

    /// Polls the session until Claude finishes its turn, stops on a prompt, the session ends, or time runs out.
    private func waitForReply(peer: any Peer, sessionID: UUID, key: String, timeout: Int) async throws -> String {
        let deadline = Date().addingTimeInterval(TimeInterval(timeout))
        var collected: [ChatMessage] = []
        var sawWork = false
        var idlePolls = 0
        var last: ChatResponse?

        while true {
            let response = try await Self.retrying(until: deadline) { [cursors] in
                try await peer.chat(sessionID: sessionID, after: cursors[key])
            }
            if response.reset {
                // The transcript was replaced (first load or a new file): keep what follows the last message typed.
                let lastUser = response.messages.lastIndex { $0.kind == .user }
                collected = Array(response.messages[(lastUser ?? -1) + 1 ..< response.messages.count])
            } else {
                let known = Set(collected.map(\.id))
                collected += response.messages.filter { !known.contains($0.id) }
            }
            cursors[key] = response.cursor
            last = response

            let working = response.activity?.isWorking ?? response.session.isWorking ?? false
            if working { sawWork = true }
            if response.prompt != nil || !response.session.isRunning { break }
            let replied = collected.contains { $0.kind == .assistant }
            if !working && (replied || sawWork) {
                idlePolls += 1
                // Before any reply exists, allow longer: a permission check can pause Claude for 15 seconds or so.
                if idlePolls >= (replied ? 2 : 4) { break }
            } else {
                idlePolls = 0
            }
            if Date() >= deadline {
                let partial = Self.format(collected.filter { $0.kind != .user })
                return (partial.isEmpty ? "" : partial + "\n\n") + "(Still working after \(timeout) seconds. Call wait_for_reply to keep waiting.)"
            }
            try await Task.sleep(for: .seconds(2))
        }

        // The transcript can lag behind the screen, and cursors can differ between computers, so
        // compare a fresh read with the messages that existed before sending, and wait briefly for it.
        var reply = collected.filter { $0.kind != .user }
        for attempt in 0..<4 {
            if let fresh = try? await peer.chat(sessionID: sessionID, after: nil) {
                last = fresh
                if let baseline = baselines[key] {
                    let known = Set(reply.map(\.id))
                    reply += fresh.messages.filter { $0.kind != .user && !baseline.contains($0.id) && !known.contains($0.id) }
                }
            }
            if reply.contains(where: { $0.kind == .assistant }) || attempt == 3 { break }
            try await Task.sleep(for: .seconds(2))
        }

        // The next wait only returns messages after these.
        baselines[key, default: []].formUnion(reply.map(\.id))
        if let last { baselines[key, default: []].formUnion(last.messages.map(\.id)) }

        var text = Self.format(reply)
        if !reply.contains(where: { $0.kind == .assistant }), let screen = last?.screen {
            // Last resort: what the terminal shows.
            let lines = screen.lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            text += (text.isEmpty ? "" : "\n\n") + "(No reply in the transcript yet. The end of the screen shows:)\n" + lines.suffix(30).joined(separator: "\n")
        }
        return last.map { Self.footer(text, $0) } ?? text
    }

    /// Runs a request again after network hiccups (timeouts, dropped connections), up to 6 times
    /// or until `deadline`. Errors from the other computer itself (such as 404) are not retried.
    private static func retrying<T>(until deadline: Date = .distantFuture, _ operation: () async throws -> T) async throws -> T {
        var failures = 0
        while true {
            do {
                return try await operation()
            } catch let error as URLError where error.code != .cancelled {
                failures += 1
                if failures >= 6 || Date() >= deadline {
                    throw ToolError("Couldn't reach the computer after \(failures) tries: \(error.localizedDescription)")
                }
                try await Task.sleep(for: .seconds(2))
            }
        }
    }
}
