import Foundation

public enum RemoteError: LocalizedError {
    case server(String, status: Int)
    case unauthorized(String)
    case badAddress

    public var errorDescription: String? {
        switch self {
        case .server(let message, _): message
        case .unauthorized(let message): message
        case .badAddress: "That address isn't valid."
        }
    }
}

/// HTTP client for a Claudeman computer's remote-control API (Mac or Windows).
public struct RemoteClient: Sendable {
    public let baseURL: URL
    public var token: String?

    public init(baseURL: URL, token: String?) {
        self.baseURL = baseURL
        self.token = token
    }

    /// `http://host:port`, with IPv6 literals bracketed.
    public static func baseURL(host: String, port: UInt16) -> URL? {
        let authority = host.contains(":") ? "[\(host)]" : host
        return URL(string: "http://\(authority):\(port)")
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        // Short, so a stale address is noticed quickly and the app can look for the Mac elsewhere.
        // Slow requests (photo uploads, images) set their own timeout.
        configuration.timeoutIntervalForRequest = 5
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    public func info(timeout: TimeInterval? = nil) async throws -> ServerInfo {
        try await send("GET", RemoteAPI.Path.info, rawBody: nil, contentType: nil, timeout: timeout)
    }

    public func pair(code: String, deviceName: String) async throws -> PairResponse {
        try await send("POST", RemoteAPI.Path.pair, body: PairRequest(code: code, deviceName: deviceName))
    }

    public func status() async throws -> StatusResponse {
        try await send("GET", RemoteAPI.Path.status)
    }

    @discardableResult
    public func startSession(projectID: UUID, mode: RemoteLaunchMode) async throws -> SessionResponse {
        try await send("POST", RemoteAPI.Path.projectSessions(projectID), body: LaunchRequest(mode: mode))
    }

    @discardableResult
    public func restart(sessionID: UUID, mode: RemoteLaunchMode) async throws -> SessionResponse {
        try await send("POST", RemoteAPI.Path.restart(sessionID), body: LaunchRequest(mode: mode))
    }

    @discardableResult
    public func stop(sessionID: UUID) async throws -> SessionResponse {
        try await send("POST", RemoteAPI.Path.stop(sessionID))
    }

    public func close(sessionID: UUID) async throws {
        let _: [String: Bool] = try await send("DELETE", RemoteAPI.Path.session(sessionID))
    }

    @discardableResult
    public func createFolder(name: String, projectIDs: [UUID] = []) async throws -> RemoteFolder {
        try await send("POST", RemoteAPI.Path.folders, body: FolderRequest(name: name, projectIDs: projectIDs))
    }

    @discardableResult
    public func renameFolder(id: UUID, to name: String) async throws -> RemoteFolder {
        try await send("PATCH", RemoteAPI.Path.folder(id), body: FolderRequest(name: name))
    }

    public func deleteFolder(id: UUID) async throws {
        let _: [String: Bool] = try await send("DELETE", RemoteAPI.Path.folder(id))
    }

    public func moveProject(id: UUID, toFolder folderID: UUID?) async throws {
        let _: [String: Bool] = try await send("PUT", RemoteAPI.Path.projectFolder(id), body: MoveProjectRequest(folderID: folderID))
    }

    public func chat(sessionID: UUID, after cursor: Int?) async throws -> ChatResponse {
        var path = RemoteAPI.Path.chat(sessionID)
        if let cursor { path += "?after=\(cursor)" }
        return try await send("GET", path)
    }

    /// Typing a long message can take the computer a while, so this allows 30 seconds.
    public func input(sessionID: UUID, _ input: InputRequest) async throws {
        let _: [String: Bool] = try await send("POST", RemoteAPI.Path.input(sessionID), body: input, timeout: 30)
    }

    public func answer(sessionID: UUID, _ answer: AnswerRequest) async throws {
        let _: [String: Bool] = try await send("POST", RemoteAPI.Path.answer(sessionID), body: answer, timeout: 30)
    }

    /// Raw bytes of an image in the conversation.
    public func imageData(sessionID: UUID, imageID: String) async throws -> Data {
        guard let url = URL(string: RemoteAPI.Path.image(sessionID, imageID), relativeTo: baseURL) else { throw RemoteError.badAddress }
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (data, response) = try await Self.session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw RemoteError.server("Image unavailable.", status: status) }
        return data
    }

    /// Uploads a JPEG and returns its attachment id.
    public func uploadImage(sessionID: UUID, jpeg: Data) async throws -> String {
        let response: AttachmentResponse = try await send(
            "POST", RemoteAPI.Path.attachments(sessionID),
            rawBody: jpeg, contentType: "image/jpeg", timeout: 90
        )
        return response.id
    }

    private func send<Response: Decodable>(_ method: String, _ path: String) async throws -> Response {
        try await send(method, path, body: Optional<ErrorResponse>.none)
    }

    private func send<Body: Encodable, Response: Decodable>(
        _ method: String, _ path: String, body: Body?, timeout: TimeInterval? = nil
    ) async throws -> Response {
        let data = try body.map { try RemoteAPI.makeEncoder().encode($0) }
        return try await send(method, path, rawBody: data, contentType: data == nil ? nil : "application/json", timeout: timeout)
    }

    private func send<Response: Decodable>(
        _ method: String, _ path: String, rawBody: Data?, contentType: String?, timeout: TimeInterval? = nil
    ) async throws -> Response {
        guard let url = URL(string: path, relativeTo: baseURL) else { throw RemoteError.badAddress }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let timeout { request.timeoutInterval = timeout }
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let rawBody {
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
            request.httpBody = rawBody
        }

        let (data, response) = try await Self.session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let message = (try? RemoteAPI.makeDecoder().decode(ErrorResponse.self, from: data))?.error
                ?? HTTPURLResponse.localizedString(forStatusCode: status)
            if status == 401 && path != RemoteAPI.Path.pair { throw RemoteError.unauthorized(message) }
            throw RemoteError.server(message, status: status)
        }
        return try RemoteAPI.makeDecoder().decode(Response.self, from: data)
    }
}
