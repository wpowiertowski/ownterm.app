import Foundation

// The SSH protocols of docs/ARCHITECTURE.md, section 6. `BridgeKit` implements them on
// the Go bridge; `SessionCore` uses them and never sees the bridge.

/// How a host is reached: over the device's own network, or through the embedded
/// Tailscale node.
public enum Route: String, Sendable, Codable, Hashable {
    case direct
    case tailnet
}

/// A server's public key, as the server presented it.
public struct HostKey: Hashable, Sendable, Codable {
    /// The key's algorithm, such as `ssh-ed25519`.
    public let type: String
    /// The key in SSH wire format: what `known_hosts` stores in base64.
    public let blob: Data
    /// `SHA256:` and the unpadded base64 digest of `blob`, as OpenSSH prints it.
    public let fingerprint: String

    public init(type: String, blob: Data, fingerprint: String) {
        self.type = type
        self.blob = blob
        self.fingerprint = fingerprint
    }
}

/// A keyboard-interactive challenge: questions the server wants answered, such as a
/// password followed by a one-time code.
public struct InteractiveChallenge: Hashable, Sendable {
    public struct Prompt: Hashable, Sendable {
        public let text: String
        /// False when the answer must not be shown while typed.
        public let echo: Bool

        public init(text: String, echo: Bool) {
            self.text = text
            self.echo = echo
        }
    }

    public let name: String
    public let instruction: String
    public let prompts: [Prompt]

    public init(name: String, instruction: String, prompts: [Prompt]) {
        self.name = name
        self.instruction = instruction
        self.prompts = prompts
    }
}

/// A private key in OpenSSH or PEM format. Milestone M4 replaces it with a key that signs
/// in Swift, so that Secure Enclave keys work and no private key crosses into the bridge.
public struct PrivateKeyFile: Sendable {
    public let pem: String
    public let passphrase: String?

    public init(pem: String, passphrase: String? = nil) {
        self.pem = pem
        self.passphrase = passphrase
    }
}

/// Why a connection could not be made, or ended.
public struct SSHError: Error, Hashable, Sendable, CustomStringConvertible {
    public enum Reason: String, Sendable, Codable {
        /// Nothing answered at the address.
        case unreachable
        /// The server stopped answering during the handshake.
        case timeout
        /// The auth delegate did not accept the host key.
        case hostKeyRejected
        /// The server accepted none of the credentials.
        case authentication
        /// The auth delegate gave up on a question.
        case cancelled
        /// This side closed the connection.
        case closed
        /// Anything else that went wrong while connecting.
        case `protocol`
        /// An established connection ended without this side closing it.
        case connectionLost
        /// A call failed on a connection or channel that is otherwise alive.
        case failed
    }

    public let reason: Reason
    public let message: String

    public init(_ reason: Reason, _ message: String) {
        self.reason = reason
        self.message = message
    }

    public var description: String { "\(reason.rawValue): \(message)" }
}

/// Every decision the SSH layer cannot make alone. The SSH layer trusts no host key and
/// holds no credential: it asks.
///
/// The server decides which of the credential questions are asked, and in which order:
/// keys first, then a keyboard-interactive challenge, then a password, each only if the
/// server takes it. A server that lets the user in with no credential, as Tailscale SSH
/// does, asks none of them.
public protocol SSHAuthDelegate: Sendable {
    /// Whether to go on with a server that presents this key. Asked on every connection.
    func verify(hostKey: HostKey, for endpoint: Endpoint) async -> Bool
    /// The keys to offer, in order. None is a valid answer.
    func privateKeys(for endpoint: Endpoint, user: String) async -> [PrivateKeyFile]
    /// The password. `attempt` counts from 1; a server may ask up to three times.
    /// `nil` gives up on the connection.
    func password(for endpoint: Endpoint, user: String, attempt: Int) async -> String?
    /// One answer for each prompt, or `nil` to give up on the connection.
    func answer(_ challenge: InteractiveChallenge, for endpoint: Endpoint, user: String) async -> [String]?
    /// Text the server sent before authentication. Tailscale SSH sends its check-mode
    /// address this way.
    func show(banner: String, for endpoint: Endpoint) async
}

public protocol SSHConnector: Sendable {
    /// Connects and authenticates. `handshakeTimeout` bounds the dial and each wait for
    /// the server, not the time the delegate takes to answer.
    ///
    /// `hostKeyTypes` are the host key types to accept, most wanted first. A caller that
    /// already stores a key for the host passes that key's type, so that a server with
    /// several keys presents the stored one and not another that would look like a
    /// changed key. Empty means any secure type, Ed25519 first.
    func connect(to endpoint: Endpoint, user: String, route: Route, handshakeTimeout: Duration,
                 hostKeyTypes: [String], auth: any SSHAuthDelegate) async throws(SSHError) -> any SSHSession
}

extension SSHConnector {
    /// Connects to a host with no stored key.
    public func connect(to endpoint: Endpoint, user: String, route: Route, handshakeTimeout: Duration,
                        auth: any SSHAuthDelegate) async throws(SSHError) -> any SSHSession {
        try await connect(to: endpoint, user: user, route: route, handshakeTimeout: handshakeTimeout,
                          hostKeyTypes: [], auth: auth)
    }
}

/// A terminal for a program on the server.
public struct PseudoTerminal: Hashable, Sendable {
    /// The value of `TERM`.
    public var term: String
    public var size: TerminalSize

    public init(term: String = "xterm-256color", size: TerminalSize) {
        self.term = term
        self.size = size
    }
}

/// What to run on a new channel.
public struct ChannelRequest: Hashable, Sendable {
    /// Run by the user's shell. `nil` starts a login shell.
    public var command: String?
    /// Gives the program a terminal. Its error output then arrives with its output.
    public var terminal: PseudoTerminal?
    /// Whether the caller reads `SSHChannel.errorOutput`. When false the channel discards
    /// it, so that a program is never left blocked on error output nobody reads.
    public var readsErrorOutput: Bool

    public init(command: String? = nil, terminal: PseudoTerminal? = nil, readsErrorOutput: Bool = false) {
        self.command = command
        self.terminal = terminal
        self.readsErrorOutput = readsErrorOutput
    }

    public static func shell(_ terminal: PseudoTerminal) -> ChannelRequest {
        ChannelRequest(terminal: terminal)
    }
}

/// How a program on the server ended.
public struct ExitStatus: Hashable, Sendable {
    /// `nil` when a signal ended the program, or the connection ended first.
    public let code: Int?
    /// The signal's name without `SIG`, such as `TERM`.
    public let signal: String?

    public init(code: Int?, signal: String?) {
        self.code = code
        self.signal = signal
    }

    public var succeeded: Bool { code == 0 }
}

/// The outcome of a command run to its end.
public struct CommandResult: Hashable, Sendable {
    public let output: Data
    public let errorOutput: Data
    /// True when either stream was longer than the limit and was cut.
    public let truncated: Bool
    public let status: ExitStatus

    public init(output: Data, errorOutput: Data, truncated: Bool, status: ExitStatus) {
        self.output = output
        self.errorOutput = errorOutput
        self.truncated = truncated
        self.status = status
    }

    /// The output as text, without the final line break.
    public var text: String {
        var text = String(decoding: output, as: UTF8.self)
        if text.hasSuffix("\n") { text.removeLast() }
        return text
    }
}

public protocol SSHSession: Sendable {
    /// The server's identification line, such as `SSH-2.0-OpenSSH_9.6`.
    var serverVersion: String { get }
    /// Yields once, when the connection has ended, and then finishes.
    var disconnected: AsyncStream<SSHError> { get }
    /// Runs a command with no terminal and collects its output, up to `limit` bytes for
    /// each stream. Throws if the command did not end within `timeout`.
    func run(_ command: String, timeout: Duration, limit: Int) async throws(SSHError) -> CommandResult
    func open(_ request: ChannelRequest) async throws(SSHError) -> any SSHChannel
    /// Whether the server answered within `timeout`.
    func ping(timeout: Duration) async -> Bool
    /// Ends the connection. Its channels end with it but are closed separately.
    func close() async
}

extension SSHSession {
    public func run(_ command: String) async throws(SSHError) -> CommandResult {
        try await run(command, timeout: .seconds(15), limit: 1 << 20)
    }
}

/// A program running on the server: a shell or a command.
public protocol SSHChannel: Sendable {
    /// The program's output, in the pieces it arrived in. Each piece is read from the
    /// server only when it is asked for, so a slow reader slows the program down instead
    /// of filling memory. For one consumer only.
    var output: AsyncThrowingStream<Data, any Error> { get }
    /// The program's error output, if the request asked to read it; otherwise empty.
    var errorOutput: AsyncThrowingStream<Data, any Error> { get }
    func write(_ data: Data) async throws(SSHError)
    /// Tells the program that its input has ended.
    func closeInput() async throws(SSHError)
    func resize(_ size: TerminalSize) async throws(SSHError)
    /// How the program ended, or `nil` if it still runs after `timeout`.
    func exitStatus(timeout: Duration) async -> ExitStatus?
    /// Ends the channel. A program that still runs gets a hangup.
    func close() async
}
