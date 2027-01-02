import Core
import Foundation
import SessionCore
import Testing
import TestSupport
import TmuxKit
@testable import BridgeKit

// The backend for a program with a terminal of its own, against a real server: a login
// shell, and tmux without control mode, which is how the app uses a tmux older than 3.2.
// A terminal engine without a view takes the backend's events.

/// A backend on a channel of the test server, and the terminal it feeds.
final class PTYRig: Sendable {
    let session: any SSHSession
    let backend: PTYBackend
    let screen: TerminalScreen

    static let size = TerminalSize(columns: 80, rows: 24)!

    private init(session: any SSHSession, backend: PTYBackend, screen: TerminalScreen) {
        self.session = session
        self.backend = backend
        self.screen = screen
    }

    /// Opens `request` on `session`, or on a new connection.
    static func open(_ request: ChannelRequest, on session: (any SSHSession)? = nil) async throws -> PTYRig {
        let session = if let session { session } else { try await TestServer().connectWithKey() }
        let backend = PTYBackend(channel: try await session.open(request), size: size)
        let screen = TerminalScreen(size: size)
        Task {
            for await event in backend.events { screen.apply(event) }
        }
        await backend.start()
        return PTYRig(session: session, backend: backend, screen: screen)
    }

    func type(_ text: String) async {
        await backend.send(Data(text.utf8))
    }

    /// Waits until `condition` holds for the terminal's rows. Records an issue with the
    /// rows if it does not.
    @discardableResult
    func expectRows(_ what: String, timeout: Duration = .seconds(10), where condition: ([String]) -> Bool) async throws -> [String] {
        let deadline = ContinuousClock.now + timeout
        var rows = screen.rows.map(PaneRig.trimmed)
        while !condition(rows) {
            guard ContinuousClock.now < deadline else {
                Issue.record("\(what): the terminal shows\n\(rows.joined(separator: "\n"))")
                return rows
            }
            try await Task.sleep(for: .milliseconds(100))
            rows = screen.rows.map(PaneRig.trimmed)
        }
        return rows
    }

    /// Waits until the backend has ended, and returns how.
    func end(timeout: Duration = .seconds(10)) async throws -> BackendEnd? {
        let deadline = ContinuousClock.now + timeout
        while screen.ended == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        return screen.ended
    }
}

@Suite(.enabled(if: TestServers.shouldRun, "test servers are not running: run Tests/Servers/up.sh"), .timeLimit(.minutes(2)))
struct PTYBackendOverSSHTests {
    @Test func showsALoginShellUntilItExits() async throws {
        let rig = try await PTYRig.open(.shell(PseudoTerminal(size: PTYRig.size)))
        // The server greets first, so the prompt is not on the first row.
        try await rig.expectRows("the shell's prompt") { rows in rows.contains { $0.hasSuffix("$") } }
        #expect(rig.screen.size == PTYRig.size)

        await rig.type("echo typed-$((6*7))\r")
        try await rig.expectRows("the command's output") { $0.contains("typed-42") }

        // The shell learns of a new size.
        await rig.backend.resize(TerminalSize(columns: 100, rows: 30)!)
        await rig.type("stty size\r")
        try await rig.expectRows("the new size") { $0.contains("30 100") }

        await rig.type("exit\r")
        #expect(try await rig.end() == .exited(nil))
        await rig.session.close()
    }

    @Test func pastesAsOneBlockIntoAShellThatAsksForIt() async throws {
        let rig = try await PTYRig.open(.shell(PseudoTerminal(size: PTYRig.size)))
        // The server greets first, so the prompt is not on the first row.
        try await rig.expectRows("the shell's prompt") { rows in rows.contains { $0.hasSuffix("$") } }

        // bash with line editing marks pasted text, so a pasted line break does not run
        // the line: both lines wait at the prompt until Return is typed.
        await rig.backend.paste("echo one-$((1+1))\necho two-$((2+2))")
        let waiting = try await rig.expectRows("the pasted text at the prompt") { rows in
            rows.contains { $0.contains("echo two-$((2+2))") }
        }
        #expect(!waiting.contains("one-2"))
        await rig.type("\r")
        try await rig.expectRows("both commands' output") { $0.contains("one-2") && $0.contains("two-4") }

        await rig.backend.close()
        #expect(try await rig.end() == .closed)
        await rig.session.close()
    }

    @Test func tmuxWithoutControlModeDrawsItselfAndOutlivesTheTerminal() async throws {
        let session = try await TestServer().connectWithKey()
        // A tmux server of its own, so the commands are written out here. They take the
        // flags TmuxLaunch gives plain mode: -u and no -CC.
        let tmux = "tmux -L ownterm-\(UInt32.random(in: 0...UInt32.max)) -f /dev/null"

        let first = try await PTYRig.open(TmuxLaunch.plainRequest("\(tmux) -u new-session -s main", size: PTYRig.size), on: session)
        // tmux draws its status line on the last row and the shell above it.
        try await first.expectRows("tmux's own screen") { $0[0].hasSuffix("$") && $0[23].hasPrefix("[main]") }
        await first.type("echo kept-$((6*7))\r")
        try await first.expectRows("the command's output") { $0.contains("kept-42") }

        // Closing the terminal detaches: the session goes on.
        await first.backend.close()
        #expect(try await first.end() == .closed)
        let listed = try await session.run("\(tmux) list-sessions -F '#{session_name} #{session_attached}'")
        #expect(listed.text == "main 0")

        // A new terminal gets the screen from tmux, which redraws it.
        let second = try await PTYRig.open(TmuxLaunch.plainRequest("\(tmux) -u attach-session -t =main", size: PTYRig.size), on: session)
        try await second.expectRows("the screen after attaching again") { $0.contains("kept-42") && $0[23].hasPrefix("[main]") }

        // The session's end ends the terminal.
        await second.type("exit\r")
        #expect(try await second.end() == .exited(nil))
        await session.close()
    }
}
