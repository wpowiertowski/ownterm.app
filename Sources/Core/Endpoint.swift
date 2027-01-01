/// A host and port to connect to. The host is a DNS name, a MagicDNS name or an IP literal.
public struct Endpoint: Hashable, Sendable, Codable, CustomStringConvertible {
    public static let defaultSSHPort: UInt16 = 22

    public var host: String
    public var port: UInt16

    public init(host: String, port: UInt16 = Endpoint.defaultSSHPort) {
        self.host = host
        self.port = port
    }

    /// `host:port`, with IPv6 literals in brackets.
    public var description: String {
        host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }
}
