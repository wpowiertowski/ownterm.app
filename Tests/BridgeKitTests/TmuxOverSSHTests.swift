import Core
import Foundation
import Testing
import TmuxKit
@testable import BridgeKit

// tmux's control mode over a real SSH channel, against the containers of Tests/Servers:
// the probe, the two ways to start a client, and the commands the terminal will use.
// Each test makes sessions with names of its own and removes them, because the tests
// share one tmux server and run at the same time.

/// Everything a client's handler was given, with a way to wait for an event.
actor Events {
    private(set) var all: [ControlModeEvent] = []
    private var output: [UInt8] = []
    private var changed: [CheckedContinuation<Void, Never>] = []

    func add(_ event: ControlModeEvent) {
        all.append(event)
        if case .output(_, let bytes, _) = event { output += bytes }
        for waiter in changed { waiter.resume() }
        changed = []
    }

    /// The output of all panes so far, as text.
    var text: String { String(decoding: output, as: UTF8.self) }

    /// Waits until `condition` holds, or records an issue after `timeout`.
    func wait(_ what: String, timeout: Duration = .seconds(10),
              until condition: @Sendable ([ControlModeEvent], String) -> Bool) async {
        let deadline = ContinuousClock.now + timeout
        while !condition(all, text) {
            guard ContinuousClock.now < deadline else {
                Issue.record("timed out waiting for \(what); output so far: \(text.suffix(300))")
                return
            }
            let poke = Task {
                try? await Task.sleep(for: .milliseconds(100))
                self.poke()
            }
            await withCheckedContinuation { changed.append($0) }
            poke.cancel()
        }
    }

    private func poke() {
        for waiter in changed { waiter.resume() }
        changed = []
    }
}

/// A tmux client on the test server, in a session that the test owns.
struct TmuxFixture {
    let session: any SSHSession
    let client: TmuxControlClient
    let events = Events()
    let name: String
    let tmux: String

    static func uniqueName(_ label: String) -> String {
        "\(label)-\(UInt32.random(in: 0...UInt32.max))"
    }

    /// Creates a session called `name` and attaches to it.
    init(_ label: String, name: String? = nil) async throws {
        session = try await TestServer().connectWithKey()
        guard case .found(let path, _, _) = try await TmuxFixture.probe(session) else {
            throw SSHError(.failed, "the test server has no tmux")
        }
        tmux = path
        self.name = name ?? Self.uniqueName(label)
        let channel = try await session.open(TmuxLaunch.request(TmuxLaunch.create(session: self.name, tmux: path)))
        client = TmuxControlClient(channel: channel) { [events] in await events.add($0) }
        try await client.attached()
    }

    static func probe(_ session: any SSHSession) async throws -> TmuxProbe {
        let result = try await session.run(TmuxProbe.command)
        return TmuxProbe.parse(output: String(decoding: result.output, as: UTF8.self), exitCode: result.status.code)
    }

    /// The first pane of the session.
    func pane() async throws -> PaneInfo {
        let reply = try await client.command(TmuxCommand.listPanes)
        return try #require(reply.text.compactMap(PaneInfo.init(line:)).first, "\(reply.text)")
    }

    func type(_ text: String, into pane: PaneID) async throws {
        for command in TmuxCommand.sendKeys(Array(text.utf8), to: pane) { try await client.command(command) }
    }

    /// Removes the session and ends the connection.
    func finish() async {
        _ = try? await session.run("\(TmuxQuote.shell(tmux)) kill-session -t \(TmuxQuote.shell("=" + name))")
        await client.close()
        await session.close()
    }
}

@Suite(.enabled(if: TestServers.shouldRun), .timeLimit(.minutes(1)))
struct TmuxOverSSHTests {
    @Test func probesBothServers() async throws {
        // A name with the characters a shell or tmux might read as syntax, all of which
        // the app lets the user type.
        let odd = #"Ünï "q" 'x' ; {y} ~ * & | > 日本 "# + String(UInt32.random(in: 0...UInt32.max))
        #expect(SessionName.problem(in: odd, existing: []) == nil)
        let fixture = try await TmuxFixture("probe", name: odd)
        let probe = try await TmuxFixture.probe(fixture.session)
        guard case .found(let path, let version, let sessions) = probe else {
            Issue.record("\(probe)")
            return
        }
        #expect(path.hasSuffix("/tmux") && version.supportsControlMode, "\(path) \(version)")
        let listed = try #require(sessions.first { $0.name == odd }, "\(sessions.map(\.name))")
        #expect(listed.windows == 1 && listed.attachedClients == 1)
        #expect(abs(listed.created.timeIntervalSinceNow) < 120 && listed.lastActivity >= listed.created)
        await fixture.finish()

        // The characters the app does not let the user type: tmux changes each of them.
        let number = String(UInt32.random(in: 0...UInt32.max))
        let changed = try await TmuxFixture("probe", name: #"a.b:c#{pane_id}d\e$f"# + number)
        let listedAs = #"a_b_cd\\e\\$f"# + number
        guard case .found(_, _, let sessions) = try await TmuxFixture.probe(changed.session),
              let stored = sessions.first(where: { $0.name == listedAs })
        else {
            Issue.record("the session is not listed as \(listedAs)")
            return
        }
        #expect(!sessions.contains { $0.name == odd })
        // Such a session is still reached by its number, which is what the chooser uses.
        let channel = try await changed.session.open(TmuxLaunch.request(TmuxLaunch.attach(session: stored.id, tmux: changed.tmux)))
        let again = TmuxControlClient(channel: channel) { _ in }
        try await again.attached()
        _ = try? await changed.session.run("\(TmuxQuote.shell(changed.tmux)) kill-session -t \(TmuxQuote.shell(stored.id.description))")
        #expect(await again.ended() == .exited(reason: nil))
        await changed.finish()

        let plain = try await TestServer("OWNTERM_TEST_SSH_NO_TMUX").connectWithKey()
        #expect(try await TmuxFixture.probe(plain) == .missing)
        await plain.close()
    }

    @Test func attachesOnlyToTheExactName() async throws {
        let fixture = try await TmuxFixture("attach")
        await fixture.events.wait("the session's name") { events, _ in
            events.contains { if case .sessionChanged(_, let name) = $0 { name == fixture.name } else { false } }
        }

        func start(_ command: String) async throws -> TmuxControlClient {
            let channel = try await fixture.session.open(TmuxLaunch.request(command))
            return TmuxControlClient(channel: channel) { _ in }
        }
        // The name is taken: an error, and no second client in the session.
        let duplicate = try await start(TmuxLaunch.create(session: fixture.name, tmux: fixture.tmux))
        await #expect(throws: TmuxError.rejected("duplicate session: \(fixture.name)")) { try await duplicate.attached() }
        #expect(await duplicate.ended() == .exited(reason: nil))

        // A prefix of the name would match without the "=".
        let prefix = String(fixture.name.dropLast(3))
        let partial = try await start(TmuxLaunch.attach(session: prefix, tmux: fixture.tmux))
        await #expect(throws: TmuxError.rejected("can't find session: \(prefix)")) { try await partial.attached() }

        // A second client on the same session, and the first one sees nothing break.
        let second = try await start(TmuxLaunch.attach(session: fixture.name, tmux: fixture.tmux))
        try await second.attached()
        #expect(try await second.command("display-message -p \(TmuxQuote.argument("#{session_name}"))").text == [fixture.name])
        try await second.command(TmuxCommand.detach)
        #expect(await second.ended() == .exited(reason: nil))
        #expect(try await fixture.pane().size.columns > 0)

        // Killing the session ends the client with tmux's goodbye.
        _ = try await fixture.session.run("\(TmuxQuote.shell(fixture.tmux)) kill-session -t \(TmuxQuote.shell("=" + fixture.name))")
        #expect(await fixture.client.ended() == .exited(reason: nil))
        await fixture.finish()
    }

    @Test func typesResizesAndCaptures() async throws {
        let fixture = try await TmuxFixture("type")
        try await fixture.client.command(TmuxCommand.resize(try #require(TerminalSize(columns: 100, rows: 30))))
        await fixture.events.wait("the new layout") { events, _ in
            events.contains { if case .layoutChanged(_, let layout) = $0 { layout.contains("100x30") } else { false } }
        }
        let pane = try await fixture.pane()
        #expect(pane.size.columns == 100 && pane.size.rows == 30 && pane.isActive && !pane.alternateScreen)

        // Keys as bytes: the quotes, the dollar and the line break arrive as typed.
        try await fixture.type("echo \"typed-$((6*7))\" 'né'\r", into: pane.pane)
        await fixture.events.wait("the command's output") { _, text in text.contains("typed-42 né\r\n") }

        // The screen as tmux holds it, with the prompt's colours as escape sequences.
        let screen = try await fixture.client.command(TmuxCommand.capture(pane.pane, history: nil))
        #expect(screen.text.contains { $0.hasSuffix("typed-42 né") }, "\(screen.text)")
        #expect(screen.text.contains { $0.contains("\u{1B}[") })

        // The alternate screen is reported, as under vim.
        try await fixture.type("printf '\\033[?1049h'; sleep 30\r", into: pane.pane)
        await fixture.events.wait("the switch of screens") { _, text in text.contains("\u{1B}[?1049h") }
        #expect(try await fixture.pane().alternateScreen)
        await fixture.finish()
    }

    @Test func pastesTextAsItIs() async throws {
        let fixture = try await TmuxFixture("paste")
        let pane = try await fixture.pane().pane
        let file = "/tmp/ownterm-paste-\(UInt32.random(in: 0...UInt32.max))"
        let text = "line one\n  two $HOME \"q\" 'x' \\ ~ ; #{pane_id} ünï 日本\n\tlast"

        // Into a program that did not ask for bracketed paste: the bytes alone.
        try await fixture.type("stty -echo; cat > \(file)\r", into: pane)
        try await Task.sleep(for: .milliseconds(300))
        for command in TmuxCommand.paste(text, into: pane) { try await fixture.client.command(command) }
        try await fixture.type("\n\u{04}", into: pane)
        var stored = ""
        for _ in 0..<50 where stored != text + "\n" {
            try await Task.sleep(for: .milliseconds(100))
            stored = String(decoding: try await fixture.session.run("cat \(file)").output, as: UTF8.self)
        }
        #expect(stored == text + "\n")

        // Into one that did: tmux adds the markers.
        try await fixture.type("printf '\\033[?2004h'; cat -v\r", into: pane)
        await fixture.events.wait("bracketed paste mode") { _, text in text.contains("\u{1B}[?2004h") }
        for command in TmuxCommand.paste("marked", into: pane) { try await fixture.client.command(command) }
        try await fixture.type("\r", into: pane)
        await fixture.events.wait("the markers") { _, text in text.contains("^[[200~marked^[[201~") }
        _ = try? await fixture.session.run("rm -f \(file)")
        await fixture.finish()
    }

    @Test func aLostConnectionLeavesNoClientBehind() async throws {
        // However the client ends, tmux must see it go. A client that stayed attached
        // would show the session as in use elsewhere, and a client process left behind
        // keeps a tmux server from ever exiting. This is why tmux runs on a terminal.
        let fixture = try await TmuxFixture("leave")
        let watcher = try await TestServer().connectWithKey()
        /// The clients tmux counts on the session, and the tmux client processes for it.
        func clients() async throws -> (attached: Int?, processes: Int) {
            let attached: Int? = if case .found(_, _, let sessions) = try await TmuxFixture.probe(watcher) {
                sessions.first { $0.name == fixture.name }?.attachedClients
            } else {
                nil
            }
            // The server process carries the command line of the client that started it,
            // so only "attach-session" lines are clients for certain.
            let listed = try await watcher.run("ps -eo args | grep -c '[a]ttach-session -t =\(fixture.name)'")
            return (attached, Int(listed.text) ?? -1)
        }
        func wait(attached: Int, processes: Int, _ what: String) async throws {
            var seen: (attached: Int?, processes: Int) = (nil, -1)
            for _ in 0..<50 {
                seen = try await clients()
                if seen.attached == attached, seen.processes == processes { return }
                try await Task.sleep(for: .milliseconds(100))
            }
            Issue.record("\(what): \(seen), expected \(attached) attached and \(processes) client processes")
        }
        func attach() async throws -> (any SSHSession, TmuxControlClient) {
            let session = try await TestServer().connectWithKey()
            let channel = try await session.open(TmuxLaunch.request(TmuxLaunch.attach(session: fixture.name, tmux: fixture.tmux)))
            let client = TmuxControlClient(channel: channel) { _ in }
            try await client.attached()
            return (session, client)
        }
        try await wait(attached: 1, processes: 0, "after creating the session")

        // The client is closed and its connection stays.
        let (first, closing) = try await attach()
        try await wait(attached: 2, processes: 1, "after attaching")
        await closing.close()
        #expect(await closing.ended() == .closed)
        try await wait(attached: 1, processes: 0, "after closing the client")
        await first.close()

        // The connection ends under a client while a pane writes without pause.
        let (second, flooded) = try await attach()
        let pane = try #require(try await flooded.command(TmuxCommand.listPanes).text.compactMap(PaneInfo.init(line:)).first).pane
        for command in TmuxCommand.sendKeys(Array("yes\r".utf8), to: pane) { try await flooded.command(command) }
        try await wait(attached: 2, processes: 1, "after attaching again")
        await second.close()
        #expect(await flooded.ended() != .exited(reason: nil))
        try await wait(attached: 1, processes: 0, "after the connection ended")

        await watcher.close()
        await fixture.finish()
    }

    @Test func quotedArgumentsArriveUnchanged() async throws {
        let fixture = try await TmuxFixture("quote")
        // Every ASCII character, control characters included, and some that are not ASCII.
        let text = String(decoding: Array(1...127), as: UTF8.self) + "ü 日本 \u{1F600} end"
        try await fixture.client.command("set-buffer -b quote-test -- \(TmuxQuote.argument(text))")
        let shown = try await fixture.client.command("show-buffer -b quote-test")
        #expect(Array(shown.lines.joined(separator: [0x0A])) == Array(text.utf8))
        await fixture.finish()
    }

    @Test func aSlowReaderPausesThePane() async throws {
        // The handler stops taking output for longer than pause-after allows. tmux then
        // pauses the pane and says so, and sends output again when asked.
        let session = try await TestServer().connectWithKey()
        guard case .found(let tmux, _, _) = try await TmuxFixture.probe(session) else {
            Issue.record("no tmux")
            return
        }
        let name = TmuxFixture.uniqueName("pause")
        // A tmux server of its own, with nothing else to announce. On a shared server,
        // tmux 3.4 stops writing to the client for good when it pauses a pane while
        // notifications about other sessions are queued (`TmuxEnd.unresponsive`).
        let socket = "ownterm-\(name)"
        let own = " -L \(socket) -u -CC "
        let launch = TmuxLaunch.create(session: name, tmux: tmux).replacingOccurrences(of: " -u -CC ", with: own)
        let channel = try await session.open(TmuxLaunch.request(launch))
        let events = Events()
        let stall = Stall()
        let client = TmuxControlClient(channel: channel) { event in
            // The flood itself is only counted: keeping it would be the slow part.
            if case .output(_, let bytes, let age) = event {
                await stall.output(bytes, aged: age != nil, stallFor: .seconds(3))
            } else {
                if case .paused = event { await stall.stop() }
                await events.add(event)
            }
        }
        try await client.attached()
        try await client.command(TmuxCommand.pauseAfter(seconds: 1))
        // A window renamed after its program would be such a notification, too.
        try await client.command("set-option -g automatic-rename off")
        let reply = try await client.command(TmuxCommand.listPanes)
        let pane = try #require(reply.text.compactMap(PaneInfo.init(line:)).first).pane
        for command in TmuxCommand.sendKeys(Array("yes 0123456789012345678901234567890123456789\r".utf8), to: pane) {
            try await client.command(command)
        }
        await events.wait("the pause", timeout: .seconds(40)) { all, _ in all.contains(.paused(pane)) }
        let seen = await events.all
        let state = "events \(seen), \(await stall.bytes) bytes of output, \(await stall.stalls) stalls"
        #expect(seen.contains(.paused(pane)), "\(state)")
        // With flow control on, output carries its age.
        #expect(await stall.sawAge)
        let before = await stall.bytes
        #expect(before > 100_000)

        // While paused the pane is silent, whatever it writes.
        for command in TmuxCommand.sendKeys([0x03], to: pane) { try await client.command(command) }
        try await Task.sleep(for: .milliseconds(300))
        #expect(await stall.bytes == before)

        // tmux reports the resume in the command's reply, and output flows again.
        #expect(try await client.command(TmuxCommand.resume(pane)).text == ["%continue \(pane)"])
        #expect(try await client.command(TmuxCommand.resume(pane)).text.isEmpty)
        for command in TmuxCommand.sendKeys(Array("echo resumed-$((40+2))\r".utf8), to: pane) {
            try await client.command(command)
        }
        for _ in 0..<100 where !(await stall.tail.contains("resumed-42")) {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(await stall.tail.contains("resumed-42"))
        _ = try? await session.run("\(TmuxQuote.shell(tmux)) -L \(socket) kill-server")
        guard case .exited = await client.ended() else {
            Issue.record("the client ended as \(await client.ended())")
            return
        }
        await session.close()
    }
}

/// Counts a pane's output, and holds the reader now and then until tmux pauses the pane.
/// One stall is not always enough: when nothing is queued for the client at that moment,
/// tmux holds the program back instead and pauses nothing.
actor Stall {
    private var stallsLeft = 8
    /// Not before the flood has started, and not again until what queued up during a
    /// stall has been read, with tmux's word about a pause at its end.
    private var nextStall = ContinuousClock.now
    private var last: [UInt8] = []
    /// How often the reader was held.
    private(set) var stalls = 0
    private(set) var bytes = 0
    private(set) var sawAge = false

    /// The end of the output so far.
    var tail: String { String(decoding: last, as: UTF8.self) }

    func output(_ piece: [UInt8], aged: Bool, stallFor duration: Duration) async {
        bytes += piece.count
        last = Array((last + piece).suffix(2000))
        if aged { sawAge = true }
        guard stallsLeft > 0, bytes >= 50_000, ContinuousClock.now >= nextStall else { return }
        stallsLeft -= 1
        stalls += 1
        try? await Task.sleep(for: duration)
        nextStall = ContinuousClock.now + .seconds(1)
    }

    /// The pane is paused: no more stalls.
    func stop() { stallsLeft = 0 }
}
