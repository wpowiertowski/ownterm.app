import Core
import Foundation
import SessionCore
import Testing
import TestSupport
import TmuxKit
@testable import BridgeKit

// The tmux pane backend against real tmux over SSH. A terminal engine without a view
// takes the backend's events, and what it then shows is compared with what tmux says the
// pane shows. Each test has a tmux server of its own, so that no test sees another's
// sessions.

/// A tmux server on the test machine, a backend attached to its session, and the
/// terminal the backend feeds.
final class PaneRig: Sendable {
    let session: any SSHSession
    let socket: String
    let backend: TmuxPaneBackend
    let screen: TerminalScreen

    let hold: Hold

    private init(session: any SSHSession, socket: String, backend: TmuxPaneBackend, screen: TerminalScreen, hold: Hold) {
        self.session = session
        self.socket = socket
        self.backend = backend
        self.screen = screen
        self.hold = hold
    }

    static let size = TerminalSize(columns: 80, rows: 24)!

    /// Creates a session on a new tmux server and attaches to it.
    static func create(size: TerminalSize = PaneRig.size, pauseAfter: Int? = nil) async throws -> PaneRig {
        let session = try await TestServer().connectWithKey()
        let socket = "ownterm-\(UInt32.random(in: 0...UInt32.max))"
        return try await attach(session, socket: socket, launch: "new-session -s main", size: size, pauseAfter: pauseAfter)
    }

    /// Attaches a second client, with a terminal of its own, to the same session.
    func another(size: TerminalSize = PaneRig.size) async throws -> PaneRig {
        try await Self.attach(session, socket: socket, launch: "attach-session -t main", size: size, pauseAfter: nil)
    }

    private static func attach(_ session: any SSHSession, socket: String, launch: String, size: TerminalSize,
                               pauseAfter: Int?) async throws -> PaneRig {
        let command = "tmux -L \(socket) -f /dev/null -u -CC \(launch)"
        let channel = try await session.open(TmuxLaunch.request(command))
        let backend = TmuxPaneBackend(channel: channel, size: size, pauseAfter: pauseAfter)
        let screen = TerminalScreen(size: size)
        let hold = Hold()
        Task {
            for await event in backend.events {
                while hold.isOn { try? await Task.sleep(for: .milliseconds(20)) }
                screen.apply(event)
            }
        }
        try await backend.start()
        return PaneRig(session: session, socket: socket, backend: backend, screen: screen, hold: hold)
    }

    /// While on, the terminal takes no events: a terminal that cannot keep up.
    final class Hold: @unchecked Sendable {
        private let lock = NSLock()
        private var on = false
        var isOn: Bool {
            get { lock.withLock { on } }
            set { lock.withLock { on = newValue } }
        }
    }

    /// Runs tmux on the rig's server, outside the backend, and returns its output lines.
    @discardableResult
    func tmux(_ arguments: String) async throws -> [String] {
        let result = try await session.run("tmux -L \(socket) \(arguments)")
        return result.text.isEmpty ? [] : result.text.components(separatedBy: "\n")
    }

    /// Types into the pane through the backend, as the terminal would.
    func type(_ text: String) async {
        await backend.send(Data(text.utf8))
    }

    struct Truth: Equatable {
        var rows: [String]
        var cursorColumn: Int
        var cursorRow: Int
        var alternateScreen: Bool
        var applicationCursorKeys: Bool
    }

    /// What tmux says the pane shows.
    func truth() async throws -> Truth {
        let pane = await backend.pane?.description ?? "%0"
        // One command, so that the text and the cursor belong together.
        let lines = try await tmux("display-message -p -t '\(pane)' '#{cursor_x} #{cursor_y} #{alternate_on} #{keypad_cursor_flag} #{pane_height}' \\; capture-pane -p -t '\(pane)'")
        let fields = (lines.first ?? "").split(separator: " ").compactMap { Int($0) }
        guard fields.count == 5 else { throw SSHError(.failed, "unexpected pane state: \(lines.first ?? "")") }
        var rows = Array(lines.dropFirst()).map(Self.trimmed)
        while rows.count < fields[4] { rows.append("") }
        return Truth(rows: rows, cursorColumn: fields[0], cursorRow: fields[1], alternateScreen: fields[2] == 1,
                     applicationCursorKeys: fields[3] == 1)
    }

    /// tmux leaves out the spaces at the end of a row; a terminal cannot tell a space that
    /// was written from a cell that was never touched. Neither can be seen.
    static func trimmed(_ row: String) -> String {
        var row = Substring(row)
        while row.last == " " { row.removeLast() }
        return String(row)
    }

    var shown: Truth {
        let cursor = screen.cursor
        return Truth(rows: screen.rows.map(Self.trimmed), cursorColumn: cursor.column, cursorRow: cursor.row,
                     alternateScreen: screen.alternateScreen, applicationCursorKeys: screen.applicationCursorKeys)
    }

    /// Waits until the terminal shows what tmux says, and `condition` holds for it.
    /// Records an issue with the first difference if that does not happen.
    @discardableResult
    func expectShown(_ what: String, timeout: Duration = .seconds(10),
                     where condition: (Truth) -> Bool = { _ in true }) async throws -> Truth {
        let deadline = ContinuousClock.now + timeout
        var want = try await truth()
        var have = shown
        while have != want || !condition(want) {
            guard ContinuousClock.now < deadline else {
                Issue.record("\(what): the terminal does not show the pane. \(Self.difference(want, have))")
                return want
            }
            try await Task.sleep(for: .milliseconds(100))
            want = try await truth()
            have = shown
        }
        return want
    }

    static func difference(_ want: Truth, _ have: Truth) -> String {
        if want.rows != have.rows {
            for row in 0..<max(want.rows.count, have.rows.count) {
                let wanted = row < want.rows.count ? want.rows[row] : "<none>"
                let had = row < have.rows.count ? have.rows[row] : "<none>"
                if wanted != had {
                    return "Row \(row): tmux has \"\(wanted)\", the terminal \"\(had)\"\n"
                        + "tmux:\n\(want.rows.joined(separator: "\n"))\nterminal:\n\(have.rows.joined(separator: "\n"))"
                }
            }
        }
        return "tmux: cursor \(want.cursorColumn),\(want.cursorRow) alternate \(want.alternateScreen) cursor keys \(want.applicationCursorKeys); "
            + "terminal: cursor \(have.cursorColumn),\(have.cursorRow) alternate \(have.alternateScreen) cursor keys \(have.applicationCursorKeys)"
    }

    /// Ends the tmux server and the connection.
    func remove() async {
        _ = try? await session.run("tmux -L \(socket) kill-server")
        await backend.close()
        await session.close()
    }
}

@Suite(.enabled(if: TestServers.shouldRun, "test servers are not running: run Tests/Servers/up.sh"), .timeLimit(.minutes(2)))
struct PaneBackendOverSSHTests {
    @Test func showsAShellAndWhatIsTypedIntoIt() async throws {
        let rig = try await PaneRig.create()
        try await rig.expectShown("the new session") { $0.rows[0].hasSuffix("$") }
        #expect(rig.screen.size == PaneRig.size)

        await rig.type("echo typed-$((6*7))\r")
        let shown = try await rig.expectShown("the command's output") { $0.rows.contains("typed-42") }
        #expect(shown.rows.contains { $0.hasSuffix("echo typed-$((6*7))") })
        await rig.remove()
    }

    @Test func aSecondTerminalGetsTheScreenTheHistoryAndTheWrappedLines() async throws {
        let rig = try await PaneRig.create()
        try await rig.expectShown("the new session") { $0.rows[0].hasSuffix("$") }
        // 60 numbered lines, a line of 200 characters on a coloured background, and a
        // line that ends without the colours being reset.
        await rig.type("seq 1 60; printf '\\033[44m%0200d\\033[0m\\n' 7; printf '\\033[1;41mloud\\n'; printf '\\033[0mquiet\\n'\r")
        try await rig.expectShown("the first terminal") { $0.rows.contains("quiet") }

        let second = try await rig.another()
        let shown = try await second.expectShown("the second terminal") { $0.rows.contains("quiet") }
        // The 200 digits take three rows; the terminal knows they are one line.
        let first = try #require(shown.rows.firstIndex { $0.hasPrefix("0000") })
        #expect(second.screen.wrapped[first] && second.screen.wrapped[first + 1] && !second.screen.wrapped[first + 2])
        // What scrolled off is above the screen, in order.
        let above = try await rig.tmux("capture-pane -p -t %0 -S - -E -1")
        #expect(!above.isEmpty && second.screen.history == above)
        #expect(second.screen.history.contains("1") && second.screen.history.contains("30"))

        // Both terminals follow what is typed into either.
        await second.type("echo again\r")
        try await second.expectShown("the second terminal, later") { $0.rows.contains("again") }
        try await rig.expectShown("the first terminal, later") { $0.rows.contains("again") }
        await second.backend.close()
        await rig.remove()
    }

    @Test func restoresVimAndLeavesItToTheScreenBefore() async throws {
        let rig = try await PaneRig.create()
        try await rig.expectShown("the new session") { $0.rows[0].hasSuffix("$") }
        await rig.type("echo before-vim\r")
        try await rig.expectShown("the shell") { $0.rows.contains("before-vim") }
        await rig.type("vi /etc/hostname\r")
        try await rig.expectShown("vim") { $0.alternateScreen && $0.rows.last?.contains("hostname") == true }

        let second = try await rig.another()
        let inVim = try await second.expectShown("vim in the second terminal") { $0.alternateScreen }
        #expect(inVim.rows[1] == "~")
        // Typed through the second terminal: vim is left and the shell's screen is back,
        // though this terminal never saw the shell write it.
        await second.type(":q\r")
        let after = try await second.expectShown("the shell again") { !$0.alternateScreen }
        #expect(after.rows.contains("before-vim") && after.rows.contains { $0.hasSuffix("vi /etc/hostname") })
        await second.backend.close()
        await rig.remove()
    }

    @Test func restoresHtop() async throws {
        let rig = try await PaneRig.create()
        try await rig.expectShown("the new session") { $0.rows[0].hasSuffix("$") }
        // The longest delay htop takes, 10 seconds, so that the screen mostly stands still.
        await rig.type("htop -d 100\r")
        try await rig.expectShown("htop") { $0.alternateScreen && $0.rows.contains { $0.contains("PID") } }

        let second = try await rig.another()
        try await second.expectShown("htop in the second terminal") { $0.alternateScreen && $0.rows.contains { $0.contains("PID") } }
        await second.type("q")
        try await second.expectShown("the shell again") { !$0.alternateScreen }
        await second.backend.close()
        await rig.remove()
    }

    @Test func followsAChangeOfSize() async throws {
        let rig = try await PaneRig.create()
        try await rig.expectShown("the new session") { $0.rows[0].hasSuffix("$") }
        await rig.type("printf '%0150d\\n' 5\r")
        try await rig.expectShown("the long line") { $0.rows.contains { $0.hasPrefix("0000") } }
        let before = rig.screen.resets

        let wide = TerminalSize(columns: 120, rows: 30)!
        await rig.backend.resize(wide)
        let deadline = ContinuousClock.now + .seconds(10)
        while rig.screen.size != wide, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(rig.screen.size == wide && rig.screen.resets > before)
        let shown = try await rig.expectShown("the wider pane") { $0.rows.count == 30 }
        // tmux has laid the line out again for the new width, and so has the terminal.
        #expect(shown.rows.contains { $0.count == 120 && $0.hasPrefix("0000") })
        await rig.remove()
    }

    @Test(.timeLimit(.minutes(3))) func catchesUpAfterTmuxPausedThePane() async throws {
        // tmux pauses a pane whose reader is more than a second behind, and sends none
        // of what the pane writes meanwhile.
        let rig = try await PaneRig.create(pauseAfter: 1)
        try await rig.expectShown("the new session") { $0.rows[0].hasSuffix("$") }
        let before = rig.screen.resets
        rig.hold.isOn = true
        await rig.type("yes 0123456789012345678901234567890123456789\r")
        // tmux falls behind once everything between it and the terminal is full, a few
        // megabytes, and how long that takes depends on the machine: four seconds were
        // not enough on a CI runner busy with the other tests. Nothing tmux reports
        // shows that it has fallen behind, so the terminal is held again, for longer,
        // if the time before did not do it.
        var startedOver = false
        for seconds in [4, 12, 30] where !startedOver {
            rig.hold.isOn = true
            try await Task.sleep(for: .seconds(seconds))
            rig.hold.isOn = false
            let deadline = ContinuousClock.now + .seconds(15)
            while rig.screen.resets == before, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
            startedOver = rig.screen.resets > before
        }
        // The terminal was started over from a snapshot, not fed all that output.
        #expect(startedOver)

        await rig.type("\u{3}")
        let shown = try await rig.expectShown("the shell after the flood", timeout: .seconds(20)) { $0.rows.contains { $0.hasSuffix("$") } }
        #expect(shown.rows.contains("0123456789012345678901234567890123456789"))
        await rig.type("echo caught-up\r")
        try await rig.expectShown("the next command") { $0.rows.contains("caught-up") }
        await rig.remove()
    }

    @Test func theEndOfTheSessionEndsTheBackend() async throws {
        let rig = try await PaneRig.create()
        try await rig.expectShown("the new session") { $0.rows[0].hasSuffix("$") }
        await rig.type("exit\r")
        let deadline = ContinuousClock.now + .seconds(10)
        while rig.screen.ended == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(rig.screen.ended == .exited(nil))
        await rig.session.close()
    }

    @Test func closingLeavesTheSessionRunning() async throws {
        let rig = try await PaneRig.create()
        try await rig.expectShown("the new session") { $0.rows[0].hasSuffix("$") }
        await rig.backend.close()
        let deadline = ContinuousClock.now + .seconds(10)
        while rig.screen.ended == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(rig.screen.ended == .closed)
        #expect(try await rig.tmux("list-sessions -F '#{session_name} #{session_attached}'") == ["main 0"])
        await rig.remove()
    }

    @Test func refusesASessionThatIsNotThere() async throws {
        let session = try await TestServer().connectWithKey()
        let channel = try await session.open(TmuxLaunch.request("tmux -L ownterm-none -f /dev/null -u -CC attach-session -t nothing"))
        let backend = TmuxPaneBackend(channel: channel, size: PaneRig.size)
        await #expect(throws: TmuxError.self) { try await backend.start() }
        await session.close()
    }
}
