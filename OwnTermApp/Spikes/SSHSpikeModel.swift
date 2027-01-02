import BridgeKit
import Core
import Foundation
import Observation
import SessionCore
import TerminalUI
import TmuxKit

/// Drives the M1 test screen (docs/ARCHITECTURE.md, milestone M1): connect over the tailnet
/// or directly, authenticate with a key or a password, run a shell in a terminal, and
/// measure how fast output reaches Swift.
///
/// The screen shows the shell's output as plain text. A real terminal view comes with
/// milestone M2.
@MainActor
@Observable
final class SSHSpikeModel {
    struct LogEntry: Identifiable {
        let id = UUID()
        let time: Date
        let text: String
    }

    enum State: Equatable {
        case idle
        case connecting
        case connected(serverVersion: String)
    }

    struct HostKeyQuestion: Equatable {
        let key: HostKey
        let endpoint: Endpoint
    }

    struct PasswordQuestion: Identifiable, Equatable {
        let id = UUID()
        let user: String
        let endpoint: Endpoint
        let attempt: Int
    }

    struct ChallengeQuestion: Identifiable, Equatable {
        let id = UUID()
        let challenge: InteractiveChallenge
        let user: String
        let endpoint: Endpoint
    }

    private(set) var state = State.idle
    private(set) var log: [LogEntry] = []
    /// The end of the shell's output, with terminal control sequences removed.
    private(set) var transcript = ""
    private(set) var measuring = false
    private(set) var key: GeneratedSSHKey?
    /// What the probe found on the connected server.
    private(set) var tmux = TmuxProbe.missing
    private(set) var testingControlMode = false
    private(set) var installingKey = false
    /// The terminal on screen, if one is open.
    private(set) var terminal: TerminalPresentation?
    /// A name for a new session that no session on the server has.
    private(set) var suggestedName = ""

    // The questions the connection is waiting on. The view presents them.
    private(set) var hostKeyQuestion: HostKeyQuestion?
    private(set) var passwordQuestion: PasswordQuestion?
    private(set) var challengeQuestion: ChallengeQuestion?
    private var hostKeyAnswer: CheckedContinuation<Bool, Never>?
    private var passwordAnswer: CheckedContinuation<String?, Never>?
    private var challengeAnswer: CheckedContinuation<[String]?, Never>?

    private var session: (any SSHSession)?
    private var shell: (any SSHChannel)?
    private var route = Route.direct
    private var filter = ControlSequenceFilter()
    /// Counts connections, so that the end of an old one does not reset a new one.
    private var connection = 0

    private static let keyAccount = "m1.ssh.key"
    private static let transcriptLimit = 16_000
    private static let terminalSize = TerminalSize(columns: 80, rows: 24)!
    private static let throughputBytes = 50 << 20

    init() {
        if let data = SpikeKeychain.load(account: Self.keyAccount) {
            key = try? JSONDecoder().decode(GeneratedSSHKey.self, from: data)
        }
    }

    // MARK: - Key

    func generateKey() {
        do {
            let generated = try BridgeSSHConnector.generateKey(comment: "ownterm-test")
            try SpikeKeychain.save(try JSONEncoder().encode(generated), account: Self.keyAccount)
            key = generated
            append("generated a key: \(generated.fingerprint)")
        } catch {
            append("generating a key failed: \(error)")
        }
    }

    func deleteKey() {
        SpikeKeychain.delete(account: Self.keyAccount)
        key = nil
        append("deleted the key")
    }

    /// Whether the key can be added to the connected account's `authorized_keys`.
    var canInstallKey: Bool { session != nil && key != nil && !installingKey }

    /// Adds the public key to `~/.ssh/authorized_keys` of the account that is logged in,
    /// as `ssh-copy-id` does, so that the next connection can use the key. It runs as a
    /// command of its own, beside the shell.
    func installKey() async {
        guard let session, let key, !installingKey else { return }
        guard let publicKey = AuthorizedKey(line: key.authorizedKey) else {
            append("RESULT key install: FAILED, the public key line cannot be read")
            return
        }
        installingKey = true
        defer { installingKey = false }
        do {
            let result = try await session.run(AuthorizedKeyInstall.command(for: publicKey))
            switch AuthorizedKeyInstall.outcome(of: result) {
            case .added:
                append("RESULT key install: added to ~/.ssh/authorized_keys. Disconnect, then connect with Offer the key on")
            case .alreadyPresent:
                append("RESULT key install: ~/.ssh/authorized_keys already has this key, nothing written")
            case nil:
                let status = result.status.code.map(String.init) ?? "none"
                let message = String(decoding: result.errorOutput.prefix(300), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                append("RESULT key install: FAILED, status \(status)\(message.isEmpty ? "" : ": \(message)")")
            }
        } catch {
            append("RESULT key install: FAILED: \(error)")
        }
    }

    // MARK: - Connection

    func connect(host: String, user: String, viaTailnet: Bool, offerKey: Bool) async {
        guard state == .idle else { return }
        let address = host.trimmingCharacters(in: .whitespaces)
        guard let endpoint = Self.endpoint(address), !user.isEmpty else {
            append("enter a host (or host:port) and a user")
            return
        }
        connection += 1
        let current = connection
        state = .connecting
        transcript = ""
        filter = ControlSequenceFilter()
        route = viaTailnet ? .tailnet : .direct
        let keys = offerKey ? (key.map { [$0.file] } ?? []) : []
        append("connecting to \(user)@\(endpoint) \(viaTailnet ? "through the tailnet" : "directly"), \(keys.isEmpty ? "no key" : "key") offered")

        let clock = ContinuousClock()
        let started = clock.now
        func elapsed() -> String { (clock.now - started).formatted(.units(allowed: [.milliseconds], width: .narrow)) }
        do {
            let session = try await BridgeSSHConnector().connect(
                to: endpoint, user: user, route: route, handshakeTimeout: .seconds(15),
                auth: SpikeAuth(model: self, keys: keys))
            guard current == connection, state == .connecting else {
                await session.close()
                return
            }
            self.session = session
            state = .connected(serverVersion: session.serverVersion)
            append("connected in \(elapsed()), questions included: \(session.serverVersion)")
            watch(session, connection: current)
            await probe(session)
            try await openShell(session, connection: current)
        } catch {
            append("failed after \(elapsed()): \(error)")
            if current == connection { await disconnect() }
        }
    }

    func disconnect() async {
        connection += 1
        // Unanswered questions belong to the attempt that is being given up.
        answerHostKey(false)
        answerPassword(nil)
        answerChallenge(nil)
        let session = self.session, shell = self.shell
        self.session = nil
        self.shell = nil
        state = .idle
        measuring = false
        installingKey = false
        tmux = .missing
        terminal?.controller.close()
        terminal = nil
        await shell?.close()
        await session?.close()
    }

    private func watch(_ session: any SSHSession, connection current: Int) {
        Task {
            for await error in session.disconnected {
                append("disconnected: \(error)")
            }
            if current == connection { await disconnect() }
        }
    }

    /// What the session chooser of section 4.4 asks a server.
    private func probe(_ session: any SSHSession) async {
        do {
            let result = try await session.run(TmuxProbe.command)
            tmux = TmuxProbe.parse(output: String(decoding: result.output, as: UTF8.self), exitCode: result.status.code)
            switch tmux {
            case .missing:
                append("tmux: not found (probe exit \(result.status.code.map(String.init) ?? "none"))")
            case .found(let path, let version, let sessions):
                suggestedName = SessionName.generate(avoiding: sessions.map(\.name))
                let list = sessions.map { session in
                    "\(SessionName.display(session.name)) (\(session.windows) windows, \(session.attachedClients) attached)"
                }
                append("tmux \(version) at \(path), control mode \(version.supportsControlMode ? "supported" : "not supported"); "
                    + "sessions: \(list.isEmpty ? "none" : list.joined(separator: ", "))")
            }
        } catch {
            append("tmux probe failed: \(error)")
        }
    }

    /// Whether the control-mode test can run: connected, with a tmux that supports it.
    var canTestControlMode: Bool {
        guard session != nil, !testingControlMode, case .found(_, let version, _) = tmux else { return false }
        return version.supportsControlMode
    }

    /// Runs tmux's control mode once on the connected server, in a session made for the
    /// test and removed after it: create, resize, type a command, read its output, capture
    /// the screen. The terminal view of milestone M2 is built on these steps.
    func testControlMode() async {
        guard let session, canTestControlMode, case .found(let path, let version, let sessions) = tmux else { return }
        testingControlMode = true
        defer { testingControlMode = false }
        let name = "ownterm-test-" + SessionName.generate(avoiding: sessions.map(\.name))
        let clock = ContinuousClock()
        let started = clock.now
        func elapsed() -> String { (clock.now - started).formatted(.units(allowed: [.milliseconds], width: .narrow)) }
        let output = ControlModeOutputLog()
        do {
            let channel = try await session.open(TmuxLaunch.request(TmuxLaunch.create(session: name, tmux: path)))
            let client = TmuxControlClient(channel: channel) { event in await output.take(event) }
            do {
                try await client.attached()
                append("control mode: session \(name) created after \(elapsed())")
                try await client.command(TmuxCommand.resize(Self.terminalSize))
                let panes = try await client.command(TmuxCommand.listPanes).text.compactMap(PaneInfo.init(line:))
                guard let pane = panes.first else { throw TmuxError.rejected("tmux listed no pane") }
                append("control mode: pane \(pane.pane), \(pane.size.columns)x\(pane.size.rows)")
                for command in TmuxCommand.sendKeys(Array("echo control-$((6*7))\r".utf8), to: pane.pane) {
                    try await client.command(command)
                }
                let deadline = clock.now + .seconds(10)
                while !(await output.text.contains("control-42")), clock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(50))
                }
                let seen = await output.text.contains("control-42")
                let screen = try await client.command(TmuxCommand.capture(pane.pane, history: nil))
                let captured = screen.text.contains { $0.hasSuffix("control-42") }
                append("control mode: typed a command; output \(seen ? "arrived" : "did not arrive") after \(elapsed()); "
                    + "capture has \(screen.lines.count) lines and \(captured ? "shows" : "does not show") the output")
                _ = try? await client.command("kill-session")
                let end = await client.ended()
                append("RESULT control mode on tmux \(version): \(seen && captured ? "works" : "FAILED"), ended as \(end), \(elapsed())")
            } catch {
                append("RESULT control mode on tmux \(version): FAILED after \(elapsed()): \(error)")
                await client.close()
                _ = try? await session.run("\(TmuxQuote.shell(path)) kill-session -t \(TmuxQuote.shell("=" + name))")
            }
        } catch {
            append("RESULT control mode on tmux \(version): FAILED to start after \(elapsed()): \(error)")
        }
        if self.session != nil { await probe(session) }
    }

    // MARK: - Terminals

    /// What the session chooser offers (docs/ARCHITECTURE.md, section 4.4, "Choosing a
    /// session").
    enum TerminalChoice: Equatable {
        case attach(TmuxSession)
        /// A new tmux session with this name.
        case create(name: String)
        /// A login shell with no tmux around it.
        case shell
    }

    struct TerminalPresentation: Identifiable {
        let id = UUID()
        let name: String
        /// A tmux session goes on when the terminal is closed; a shell ends with it.
        let persists: Bool
        /// What the user should know about this kind of terminal.
        let notice: String?
        let controller: TerminalController
    }

    /// Why a typed name cannot be a new session's, or `nil` if it can. An empty field
    /// means the suggested name.
    func problem(inSessionName typed: String) -> SessionName.Problem? {
        guard !typed.isEmpty, case .found(_, _, let sessions) = tmux else { return nil }
        return SessionName.problem(in: typed, existing: sessions.map(\.name))
    }

    /// Opens a terminal. The connection to tmux or the shell is made when the terminal
    /// is on screen and knows its size.
    func openTerminal(_ choice: TerminalChoice) {
        guard let session, terminal == nil else { return }
        let found = tmux
        var controlMode = false
        var version = ""
        if case .found(_, let tmuxVersion, _) = found {
            controlMode = tmuxVersion.supportsControlMode
            version = tmuxVersion.text
        }
        let name: String
        var notice: String?
        switch choice {
        case .attach(let target): name = SessionName.display(target.name)
        case .create(let new): name = new
        case .shell:
            name = "Login shell"
            notice = "A login shell ends when the connection drops."
        }
        if choice != .shell, !controlMode {
            notice = "tmux \(version) is older than 3.2: the session persists, but only the visible screen can be scrolled and selected."
        }
        append("terminal: \(name)\(choice == .shell ? "" : controlMode ? ", control mode" : ", plain mode")")
        let controller = TerminalController { size in
            try await Self.backend(for: choice, on: session, tmux: found, size: size)
        }
        terminal = TerminalPresentation(name: name, persists: choice != .shell, notice: notice, controller: controller)
    }

    /// The terminal left the screen.
    func terminalClosed() async {
        guard let closed = terminal else { return }
        closed.controller.close()
        terminal = nil
        append("terminal closed: \(closed.name)")
        // The list of sessions has probably changed.
        if let session { await probe(session) }
    }

    private static func backend(for choice: TerminalChoice, on session: any SSHSession, tmux: TmuxProbe,
                                size: TerminalSize) async throws -> any TerminalBackend {
        guard choice != .shell, case .found(let path, let version, _) = tmux else {
            let backend = PTYBackend(channel: try await session.open(.shell(PseudoTerminal(size: size))), size: size)
            await backend.start()
            return backend
        }
        let mode: TmuxLaunch.Mode = version.supportsControlMode ? .control : .plain
        let command: String
        switch choice {
        case .attach(let target): command = TmuxLaunch.attach(session: target.id, tmux: path, mode: mode)
        case .create(let name): command = TmuxLaunch.create(session: name, tmux: path, mode: mode)
        case .shell: preconditionFailure("handled above")
        }
        switch mode {
        case .plain:
            let backend = PTYBackend(channel: try await session.open(TmuxLaunch.plainRequest(command, size: size)), size: size)
            await backend.start()
            return backend
        case .control:
            let backend = TmuxPaneBackend(channel: try await session.open(TmuxLaunch.request(command)), size: size)
            do {
                try await backend.start()
            } catch {
                throw TerminalOpenError(error)
            }
            return backend
        }
    }

    private func openShell(_ session: any SSHSession, connection current: Int) async throws(SSHError) {
        // TERM is "dumb" so that the shell sends little this screen cannot draw.
        let channel = try await session.open(.shell(PseudoTerminal(term: "dumb", size: Self.terminalSize)))
        guard current == connection else {
            await channel.close()
            return
        }
        shell = channel
        append("shell opened, 80x24")
        #if DEBUG
        if let line = Scripted.command { await send(line + "\n") }
        #endif
        Task {
            do {
                for try await piece in channel.output {
                    guard current == connection else { break }
                    show(piece)
                }
                let status = await channel.exitStatus(timeout: .seconds(2))
                append("shell ended: \(status.map { "status \($0.code.map(String.init) ?? "none"), signal \($0.signal ?? "none")" } ?? "no status")")
            } catch {
                append("shell output failed: \(error)")
            }
            if current == connection { await disconnect() }
        }
    }

    // MARK: - Shell

    func send(_ text: String) async {
        guard let shell else { return }
        do {
            try await shell.write(Data(text.utf8))
        } catch {
            append("write failed: \(error)")
        }
    }

    private func show(_ piece: Data) {
        filter.apply(piece, to: &transcript)
        if transcript.count > Self.transcriptLimit {
            transcript = String(transcript.suffix(Self.transcriptLimit / 2))
        }
    }

    // MARK: - Throughput

    /// Milestone M1's throughput criterion: 50 MB of a command's output, counted as it
    /// reaches Swift. The lines starting with RESULT are the measurement.
    func measureThroughput() async {
        guard let session, !measuring else { return }
        measuring = true
        defer { measuring = false }
        let size = Self.throughputBytes
        append("measuring: \(size >> 20) MB from the server")
        do {
            let channel = try await session.open(ChannelRequest(command: "head -c \(size) /dev/zero"))
            // Counted off the main actor, as a terminal's parser would take it.
            let measured = try await Task.detached {
                let clock = ContinuousClock()
                let start = clock.now
                var bytes = 0, pieces = 0
                for try await piece in channel.output {
                    bytes += piece.count
                    pieces += 1
                }
                return (bytes: bytes, pieces: pieces, time: clock.now - start)
            }.value
            await channel.close()
            let seconds = Double(measured.time.components.seconds) + Double(measured.time.components.attoseconds) / 1e18
            let rate = seconds > 0 ? Double(measured.bytes) / 1_048_576 / seconds : 0
            let complete = measured.bytes == size ? "" : " (incomplete: \(measured.bytes) of \(size) bytes)"
            append("RESULT throughput \(route == .tailnet ? "through the tailnet" : "direct"): \(measured.bytes >> 20) MB in \(String(format: "%.2f", seconds)) s, \(String(format: "%.1f", rate)) MB/s, \(measured.pieces) pieces\(complete)")
        } catch {
            append("measuring failed: \(error)")
        }
    }

    // MARK: - Questions

    fileprivate func confirm(_ key: HostKey, for endpoint: Endpoint) async -> Bool {
        append("host key \(key.type) \(key.fingerprint)")
        #if DEBUG
        if Scripted.password != nil { return true }
        #endif
        return await withCheckedContinuation { continuation in
            hostKeyAnswer = continuation
            hostKeyQuestion = HostKeyQuestion(key: key, endpoint: endpoint)
        }
    }

    func answerHostKey(_ accept: Bool) {
        guard let answer = hostKeyAnswer else { return }
        hostKeyAnswer = nil
        hostKeyQuestion = nil
        append(accept ? "host key trusted for this connection" : "host key not trusted")
        answer.resume(returning: accept)
    }

    fileprivate func askPassword(user: String, endpoint: Endpoint, attempt: Int) async -> String? {
        append("server asks for a password, attempt \(attempt)")
        #if DEBUG
        if let password = Scripted.password { return attempt == 1 ? password : nil }
        #endif
        return await withCheckedContinuation { continuation in
            passwordAnswer = continuation
            passwordQuestion = PasswordQuestion(user: user, endpoint: endpoint, attempt: attempt)
        }
    }

    func answerPassword(_ password: String?) {
        guard let answer = passwordAnswer else { return }
        passwordAnswer = nil
        passwordQuestion = nil
        answer.resume(returning: password)
    }

    fileprivate func ask(_ challenge: InteractiveChallenge, user: String, endpoint: Endpoint) async -> [String]? {
        append("server asks \(challenge.prompts.count) question(s): \(challenge.prompts.map(\.text).joined(separator: " | "))")
        return await withCheckedContinuation { continuation in
            challengeAnswer = continuation
            challengeQuestion = ChallengeQuestion(challenge: challenge, user: user, endpoint: endpoint)
        }
    }

    func answerChallenge(_ answers: [String]?) {
        guard let answer = challengeAnswer else { return }
        challengeAnswer = nil
        challengeQuestion = nil
        answer.resume(returning: answers)
    }

    fileprivate func showBanner(_ banner: String) {
        append("server banner: \(banner.trimmingCharacters(in: .whitespacesAndNewlines))")
    }

    fileprivate func keysWereAskedFor(_ count: Int) {
        append("server takes keys; offering \(count)")
    }

    // MARK: - Log

    var logText: String {
        log.map { "\($0.time.formatted(.iso8601.time(includingFractionalSeconds: true)))  \($0.text)" }
            .joined(separator: "\n")
    }

    func clearLog() {
        log.removeAll()
    }

    private func append(_ text: String) {
        let memory = MemoryFootprint.current().map { " [\(MemoryFootprint.format($0))]" } ?? ""
        log.append(LogEntry(time: .now, text: text + memory))
        #if DEBUG
        if Scripted.password != nil { print("LOG \(text)\(memory)") }
        #endif
    }

    /// `host`, `host:port` or `[v6]:port`. A bare IPv6 address is taken as a host.
    private static func endpoint(_ address: String) -> Endpoint? {
        guard !address.isEmpty else { return nil }
        if address.hasPrefix("["), let close = address.firstIndex(of: "]") {
            let host = String(address[address.index(after: address.startIndex)..<close])
            let rest = address[address.index(after: close)...]
            guard !host.isEmpty else { return nil }
            if rest.isEmpty { return Endpoint(host: host) }
            guard rest.hasPrefix(":"), let port = UInt16(rest.dropFirst()) else { return nil }
            return Endpoint(host: host, port: port)
        }
        let parts = address.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 2, let port = UInt16(parts[1]), !parts[0].isEmpty {
            return Endpoint(host: String(parts[0]), port: port)
        }
        return parts.count == 2 ? nil : Endpoint(host: address)
    }
}

#if DEBUG
/// Launch arguments that run the screen without taps, in debug builds only, for a run
/// started from a script against a test server: `-spikePassword <password>` trusts the
/// host key and answers the password question, and `-spikeCommand <line>` is sent to the
/// shell once it is open. The view connects on its own when `-spikePassword` is given.
/// With `-spikeInstallKey YES` it then adds the key to the server, making one if there is
/// none, and connects again with it.
enum Scripted {
    /// `-spikeTerminal shell`, `new` or `attach:<name>` opens that terminal once the
    /// server has been probed, and `-spikeType <line>` is typed into it.
    static var terminal: String? { UserDefaults.standard.string(forKey: "spikeTerminal") }
    static var type: String? { UserDefaults.standard.string(forKey: "spikeType") }
    static var password: String? { UserDefaults.standard.string(forKey: "spikePassword") }
    static var installKey: Bool { UserDefaults.standard.bool(forKey: "spikeInstallKey") }
    static var command: String? { UserDefaults.standard.string(forKey: "spikeCommand") }
}

extension SSHSpikeModel {
    /// Opens the terminal that `-spikeTerminal` names.
    func openScriptedTerminal() {
        guard let wanted = Scripted.terminal else { return }
        if wanted == "shell" {
            openTerminal(.shell)
        } else if wanted == "new" {
            openTerminal(.create(name: suggestedName))
        } else if wanted.hasPrefix("attach:"), case .found(_, _, let sessions) = tmux,
                  let target = sessions.first(where: { $0.name == wanted.dropFirst("attach:".count) }) {
            openTerminal(.attach(target))
        } else {
            print("no terminal for -spikeTerminal \(wanted)")
        }
    }

    /// Prints what the shell section shows, for a scripted run to read.
    func printTranscript() {
        print("TRANSCRIPT BEGIN\n\(transcript)\nTRANSCRIPT END")
    }
}
#endif

/// Why a terminal could not be opened, in words for the screen.
struct TerminalOpenError: LocalizedError {
    let errorDescription: String?

    init(_ error: TmuxError) {
        errorDescription = switch error {
        case .rejected(let message): "tmux: \(message)"
        case .ended(.exited(let reason)): "tmux ended\(reason.map { ": \($0)" } ?? "")"
        case .ended(.failed(let message)): message
        case .ended(.closed): "the connection to tmux was closed"
        case .ended(.unresponsive): "tmux did not answer"
        case .invalidCommand: "the command for tmux could not be sent"
        }
    }
}

/// Passes the connection's questions to the screen.
private struct SpikeAuth: SSHAuthDelegate {
    let model: SSHSpikeModel
    let keys: [PrivateKeyFile]

    func verify(hostKey: HostKey, for endpoint: Endpoint) async -> Bool {
        await model.confirm(hostKey, for: endpoint)
    }

    func privateKeys(for endpoint: Endpoint, user: String) async -> [PrivateKeyFile] {
        await model.keysWereAskedFor(keys.count)
        return keys
    }

    func password(for endpoint: Endpoint, user: String, attempt: Int) async -> String? {
        await model.askPassword(user: user, endpoint: endpoint, attempt: attempt)
    }

    func answer(_ challenge: InteractiveChallenge, for endpoint: Endpoint, user: String) async -> [String]? {
        await model.ask(challenge, user: user, endpoint: endpoint)
    }

    func show(banner: String, for endpoint: Endpoint) async {
        await model.showBanner(banner)
    }
}

/// Turns a shell's output into plain text: control sequences are removed, and the two
/// ways a shell rewrites its line are applied. Sequences may be split between two pieces
/// of output, so it keeps its place.
struct ControlSequenceFilter {
    private enum Place {
        case text
        case escape
        /// Control sequence: ends with a byte from `@` to `~`.
        case control
        /// Operating system command: ends with BEL, or ESC and a backslash.
        case command
        case commandEscape
    }

    private var place = Place.text
    /// Bytes of a UTF-8 character that the last piece ended in the middle of.
    private var pending: [UInt8] = []
    /// A carriage return was the last byte of text. With a line feed it ends the line;
    /// before anything else it means that the line is written again from its start.
    private var returned = false

    /// Adds a piece of output to `text`.
    ///
    /// A backspace removes the character before it: zsh echoes the first character of a
    /// command, then steps back and writes the whole command, which without this shows
    /// as `lls` for `ls`. A carriage return alone starts the line again, as prompts and
    /// progress displays do.
    mutating func apply(_ piece: Data, to text: inout String) {
        var kept = pending
        pending = []
        func flush() {
            text += String(decoding: kept, as: UTF8.self)
            kept.removeAll(keepingCapacity: true)
        }
        for byte in piece {
            switch place {
            case .text:
                if returned, byte != 0x0A, byte != 0x0D {
                    returned = false
                    flush()
                    if let lineEnd = text.lastIndex(of: "\n") {
                        text.removeSubrange(text.index(after: lineEnd)...)
                    } else {
                        text.removeAll()
                    }
                }
                switch byte {
                case 0x1B: place = .escape
                case 0x0D: returned = true
                case 0x0A:
                    returned = false
                    kept.append(byte)
                case 0x08:
                    flush()
                    if let last = text.last, last != "\n" { text.removeLast() }
                case 0x07: break // bell
                default: kept.append(byte)
                }
            case .escape:
                switch byte {
                case UInt8(ascii: "["): place = .control
                case UInt8(ascii: "]"): place = .command
                default: place = .text // a two-byte sequence
                }
            case .control:
                if (0x40...0x7E).contains(byte) { place = .text }
            case .command:
                if byte == 0x07 { place = .text } else if byte == 0x1B { place = .commandEscape }
            case .commandEscape:
                place = byte == UInt8(ascii: "\\") ? .text : .command
            }
        }
        // Hold back a character that is not complete yet.
        var tail = 0
        while tail < min(3, kept.count), kept[kept.count - 1 - tail] & 0xC0 == 0x80 { tail += 1 }
        if tail < kept.count {
            let lead = kept[kept.count - 1 - tail]
            let needed = lead >= 0xF0 ? 4 : lead >= 0xE0 ? 3 : lead >= 0xC0 ? 2 : 1
            if needed > tail + 1 {
                pending = Array(kept.suffix(tail + 1))
                kept.removeLast(tail + 1)
            }
        }
        flush()
    }
}

/// The output of the panes of one control-mode client, kept short.
private actor ControlModeOutputLog {
    private var bytes: [UInt8] = []

    func take(_ event: ControlModeEvent) {
        guard case .output(_, let piece, _) = event else { return }
        bytes = Array((bytes + piece).suffix(8000))
    }

    var text: String { String(decoding: bytes, as: UTF8.self) }
}
