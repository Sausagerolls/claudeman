import Foundation
import Combine
import Network

/// A Claudeman computer (Mac or Windows) advertising itself over Bonjour on the local network.
public struct DiscoveredComputer: Identifiable, Hashable, Sendable {
    public let name: String
    public let endpoint: NWEndpoint

    public var id: String { name }
}

/// Browses for `_claudeman._tcp` services and resolves them to an IPv4 host and port.
@MainActor
public final class Discovery: ObservableObject {
    @Published public private(set) var computers: [DiscoveredComputer] = []
    @Published public private(set) var problem: String?

    private var browser: NWBrowser?

    public init() {}

    public func start() {
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjour(type: RemoteAPI.bonjourType, domain: nil), using: .tcp)
        browser.browseResultsChangedHandler = { results, _ in
            let found = results.compactMap { result -> DiscoveredComputer? in
                guard case let .service(name, _, _, _) = result.endpoint else { return nil }
                return DiscoveredComputer(name: name, endpoint: result.endpoint)
            }
            Task { @MainActor in
                self.computers = Array(Set(found)).sorted { $0.name < $1.name }
            }
        }
        browser.stateUpdateHandler = { state in
            Task { @MainActor in
                switch state {
                case .failed(let error), .waiting(let error):
                    self.problem = "Can't search the local network (\(error.localizedDescription)). Check that Claudeman is allowed to use the local network."
                default:
                    self.problem = nil
                }
            }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    public func stop() {
        browser?.cancel()
        browser = nil
    }

    /// One-shot search for a computer by its Bonjour name, used to find it again after its address changed.
    public static func find(named name: String, timeout: TimeInterval = 2.5) async -> (String, UInt16)? {
        let endpoint: NWEndpoint? = await withCheckedContinuation { continuation in
            let browser = NWBrowser(for: .bonjour(type: RemoteAPI.bonjourType, domain: nil), using: .tcp)
            let resumed = ResumeOnce()
            browser.browseResultsChangedHandler = { results, _ in
                let match = results.first { result in
                    if case let .service(found, _, _, _) = result.endpoint { return found == name }
                    return false
                }
                if let match, resumed.claim() {
                    browser.cancel()
                    continuation.resume(returning: match.endpoint)
                }
            }
            browser.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                browser.cancel()
                if resumed.claim() { continuation.resume(returning: nil) }
            }
        }
        guard let endpoint else { return nil }
        return await resolve(DiscoveredComputer(name: name, endpoint: endpoint)).map { ($0.host, $0.port) }
    }

    /// Connects briefly to the service to learn its address, then disconnects.
    public static func resolve(_ computer: DiscoveredComputer) async -> (host: String, port: UInt16)? {
        let parameters = NWParameters.tcp
        if let ip = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ip.version = .v4
        }
        let connection = NWConnection(to: computer.endpoint, using: parameters)

        return await withCheckedContinuation { continuation in
            let resumed = ResumeOnce()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    var resolved: (String, UInt16)?
                    if case let .hostPort(host, port) = connection.currentPath?.remoteEndpoint {
                        var text = "\(host)"
                        if let percent = text.firstIndex(of: "%") { text = String(text[..<percent]) }
                        resolved = (text, port.rawValue)
                    }
                    connection.cancel()
                    if resumed.claim() { continuation.resume(returning: resolved) }
                case .failed, .cancelled:
                    if resumed.claim() { continuation.resume(returning: nil) }
                default:
                    break
                }
            }
            connection.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + 6) {
                connection.cancel()
                if resumed.claim() { continuation.resume(returning: nil) }
            }
        }
    }
}

private final class ResumeOnce: @unchecked Sendable {
    private var done = false
    private let lock = NSLock()

    func claim() -> Bool {
        lock.withLock {
            defer { done = true }
            return !done
        }
    }
}
