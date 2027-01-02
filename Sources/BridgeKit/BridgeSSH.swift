import COwnTermBridge
import Core
import Foundation

// `SSHConnector`, `SSHSession` and `SSHChannel` on the Go bridge (docs/ARCHITECTURE.md,
// sections 4.2 and 6).
//
// Every bridge call blocks, some for as long as a connection lives, so none runs on
// Swift's cooperative thread pool. Each kind of call has its own serial dispatch queue:
// one thread at most waits in each, and calls of one kind keep their order.

/// Connects through the Go bridge.
public struct BridgeSSHConnector: SSHConnector {
    public init() {}

    /// The signature algorithms that go with host key types. An RSA key signs with
    /// SHA-2, never with SHA-1, whose algorithm shares the key type's name.
    static func algorithms(for hostKeyTypes: [String]) -> [String] {
        hostKeyTypes.flatMap { $0 == "ssh-rsa" ? ["rsa-sha2-512", "rsa-sha2-256"] : [$0] }
    }

    public func connect(to endpoint: Endpoint, user: String, route: Route, handshakeTimeout: Duration,
                        hostKeyTypes: [String], auth: any SSHAuthDelegate) async throws(SSHError) -> any SSHSession {
        struct Request: Encodable {
            let address: String
            let user: String
            let viaTailnet: Bool
            let handshakeTimeoutMillis: Int
            let hostKeyAlgorithms: [String]
        }
        let request = Request(address: endpoint.description, user: user, viaTailnet: route == .tailnet,
                              handshakeTimeoutMillis: max(1, handshakeTimeout.milliseconds),
                              hostKeyAlgorithms: Self.algorithms(for: hostKeyTypes))
        let calls = DispatchQueue(label: "app.ownterm.bridge.ssh.calls")
        let started = await BridgeCall.decode(BridgeCall.Identifier.self, on: calls) { [json = BridgeCall.encode(request)] in
            ownterm_ssh_connect(json)
        }
        let id: Int64
        switch started {
        case .success(let reply) where reply.error == nil && reply.id != nil: id = reply.id!
        case .success(let reply): throw SSHError(.failed, reply.error ?? "the bridge returned no connection")
        case .failure(let error): throw SSHError(.failed, error.message)
        }

        let events = BridgeSSHEvents(connection: id)
        // From here on the connection exists in the bridge and has to be released.
        do throws(SSHError) {
            while true {
                let event = await events.next()
                switch event.type {
                case "hostKey":
                    let key = HostKey(type: event.keyType ?? "", blob: event.key ?? Data(), fingerprint: event.fingerprint ?? "")
                    let accepted = await auth.verify(hostKey: key, for: endpoint)
                    await events.reply(BridgeSSHEvents.Reply(accept: accepted))
                case "publicKeys":
                    let keys = await auth.privateKeys(for: endpoint, user: user)
                    await events.reply(BridgeSSHEvents.Reply(keys: keys.map { .init(pem: $0.pem, passphrase: $0.passphrase) }))
                case "password":
                    if let password = await auth.password(for: endpoint, user: user, attempt: event.attempt ?? 1) {
                        await events.reply(BridgeSSHEvents.Reply(password: password))
                    } else {
                        await events.reply(BridgeSSHEvents.Reply(cancel: true))
                    }
                case "interactive":
                    let challenge = InteractiveChallenge(
                        name: event.name ?? "", instruction: event.instruction ?? "",
                        prompts: (event.prompts ?? []).map { .init(text: $0.text, echo: $0.echo) })
                    if let answers = await auth.answer(challenge, for: endpoint, user: user) {
                        await events.reply(BridgeSSHEvents.Reply(answers: answers))
                    } else {
                        await events.reply(BridgeSSHEvents.Reply(cancel: true))
                    }
                case "banner":
                    await auth.show(banner: event.message ?? "", for: endpoint)
                case "connected":
                    return BridgeSSHSession(id: id, serverVersion: event.serverVersion ?? "", events: events, calls: calls)
                case "failed", "disconnected":
                    throw event.sshError
                default:
                    // "closed", or an event this version does not know.
                    throw SSHError(.protocol, "the connection ended with \(event.type)")
                }
            }
        } catch {
            ownterm_ssh_close(id)
            throw error
        }
    }
}

/// Reads one connection's events and answers its questions.
final class BridgeSSHEvents: Sendable {
    struct Event: Decodable, Sendable {
        struct Prompt: Decodable, Sendable {
            let text: String
            let echo: Bool
        }

        let type: String
        let keyType: String?
        let key: Data?
        let fingerprint: String?
        let message: String?
        let attempt: Int?
        let name: String?
        let instruction: String?
        let prompts: [Prompt]?
        let serverVersion: String?
        let reason: String?
        let error: String?

        static func ended(_ message: String) -> Event {
            Event(type: "closed", keyType: nil, key: nil, fingerprint: nil, message: nil, attempt: nil, name: nil,
                  instruction: nil, prompts: nil, serverVersion: nil, reason: nil, error: message)
        }

        var sshError: SSHError {
            SSHError(reason.flatMap(SSHError.Reason.init(rawValue:)) ?? .protocol, error ?? type)
        }
    }

    struct Reply: Encodable, Sendable {
        struct Key: Encodable, Sendable {
            let pem: String
            let passphrase: String?
        }

        var cancel: Bool?
        var accept: Bool?
        var keys: [Key]?
        var password: String?
        var answers: [String]?
    }

    private let connection: Int64
    /// The thread that waits for the next event, for as long as the connection lives.
    private let waiting: DispatchQueue
    private let replies: DispatchQueue

    init(connection: Int64) {
        self.connection = connection
        waiting = DispatchQueue(label: "app.ownterm.bridge.ssh.events")
        replies = DispatchQueue(label: "app.ownterm.bridge.ssh.replies")
    }

    func next() async -> Event {
        let result = await BridgeCall.decode(Event.self, on: waiting) { [connection] in ownterm_ssh_next_event(connection) }
        switch result {
        case .success(let event): return event
        case .failure(let error): return .ended(error.message)
        }
    }

    /// Answers the pending question. If the bridge refuses the answer, the conversation's
    /// next event says how it ended, so the refusal itself needs no handling here.
    func reply(_ reply: Reply) async {
        _ = await BridgeCall.decode(BridgeCall.ErrorOnly.self, on: replies) { [connection, json = BridgeCall.encode(reply)] in
            ownterm_ssh_reply(connection, json)
        }
    }
}

final class BridgeSSHSession: SSHSession, Sendable {
    let serverVersion: String
    let disconnected: AsyncStream<SSHError>

    private let id: Int64
    private let calls: DispatchQueue

    init(id: Int64, serverVersion: String, events: BridgeSSHEvents, calls: DispatchQueue) {
        self.id = id
        self.serverVersion = serverVersion
        self.calls = calls
        // After "connected" the conversation has one event left: how the connection ended.
        // The task holds the event reader, not the session, so that dropping the last
        // reference to the session still releases the connection.
        let (stream, continuation) = AsyncStream.makeStream(of: SSHError.self, bufferingPolicy: .bufferingNewest(1))
        disconnected = stream
        Task.detached {
            var event = await events.next()
            while event.type != "disconnected" && event.type != "closed" && event.type != "failed" {
                event = await events.next()
            }
            continuation.yield(event.type == "closed" ? SSHError(.closed, "closed") : event.sshError)
            continuation.finish()
        }
    }

    deinit {
        ownterm_ssh_close(id)
    }

    func run(_ command: String, timeout: Duration, limit: Int) async throws(SSHError) -> CommandResult {
        struct Reply: Decodable, Sendable {
            let output: Data?
            let errorOutput: Data?
            let truncated: Bool?
            let exited: Bool?
            let exitStatus: Int?
            let signal: String?
            let error: String?
        }
        let millis = Int32(clamping: max(1, timeout.milliseconds))
        let maxBytes = Int32(clamping: max(1, limit))
        // Not on `calls`: a command may take seconds, and a ping must not wait behind it.
        let queue = DispatchQueue(label: "app.ownterm.bridge.ssh.run")
        let result = await BridgeCall.decode(Reply.self, on: queue) { [id] in
            ownterm_ssh_run(id, command, millis, maxBytes)
        }
        let reply: Reply
        switch result {
        case .success(let decoded): reply = decoded
        case .failure(let error): throw SSHError(.failed, error.message)
        }
        if let message = reply.error, !message.isEmpty { throw SSHError(.failed, message) }
        guard reply.exited == true else { throw SSHError(.timeout, "the command did not end in time") }
        return CommandResult(output: reply.output ?? Data(), errorOutput: reply.errorOutput ?? Data(),
                             truncated: reply.truncated ?? false,
                             status: ExitStatus(code: reply.exitStatus, signal: reply.signal))
    }

    func open(_ request: ChannelRequest) async throws(SSHError) -> any SSHChannel {
        struct Terminal: Encodable {
            let term: String
            let columns: Int
            let rows: Int
        }
        struct Request: Encodable {
            let command: String?
            let pty: Terminal?
        }
        let body = Request(command: request.command,
                           pty: request.terminal.map { Terminal(term: $0.term, columns: $0.size.columns, rows: $0.size.rows) })
        let result = await BridgeCall.decode(BridgeCall.Identifier.self, on: calls) { [id, json = BridgeCall.encode(body)] in
            ownterm_ssh_channel_open(id, json)
        }
        switch result {
        case .success(let reply):
            if let channel = reply.id, reply.error == nil {
                return BridgeSSHChannel(id: channel, readsErrorOutput: request.readsErrorOutput)
            }
            throw SSHError(.failed, reply.error ?? "the bridge returned no channel")
        case .failure(let error):
            throw SSHError(.failed, error.message)
        }
    }

    func ping(timeout: Duration) async -> Bool {
        let millis = Int32(clamping: max(1, timeout.milliseconds))
        let queue = DispatchQueue(label: "app.ownterm.bridge.ssh.ping")
        let result = await BridgeCall.decode(BridgeCall.ErrorOnly.self, on: queue) { [id] in ownterm_ssh_ping(id, millis) }
        if case .success(let reply) = result { return reply.error == nil || reply.error == "" }
        return false
    }

    func close() async {
        await BridgeCall.run(on: calls) { [id] in ownterm_ssh_close(id) }
    }
}

final class BridgeSSHChannel: SSHChannel, Sendable {
    let output: AsyncThrowingStream<Data, any Error>
    let errorOutput: AsyncThrowingStream<Data, any Error>

    private let id: Int64
    /// Writes, resizes and the end of input, in the order they were asked for.
    private let controls: DispatchQueue
    private let closed: Flag

    init(id: Int64, readsErrorOutput: Bool) {
        self.id = id
        controls = DispatchQueue(label: "app.ownterm.bridge.ssh.channel.controls")
        let closed = Flag()
        self.closed = closed

        let outputReader = StreamReader(channel: id, stream: 0, closed: closed)
        output = AsyncThrowingStream(unfolding: { try await outputReader.next() })
        let errorReader = StreamReader(channel: id, stream: 1, closed: closed)
        if readsErrorOutput {
            errorOutput = AsyncThrowingStream(unfolding: { try await errorReader.next() })
        } else {
            errorOutput = AsyncThrowingStream { $0.finish() }
            // Read and dropped, so that the program is never blocked on it.
            Task.detached { while (try? await errorReader.next()) != nil {} }
        }
    }

    deinit {
        closed.set()
        ownterm_ssh_channel_close(id)
    }

    func write(_ data: Data) async throws(SSHError) {
        guard !data.isEmpty else { return }
        try await control { [id] in
            data.withUnsafeBytes { bytes in
                // The bridge only reads the bytes; its C signature has no `const`.
                ownterm_ssh_channel_write(id, UnsafeMutableRawPointer(mutating: bytes.baseAddress), Int32(clamping: bytes.count))
            }
        }
    }

    func closeInput() async throws(SSHError) {
        try await control { [id] in ownterm_ssh_channel_close_input(id) }
    }

    func resize(_ size: TerminalSize) async throws(SSHError) {
        let columns = Int32(clamping: size.columns), rows = Int32(clamping: size.rows)
        try await control { [id] in ownterm_ssh_channel_resize(id, columns, rows) }
    }

    func exitStatus(timeout: Duration) async -> ExitStatus? {
        struct Reply: Decodable, Sendable {
            let exited: Bool?
            let exitStatus: Int?
            let signal: String?
        }
        let millis = Int32(clamping: max(1, timeout.milliseconds))
        let queue = DispatchQueue(label: "app.ownterm.bridge.ssh.channel.wait")
        let result = await BridgeCall.decode(Reply.self, on: queue) { [id] in ownterm_ssh_channel_wait(id, millis) }
        guard case .success(let reply) = result, reply.exited == true else { return nil }
        return ExitStatus(code: reply.exitStatus, signal: reply.signal)
    }

    func close() async {
        closed.set()
        await BridgeCall.run(on: controls) { [id] in ownterm_ssh_channel_close(id) }
    }

    private func control(_ call: @escaping @Sendable () -> UnsafeMutablePointer<CChar>?) async throws(SSHError) {
        let result = await BridgeCall.decode(BridgeCall.ErrorOnly.self, on: controls, call)
        switch result {
        case .success(let reply):
            if let message = reply.error, !message.isEmpty { throw SSHError(.failed, message) }
        case .failure(let error):
            throw SSHError(.failed, error.message)
        }
    }
}

/// Reads one stream of a channel, one piece for each call. The read waits in the bridge
/// until the server has sent something, on this reader's own thread.
private final class StreamReader: @unchecked Sendable {
    private static let capacity = 64 * 1024

    private let channel: Int64
    private let stream: Int32
    private let closed: Flag
    private let queue: DispatchQueue
    /// Used only on `queue`.
    private let buffer: UnsafeMutableRawPointer

    init(channel: Int64, stream: Int32, closed: Flag) {
        self.channel = channel
        self.stream = stream
        self.closed = closed
        queue = DispatchQueue(label: "app.ownterm.bridge.ssh.channel.read")
        buffer = .allocate(byteCount: Self.capacity, alignment: 1)
    }

    deinit {
        buffer.deallocate()
    }

    /// The next piece, or `nil` at the end of the stream.
    func next() async throws -> Data? {
        let piece: Result<Data?, SSHError> = await withCheckedContinuation { continuation in
            queue.async { [self] in
                let count = ownterm_ssh_channel_read(channel, stream, buffer, Int32(Self.capacity))
                if count > 0 {
                    continuation.resume(returning: .success(Data(bytes: buffer, count: Int(count))))
                } else if count == 0 || closed.isSet {
                    // A channel this side closed ends quietly.
                    continuation.resume(returning: .success(nil))
                } else {
                    continuation.resume(returning: .failure(SSHError(.connectionLost, "reading from the channel failed")))
                }
            }
        }
        return try piece.get()
    }
}

/// A flag that is set once, from any thread.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

extension Duration {
    /// Whole milliseconds, within the range of `Int`.
    var milliseconds: Int {
        let (seconds, attoseconds) = components
        let (product, overflow) = seconds.multipliedReportingOverflow(by: 1000)
        if overflow { return seconds < 0 ? .min : .max }
        return Int(clamping: product + attoseconds / 1_000_000_000_000_000)
    }
}

/// A new key pair, as the bridge made it.
public struct GeneratedSSHKey: Sendable, Codable, Equatable {
    /// The private key in OpenSSH format, with no passphrase.
    public let pem: String
    /// The line to add to a server's `authorized_keys`.
    public let authorizedKey: String
    public let fingerprint: String

    public var file: PrivateKeyFile { PrivateKeyFile(pem: pem) }
}

extension BridgeSSHConnector {
    /// Makes an Ed25519 key pair. For the M1 test screen: from milestone M4 the app makes
    /// and holds its keys in `CredentialKit`.
    public static func generateKey(comment: String) throws(BridgeError) -> GeneratedSSHKey {
        struct Reply: Decodable {
            let pem: String?
            let authorizedKey: String?
            let fingerprint: String?
            let error: String?
        }
        let reply = try BridgeCall.parse(Reply.self, ownterm_ssh_generate_key(comment)).get()
        guard let pem = reply.pem, let line = reply.authorizedKey, let fingerprint = reply.fingerprint else {
            throw BridgeError(message: reply.error ?? "the bridge returned no key")
        }
        return GeneratedSSHKey(pem: pem, authorizedKey: line, fingerprint: fingerprint)
    }
}
