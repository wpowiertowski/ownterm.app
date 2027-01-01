import COwnTermBridge
import Foundation

// Swift side of spike S1 (docs/ARCHITECTURE.md, Appendix A): the embedded Tailscale node
// and a dial that reads a server's SSH banner. It is deliberately small and is replaced by
// the Transport and SSHConnector implementations once the spike's results are in.
//
// Every bridge call here blocks, some for seconds, so none runs on Swift's cooperative
// thread pool: they run on a concurrent dispatch queue and resume a continuation.

/// What the node made of a network change: its own idea of the interface that carries the
/// default route, before and after it re-read the network.
public struct NetworkChange: Decodable, Sendable, Equatable {
    public let interfaceBefore: String?
    public let interfaceAfter: String?
    let error: String?

    public init(interfaceBefore: String?, interfaceAfter: String?) {
        self.interfaceBefore = interfaceBefore
        self.interfaceAfter = interfaceAfter
        self.error = nil
    }
}

/// State of the embedded Tailscale node, as the bridge reports it.
public struct TailnetStatus: Decodable, Sendable, Equatable {
    public struct Peer: Decodable, Sendable, Equatable, Identifiable {
        /// MagicDNS name without the tailnet suffix.
        public let name: String
        public let dnsName: String
        public let os: String?
        public let online: Bool

        public var id: String { dnsName }
    }

    public let started: Bool
    /// tsnet's backend state: `NoState`, `NeedsLogin`, `NeedsMachineAuth`, `Starting`,
    /// `Running` or `Stopped`.
    public let state: String
    /// Sign-in page to open while `state` is `NeedsLogin`.
    public let authURL: URL?
    public let tailnet: String?
    public let selfName: String?
    public let ips: [String]
    public let keyExpiry: Date?
    public let health: [String]
    public let peers: [Peer]
    public let error: String?

    public var isRunning: Bool { state == "Running" }
    public var needsLogin: Bool { state == "NeedsLogin" }

    public static let stopped = TailnetStatus(
        started: false, state: "Stopped", authURL: nil, tailnet: nil, selfName: nil,
        ips: [], keyExpiry: nil, health: [], peers: [], error: nil)

    public init(started: Bool, state: String, authURL: URL?, tailnet: String?, selfName: String?,
                ips: [String], keyExpiry: Date?, health: [String], peers: [Peer], error: String?) {
        self.started = started
        self.state = state
        self.authURL = authURL
        self.tailnet = tailnet
        self.selfName = selfName
        self.ips = ips
        self.keyExpiry = keyExpiry
        self.health = health
        self.peers = peers
        self.error = error
    }

    private enum CodingKeys: String, CodingKey {
        case started, state, authURL, tailnet, selfName, ips, keyExpiry, health, peers, error
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        started = try container.decode(Bool.self, forKey: .started)
        state = try container.decode(String.self, forKey: .state)
        // An empty or malformed address is the same as none: there is nothing to open.
        authURL = try container.decodeIfPresent(String.self, forKey: .authURL).flatMap(URL.init(string:))
        tailnet = try container.decodeIfPresent(String.self, forKey: .tailnet)
        selfName = try container.decodeIfPresent(String.self, forKey: .selfName)
        ips = try container.decodeIfPresent([String].self, forKey: .ips) ?? []
        keyExpiry = try container.decodeIfPresent(Date.self, forKey: .keyExpiry)
        health = try container.decodeIfPresent([String].self, forKey: .health) ?? []
        peers = try container.decodeIfPresent([Peer].self, forKey: .peers) ?? []
        error = try container.decodeIfPresent(String.self, forKey: .error)
    }
}

/// Result of connecting to a host and reading its SSH identification line.
public struct SSHBannerResult: Decodable, Sendable, Equatable {
    /// For example `SSH-2.0-OpenSSH_9.6p1`. `nil` when the attempt failed.
    public let banner: String?
    public let error: String?
    /// Time to open the connection, and the total including the read, in milliseconds.
    public let dialMillis: Int
    public let totalMillis: Int

    public var succeeded: Bool { banner != nil }
}

/// An error the bridge reported.
public struct BridgeError: Error, Equatable, Sendable, CustomStringConvertible {
    public let message: String
    public var description: String { message }
}

public enum TailnetSpike {
    private static let queue = DispatchQueue(label: "app.ownterm.bridge.spike", attributes: .concurrent)

    /// Starts the node. Returns once it is initialised; `status()` says whether it still
    /// needs a sign-in. Starting a started node does nothing.
    public static func start(stateDirectory: URL, hostname: String) async throws(BridgeError) {
        let directory = stateDirectory.path(percentEncoded: false)
        try await command { ownterm_tailnet_start(directory, hostname) }
    }

    /// Stops the node. Its state stays on disk.
    public static func stop() async throws(BridgeError) {
        try await command { ownterm_tailnet_stop() }
    }

    public static func status() async -> TailnetStatus {
        do {
            return try await decode(TailnetStatus.self) { ownterm_tailnet_status() }
        } catch {
            return TailnetStatus(started: false, state: "NoState", authURL: nil, tailnet: nil, selfName: nil,
                                 ips: [], keyExpiry: nil, health: [], peers: [], error: error.message)
        }
    }

    /// Asks for a new sign-in page; `status().authURL` then carries it.
    public static func login() async throws(BridgeError) {
        try await command { ownterm_tailnet_login() }
    }

    public static func logout() async throws(BridgeError) {
        try await command { ownterm_tailnet_logout() }
    }

    /// Makes the node reopen its sockets and nothing more.
    public static func rebind() async throws(BridgeError) {
        try await command { ownterm_tailnet_rebind() }
    }

    /// Tells the node that the device's network may have changed. `interface` is the one
    /// that now carries the default route, as `NWPathMonitor` names it, or nil if unknown.
    /// Call on every new network path and when the app returns to the foreground.
    public static func networkChanged(interface: String?) async throws(BridgeError) -> NetworkChange {
        let name = interface ?? ""
        let change = try await decode(NetworkChange.self) { ownterm_tailnet_network_changed(name) }
        if let message = change.error, !message.isEmpty { throw BridgeError(message: message) }
        return change
    }

    /// Connects to `address` (`host` or `host:port`, port 22 by default) and reads the SSH
    /// identification line, through the tailnet node or over the device's own network.
    public static func sshBanner(address: String, viaTailnet: Bool, timeout: Duration = .seconds(10)) async -> SSHBannerResult {
        let millis = Int32(clamping: timeout.components.seconds * 1000)
        do {
            return try await decode(SSHBannerResult.self) {
                ownterm_ssh_banner(address, viaTailnet ? 1 : 0, millis)
            }
        } catch {
            return SSHBannerResult(banner: nil, error: error.message, dialMillis: 0, totalMillis: 0)
        }
    }

    // MARK: - Calling the bridge

    private struct ErrorOnly: Decodable { let error: String? }

    private static func command(_ call: @escaping @Sendable () -> UnsafeMutablePointer<CChar>?) async throws(BridgeError) {
        let reply = try await decode(ErrorOnly.self, call)
        if let message = reply.error, !message.isEmpty { throw BridgeError(message: message) }
    }

    /// Runs a bridge call off the cooperative pool and decodes the JSON document it returns.
    private static func decode<T: Decodable & Sendable>(
        _ type: T.Type, _ call: @escaping @Sendable () -> UnsafeMutablePointer<CChar>?
    ) async throws(BridgeError) -> T {
        let result: Result<T, BridgeError> = await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: parse(type, call()))
            }
        }
        return try result.get()
    }

    static func parse<T: Decodable>(_ type: T.Type, _ pointer: UnsafeMutablePointer<CChar>?) -> Result<T, BridgeError> {
        guard let pointer else { return .failure(BridgeError(message: "the bridge returned nothing")) }
        defer { ownterm_bridge_free(pointer) }
        let data = Data(bytes: pointer, count: strlen(pointer))
        return parse(type, data)
    }

    static func parse<T: Decodable>(_ type: T.Type, _ data: Data) -> Result<T, BridgeError> {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            // Go writes RFC 3339 with up to nanosecond precision.
            let text = try decoder.singleValueContainer().decode(String.self)
            let strategies: [Date.ISO8601FormatStyle] = [.iso8601.year().month().day().time(includingFractionalSeconds: true).timeZone(separator: .omitted),
                                                         .iso8601]
            for strategy in strategies {
                if let date = try? Date(text, strategy: strategy) { return date }
            }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not an RFC 3339 date: \(text)"))
        }
        do {
            return .success(try decoder.decode(type, from: data))
        } catch {
            return .failure(BridgeError(message: "unreadable reply from the bridge: \(error)"))
        }
    }
}
