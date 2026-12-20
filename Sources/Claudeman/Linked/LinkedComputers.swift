import ClaudemanKit
import Foundation

/// Another computer running Claudeman (Mac or Windows) that this Mac has paired with,
/// so its projects can be used from here and Claude sessions here can talk to its sessions.
struct LinkedComputer: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    var host: String
    var port: UInt16
    /// Other addresses it has reported (local network, Tailscale), tried when `host` stops answering.
    var knownHosts: [String]?
    /// Its stable id, checked before trusting a new address with our token.
    var serverID: String?
    var linkedAt = Date()

    var address: String { "\(host):\(port)" }
}

enum LinkError: LocalizedError {
    case badAddress
    case isThisMac
    case unsupportedVersion
    case alreadyLinked(String)

    var errorDescription: String? {
        switch self {
        case .badAddress: "That address isn't valid."
        case .isThisMac: "That's this Mac. Link a different computer."
        case .unsupportedVersion: "That computer runs a different version of Claudeman. Update both apps."
        case .alreadyLinked(let name): "\(name) is already linked."
        }
    }
}

/// Linked computers, their bearer tokens and their latest status.
///
/// Tokens are kept in a file only this user can read, next to the project list. The Keychain is
/// not used because ad-hoc signed builds would ask for the login password after every rebuild.
@MainActor
final class LinkedComputers: ObservableObject {
    static let shared = LinkedComputers()

    @Published private(set) var computers: [LinkedComputer] = []
    @Published private(set) var statuses: [UUID: StatusResponse] = [:]
    @Published private(set) var errors: [UUID: String] = [:]

    private var tokens: [UUID: String] = [:]
    private var reconnecting: Set<UUID> = []
    private var lastReconnect: [UUID: Date] = [:]
    private var polling: Task<Void, Never>?
    private let storeURL = AppModel.supportDirectory.appendingPathComponent("linked-computers.json")

    private struct Stored: Codable {
        var computers: [LinkedComputer]
        var tokens: [UUID: String]
    }

    private init() {
        load()
    }

    // MARK: Lookup

    func computer(id: UUID) -> LinkedComputer? {
        computers.first { $0.id == id }
    }

    /// Finds a linked computer by id or (case-insensitive) name.
    func computer(matching text: String) -> LinkedComputer? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if let id = UUID(uuidString: trimmed), let match = computer(id: id) { return match }
        return computers.first { Self.sameName($0.name, trimmed) }
    }

    /// Names match ignoring case and apostrophe style: macOS names use ’, people type '.
    static func sameName(_ a: String, _ b: String) -> Bool {
        func normalized(_ s: String) -> String {
            s.replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "‘", with: "'")
                .trimmingCharacters(in: .whitespaces)
        }
        return normalized(a).localizedCaseInsensitiveCompare(normalized(b)) == .orderedSame
    }

    /// The linked computer and project with this project id, if any computer reported it.
    func remoteProject(id: UUID) -> (computer: LinkedComputer, project: RemoteProject)? {
        for computer in computers {
            if let project = statuses[computer.id]?.projects.first(where: { $0.id == id }) {
                return (computer, project)
            }
        }
        return nil
    }

    func client(for id: UUID) -> RemoteClient? {
        guard let computer = computer(id: id),
              let url = RemoteClient.baseURL(host: computer.host, port: computer.port) else { return nil }
        return RemoteClient(baseURL: url, token: tokens[id])
    }

    // MARK: Linking

    /// Pairs with the computer at `host:port` using the 6-digit code it shows.
    @discardableResult
    func link(host: String, port: UInt16, code: String) async throws -> LinkedComputer {
        let host = host.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty, let url = RemoteClient.baseURL(host: host, port: port) else { throw LinkError.badAddress }
        let info = try await RemoteClient(baseURL: url, token: nil).info(timeout: 5)
        guard info.apiVersion == RemoteAPI.version else { throw LinkError.unsupportedVersion }
        if let id = info.id, id == RemoteAccess.shared.serverInfo.id { throw LinkError.isThisMac }
        if let existing = computers.first(where: { info.id != nil && $0.serverID == info.id }) {
            throw LinkError.alreadyLinked(existing.name)
        }

        let deviceName = Host.current().localizedName ?? "Mac"
        let response = try await RemoteClient(baseURL: url, token: nil).pair(code: code, deviceName: deviceName)
        var computer = LinkedComputer(name: response.server.name, host: host, port: port)
        apply(response.server, to: &computer)
        computers.append(computer)
        tokens[computer.id] = response.token
        save()
        await refresh(computer.id)
        startPolling()
        return computer
    }

    func unlink(_ id: UUID) {
        computers.removeAll { $0.id == id }
        tokens[id] = nil
        statuses[id] = nil
        errors[id] = nil
        save()
    }

    // MARK: Status

    /// Polls every linked computer while the app runs.
    func startPolling() {
        guard polling == nil else { return }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshAll()
                try? await Task.sleep(for: .seconds(4))
            }
        }
    }

    func refreshAll() async {
        await withTaskGroup(of: Void.self) { group in
            for computer in computers {
                group.addTask { await self.refresh(computer.id) }
            }
        }
    }

    func refresh(_ id: UUID) async {
        guard let client = client(for: id) else { return }
        do {
            let status = try await client.status()
            statuses[id] = status
            errors[id] = nil
            learn(status.server, about: id)
        } catch RemoteError.unauthorized {
            errors[id] = "This Mac was removed on \(computer(id: id)?.name ?? "the computer"). Unlink it and link again."
        } catch is CancellationError {
        } catch {
            errors[id] = error.localizedDescription
            if await reconnect(id) { await refresh(id) }
        }
    }

    private func learn(_ server: ServerInfo, about id: UUID) {
        guard let index = computers.firstIndex(where: { $0.id == id }) else { return }
        var computer = computers[index]
        apply(server, to: &computer)
        if computer != computers[index] {
            computers[index] = computer
            save()
        }
    }

    private func apply(_ server: ServerInfo, to computer: inout LinkedComputer) {
        computer.name = server.name
        if let id = server.id { computer.serverID = id }
        if let addresses = server.addresses, !addresses.isEmpty { computer.knownHosts = addresses }
        if let port = server.port { computer.port = port }
    }

    /// Tries every address the computer has reported, plus Bonjour, and switches to the first that
    /// accepts our token. Each candidate's id is checked before the token is sent there.
    private func reconnect(_ id: UUID) async -> Bool {
        guard let current = computer(id: id), let token = tokens[id], !reconnecting.contains(id),
              Date().timeIntervalSince(lastReconnect[id] ?? .distantPast) > 15 else { return false }
        reconnecting.insert(id)
        lastReconnect[id] = Date()
        defer { reconnecting.remove(id) }

        var candidates = (current.knownHosts ?? []).map { ($0, current.port) }
        if let found = await Discovery.find(named: current.name) { candidates.append(found) }
        candidates = candidates.filter { $0.0 != current.host || $0.1 != current.port }

        let serverID = current.serverID
        let name = current.name
        let winner: (host: String, port: UInt16)? = await withTaskGroup(of: (host: String, port: UInt16)?.self) { group in
            for (host, port) in candidates {
                group.addTask {
                    guard let url = RemoteClient.baseURL(host: host, port: port),
                          let info = try? await RemoteClient(baseURL: url, token: nil).info(timeout: 3),
                          serverID != nil ? info.id == serverID : info.name == name,
                          (try? await RemoteClient(baseURL: url, token: token).status()) != nil else { return nil }
                    return (host, port)
                }
            }
            for await result in group {
                if let result {
                    group.cancelAll()
                    return result
                }
            }
            return nil
        }
        guard let winner, let index = computers.firstIndex(where: { $0.id == id }) else { return false }
        computers[index].host = winner.host
        computers[index].port = winner.port
        save()
        return true
    }

    // MARK: Persistence

    private func load() {
        guard let data = try? Data(contentsOf: storeURL),
              let stored = try? RemoteAPI.makeDecoder().decode(Stored.self, from: data) else { return }
        computers = stored.computers
        tokens = stored.tokens
    }

    private func save() {
        let encoder = RemoteAPI.makeEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(Stored(computers: computers, tokens: tokens)) else { return }
        try? data.write(to: storeURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storeURL.path)
    }
}
