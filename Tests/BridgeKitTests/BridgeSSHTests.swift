import Core
import Foundation
import Testing
@testable import BridgeKit

// The SSH client through the whole stack: Swift, the C API, Go, and the sshd containers of
// Tests/Servers. The conversation itself is tested in Go (Bridge/internal/bridge), where a
// server inside the test process covers what the containers do not offer.

/// Plays the app's part: answers from a script and records what it was asked.
final class ScriptedAuth: SSHAuthDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let acceptHostKey: Bool
    private let keys: [PrivateKeyFile]
    private let passwords: [String]
    private var seenHostKeys: [HostKey] = []
    private var seenAttempts: [Int] = []
    private var askedForKeys = 0

    init(acceptHostKey: Bool = true, keys: [PrivateKeyFile] = [], passwords: [String] = []) {
        self.acceptHostKey = acceptHostKey
        self.keys = keys
        self.passwords = passwords
    }

    var hostKeys: [HostKey] { lock.withLock { seenHostKeys } }
    var passwordAttempts: [Int] { lock.withLock { seenAttempts } }
    var keyQuestions: Int { lock.withLock { askedForKeys } }

    func verify(hostKey: HostKey, for endpoint: Endpoint) async -> Bool {
        lock.withLock { seenHostKeys.append(hostKey) }
        return acceptHostKey
    }

    func privateKeys(for endpoint: Endpoint, user: String) async -> [PrivateKeyFile] {
        lock.withLock { askedForKeys += 1 }
        return keys
    }

    func password(for endpoint: Endpoint, user: String, attempt: Int) async -> String? {
        lock.withLock { seenAttempts.append(attempt) }
        return attempt <= passwords.count ? passwords[attempt - 1] : nil
    }

    func answer(_ challenge: InteractiveChallenge, for endpoint: Endpoint, user: String) async -> [String]? { nil }
    func show(banner: String, for endpoint: Endpoint) async {}
}

/// One of the test servers and its account.
struct TestServer {
    let endpoint: Endpoint
    let user: String
    let password: String
    let key: PrivateKeyFile

    init(_ name: String = "OWNTERM_TEST_SSH_TMUX") throws {
        let servers = try TestServers.load()
        let address = try #require(servers[name], "\(name) is not in .env.test")
        let parts = address.split(separator: ":")
        endpoint = Endpoint(host: String(parts[0]), port: try #require(UInt16(parts[1])))
        user = try #require(servers["OWNTERM_TEST_SSH_USER"])
        password = try #require(servers["OWNTERM_TEST_SSH_PASSWORD"])
        let keyPath = try #require(servers["OWNTERM_TEST_SSH_KEY"])
        key = PrivateKeyFile(pem: try String(contentsOfFile: keyPath, encoding: .utf8))
    }

    func connect(_ auth: ScriptedAuth) async throws(SSHError) -> any SSHSession {
        try await BridgeSSHConnector().connect(to: endpoint, user: user, route: .direct,
                                               handshakeTimeout: .seconds(10), auth: auth)
    }

    func connectWithKey() async throws(SSHError) -> any SSHSession {
        try await connect(ScriptedAuth(keys: [key]))
    }
}

/// Reads a channel's output until it contains `marker`.
func read(_ channel: any SSHChannel, until marker: String) async throws -> String {
    var seen = ""
    for try await piece in channel.output {
        seen += String(decoding: piece, as: UTF8.self)
        if seen.contains(marker) { return seen }
    }
    Issue.record("output ended before \(marker): \(seen)")
    return seen
}

private let serversRunning = "test servers are not running: run Tests/Servers/up.sh"

@Suite(.enabled(if: TestServers.shouldRun, Comment(rawValue: serversRunning)), .timeLimit(.minutes(2)))
struct BridgeSSHTests {
    @Test func logsInWithAPassword() async throws {
        let server = try TestServer()
        let auth = ScriptedAuth(passwords: [server.password])
        let session = try await server.connect(auth)
        #expect(session.serverVersion.hasPrefix("SSH-2.0-OpenSSH"))
        let key = try #require(auth.hostKeys.first)
        #expect(auth.hostKeys.count == 1)
        // The server has several keys; with no stored key the bridge asks for Ed25519.
        #expect(key.type == "ssh-ed25519")
        #expect(key.fingerprint.hasPrefix("SHA256:") && key.blob.count > 32)
        #expect(auth.passwordAttempts == [1])
        // The test account has a key on the server, so the server asks for keys first.
        #expect(auth.keyQuestions == 1)

        let result = try await session.run("echo hello")
        #expect(result.text == "hello" && result.status.succeeded && !result.truncated)
        #expect(await session.ping(timeout: .seconds(5)))

        await session.close()
        var reasons: [SSHError.Reason] = []
        for await error in session.disconnected { reasons.append(error.reason) }
        #expect(reasons == [.closed])
        #expect(await session.ping(timeout: .seconds(1)) == false)
        await #expect(throws: SSHError.self) { _ = try await session.run("echo late") }
    }

    /// What the test screen's "Add the key to the connected server" does: a key the
    /// server does not know is added over a password login, and then logs in by itself.
    @Test func addsAKeyThatThenLogsIn() async throws {
        let server = try TestServer()
        let generated = try BridgeSSHConnector.generateKey(comment: "ownterm-install-test")
        let key = try #require(AuthorizedKey(line: generated.authorizedKey))
        await #expect(throws: SSHError.self) {
            _ = try await server.connect(ScriptedAuth(keys: [generated.file]))
        }

        let session = try await server.connect(ScriptedAuth(passwords: [server.password]))
        let before = try await session.run("cat ~/.ssh/authorized_keys").text
        let command = AuthorizedKeyInstall.command(for: key)
        #expect(AuthorizedKeyInstall.outcome(of: try await session.run(command)) == .added)
        #expect(AuthorizedKeyInstall.outcome(of: try await session.run(command)) == .alreadyPresent)
        #expect(try await session.run("cat ~/.ssh/authorized_keys").text == before + "\n" + key.line)

        let auth = ScriptedAuth(keys: [generated.file])
        let withKey = try await server.connect(auth)
        #expect(auth.passwordAttempts.isEmpty)
        #expect(try await withKey.run("echo in").text == "in")
        await withKey.close()

        // Leave the account as it was for the other tests. The key is base64, so it needs
        // no more quoting than this.
        let restore = "grep -v -F '\(key.blob)' ~/.ssh/authorized_keys > ~/.ssh/restore; "
            + "cat ~/.ssh/restore > ~/.ssh/authorized_keys; rm ~/.ssh/restore"
        _ = try await session.run(restore)
        #expect(try await session.run("cat ~/.ssh/authorized_keys").text == before)
        await session.close()
    }

    @Test func asksForTheStoredKeysType() async throws {
        let server = try TestServer()
        for type in ["ecdsa-sha2-nistp256", "ssh-rsa"] {
            let auth = ScriptedAuth(keys: [server.key])
            let session = try await BridgeSSHConnector().connect(
                to: server.endpoint, user: server.user, route: .direct, handshakeTimeout: .seconds(10),
                hostKeyTypes: [type], auth: auth)
            #expect(auth.hostKeys.first?.type == type)
            await session.close()
        }
        #expect(BridgeSSHConnector.algorithms(for: ["ssh-ed25519", "ssh-rsa"])
            == ["ssh-ed25519", "rsa-sha2-512", "rsa-sha2-256"])
    }

    @Test func logsInWithAKey() async throws {
        for name in ["OWNTERM_TEST_SSH_TMUX", "OWNTERM_TEST_SSH_NO_TMUX"] {
            let server = try TestServer(name)
            let auth = ScriptedAuth(keys: [server.key])
            let session = try await server.connect(auth)
            #expect(auth.passwordAttempts.isEmpty)
            // The probe of section 4.4 of the plan.
            let probe = try await session.run("command -v tmux >/dev/null && tmux -V")
            #expect(probe.status.succeeded == (name == "OWNTERM_TEST_SSH_TMUX"), "\(name): \(probe)")
            await session.close()
        }
    }

    @Test func reportsWhyAConnectionFailed() async throws {
        let server = try TestServer()
        let wrong = ScriptedAuth(passwords: ["no", "no", "no"])
        await #expect { _ = try await server.connect(wrong) } throws: { ($0 as? SSHError)?.reason == .authentication }
        #expect(wrong.passwordAttempts == [1, 2, 3])

        let distrustful = ScriptedAuth(acceptHostKey: false, passwords: [server.password])
        await #expect { _ = try await server.connect(distrustful) } throws: { ($0 as? SSHError)?.reason == .hostKeyRejected }
        #expect(distrustful.passwordAttempts.isEmpty && distrustful.keyQuestions == 0)

        let gaveUp = ScriptedAuth()
        await #expect { _ = try await server.connect(gaveUp) } throws: { ($0 as? SSHError)?.reason == .cancelled }
    }

    @Test func collectsACommandsOutputAndStatus() async throws {
        let session = try await TestServer().connectWithKey()
        let failed = try await session.run("echo out; echo err >&2; exit 3")
        #expect(failed.text == "out" && failed.errorOutput == Data("err\n".utf8))
        #expect(failed.status == ExitStatus(code: 3, signal: nil))

        let cut = try await session.run("head -c 5000 /dev/zero", timeout: .seconds(10), limit: 100)
        #expect(cut.output.count == 100 && cut.truncated && cut.status.succeeded)

        let killed = try await session.run("kill -TERM $$")
        #expect(killed.status == ExitStatus(code: nil, signal: "TERM"))

        let clock = ContinuousClock()
        let start = clock.now
        await #expect { _ = try await session.run("sleep 30", timeout: .milliseconds(300), limit: 100) } throws: {
            ($0 as? SSHError)?.reason == .timeout
        }
        #expect(clock.now - start < .seconds(5))
        await session.close()
    }

    @Test func runsAShellInATerminal() async throws {
        let session = try await TestServer().connectWithKey()
        let size = try #require(TerminalSize(columns: 80, rows: 24))
        let channel = try await session.open(.shell(PseudoTerminal(size: size)))
        #expect(await channel.exitStatus(timeout: .milliseconds(100)) == nil)

        // The markers are split in the command so that the echo of the typed line does not
        // contain them.
        try await channel.write(Data("echo be''gin $TERM $(stty size) e''nd\n".utf8))
        _ = try await read(channel, until: "begin xterm-256color 24 80 end")
        try await channel.resize(try #require(TerminalSize(columns: 132, rows: 43)))
        try await channel.write(Data("echo be''gin $(stty size) e''nd\n".utf8))
        _ = try await read(channel, until: "begin 43 132 end")

        try await channel.write(Data("exit 5\n".utf8))
        for try await _ in channel.output {}
        #expect(await channel.exitStatus(timeout: .seconds(5)) == ExitStatus(code: 5, signal: nil))
        await channel.close()
        await session.close()
    }

    @Test func keepsErrorOutputApartWhenAsked() async throws {
        let session = try await TestServer().connectWithKey()
        let channel = try await session.open(ChannelRequest(command: "cat; echo problem >&2", readsErrorOutput: true))
        try await channel.write(Data("through and back".utf8))
        try await channel.closeInput()
        var output = Data(), errors = Data()
        for try await piece in channel.output { output += piece }
        for try await piece in channel.errorOutput { errors += piece }
        #expect(output == Data("through and back".utf8))
        #expect(errors == Data("problem\n".utf8))
        #expect(await channel.exitStatus(timeout: .seconds(5))?.succeeded == true)
        await channel.close()

        // Error output that nobody reads must not stop the program.
        let noisy = try await session.open(ChannelRequest(command: "head -c 3000000 /dev/zero >&2; echo done"))
        var last = Data()
        for try await piece in noisy.output { last += piece }
        #expect(last == Data("done\n".utf8))
        await noisy.close()
        await session.close()
    }

    /// Every byte of terminal output crosses from Go to Swift. Milestone M1 asks for
    /// 10 MB/s on a device; this shows the rate on the machine that runs the tests.
    @Test func streamsFiftyMegabytes() async throws {
        let session = try await TestServer().connectWithKey()
        let size = 50 << 20
        let channel = try await session.open(ChannelRequest(command: "head -c \(size) /dev/zero"))
        let clock = ContinuousClock()
        let start = clock.now
        var received = 0, pieces = 0
        for try await piece in channel.output {
            received += piece.count
            pieces += 1
        }
        let seconds = Double((clock.now - start).components.attoseconds) / 1e18 + Double((clock.now - start).components.seconds)
        #expect(received == size)
        print("BridgeKit throughput: \(size >> 20) MB in \(pieces) pieces, \(String(format: "%.2f", seconds)) s, \(String(format: "%.0f", Double(size >> 20) / seconds)) MB/s")
        await channel.close()
        await session.close()
    }

    @Test func noticesALostConnection() async throws {
        let session = try await TestServer().connectWithKey()
        let size = try #require(TerminalSize(columns: 80, rows: 24))
        let channel = try await session.open(.shell(PseudoTerminal(size: size)))
        // Kills the server process that serves this connection.
        try await channel.write(Data("kill -KILL $PPID\n".utf8))
        var reasons: [SSHError.Reason] = []
        for await error in session.disconnected { reasons.append(error.reason) }
        #expect(reasons == [.connectionLost])
        // The channel's output ends; whether with an error depends on what was in flight.
        do { for try await _ in channel.output {} } catch {}
        #expect(await channel.exitStatus(timeout: .seconds(5)) == ExitStatus(code: nil, signal: nil))
        await channel.close()
        await session.close()
    }
}

@Test func connectingToNothingFails() async {
    let nowhere = Endpoint(host: "127.0.0.1", port: 1)
    await #expect {
        _ = try await BridgeSSHConnector().connect(to: nowhere, user: "nobody", route: .direct,
                                                   handshakeTimeout: .seconds(5), auth: ScriptedAuth())
    } throws: { ($0 as? SSHError)?.reason == .unreachable }
    // The tailnet node is not started in tests.
    await #expect {
        _ = try await BridgeSSHConnector().connect(to: Endpoint(host: "host"), user: "nobody", route: .tailnet,
                                                   handshakeTimeout: .seconds(5), auth: ScriptedAuth())
    } throws: { ($0 as? SSHError) == SSHError(.unreachable, "tailnet node is not started") }
}

@Test func durationsBecomeWholeMilliseconds() {
    #expect(Duration.seconds(2).milliseconds == 2000)
    #expect(Duration.milliseconds(1500).milliseconds == 1500)
    #expect(Duration.microseconds(2500).milliseconds == 2)
    #expect(Duration.seconds(Int64.max).milliseconds == Int.max)
}

@Test func generatesAKeyPair() throws {
    let key = try BridgeSSHConnector.generateKey(comment: "ownterm-test")
    #expect(key.pem.hasPrefix("-----BEGIN OPENSSH PRIVATE KEY-----"))
    #expect(key.authorizedKey.hasPrefix("ssh-ed25519 ") && key.authorizedKey.hasSuffix(" ownterm-test"))
    #expect(key.fingerprint.hasPrefix("SHA256:"))
    #expect(try BridgeSSHConnector.generateKey(comment: "").pem != key.pem)
}
