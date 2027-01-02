import Core
import Foundation
import Testing
@testable import TmuxKit

@Test func readsTmuxVersions() {
    let cases: [(String, Int?, Int?, Bool)] = [
        ("tmux 3.4", 3, 4, true), ("tmux 3.2a", 3, 2, true), ("tmux 3.1c", 3, 1, false),
        ("tmux 2.7", 2, 7, false), ("tmux next-3.5", 3, 5, true), ("tmux openbsd-7.4", 7, 4, true),
        ("tmux master", nil, nil, true), ("tmux 4", 4, 0, true), ("tmux 3.10", 3, 10, true),
    ]
    for (line, major, minor, control) in cases {
        let version = TmuxVersion(line)
        #expect(version.major == major && version.minor == minor, "\(line): \(version.major as Any).\(version.minor as Any)")
        #expect(version.supportsControlMode == control, "\(line)")
    }
    #expect(TmuxVersion("tmux 3.2a").text == "3.2a")
}

@Test func readsTheProbe() {
    let output = """
        /usr/bin/tmux
        tmux 3.4
        $0:1:0:1798859219:1798859300:naïve café
        $3:4:2:1798850000:1798859999:a:b
        not a session line
        $4:1:0:1798850000:1798859300:zeta

        """
    guard case .found(let path, let version, let sessions) = TmuxProbe.parse(output: output, exitCode: 0) else {
        Issue.record("no tmux found")
        return
    }
    #expect(path == "/usr/bin/tmux" && version.text == "3.4")
    // Most recently used first; equal times by name.
    #expect(sessions.map(\.name) == ["a:b", "naïve café", "zeta"])
    #expect(sessions[0].id == SessionID(3) && sessions[0].windows == 4 && sessions[0].attachedClients == 2)
    #expect(sessions[0].created == Date(timeIntervalSince1970: 1_798_850_000))

    #expect(TmuxProbe.parse(output: "/usr/bin/tmux\ntmux 3.4\n", exitCode: 0)
        == .found(path: "/usr/bin/tmux", version: TmuxVersion("tmux 3.4"), sessions: []))
    #expect(TmuxProbe.parse(output: "", exitCode: 127) == .missing)
    #expect(TmuxProbe.parse(output: "/usr/bin/tmux\ntmux 3.4\n", exitCode: nil) == .missing)
    #expect(TmuxProbe.parse(output: "fish: Unknown command\n", exitCode: 0) == .missing)
}

@Test func checksTypedSessionNames() {
    let existing = ["work", "amber-fox"]
    #expect(SessionName.problem(in: "logs", existing: existing) == nil)
    #expect(SessionName.problem(in: "my project 2", existing: existing) == nil)
    #expect(SessionName.problem(in: "żółw", existing: existing) == nil)
    #expect(SessionName.problem(in: "", existing: existing) == .empty)
    #expect(SessionName.problem(in: "work", existing: existing) == .taken)
    for name in ["a.b", "a:b", "a#b", "a$b", #"a\b"#] {
        #expect(SessionName.problem(in: name, existing: existing) == .reservedCharacter, "\(name)")
    }
    for name in ["$1", "=x", "-x", "@2", "%3", "~x", " x"] {
        #expect(SessionName.problem(in: name, existing: existing) == .firstCharacter, "\(name)")
    }
    #expect(SessionName.problem(in: "a\tb", existing: existing) == .unprintable)
    #expect(SessionName.problem(in: "a ", existing: existing) == .unprintable)
    #expect(SessionName.problem(in: String(repeating: "a", count: 65), existing: existing) == .tooLong)
    #expect(SessionName.display("a\u{1B}[31mb\u{7}\u{202E}c") == "a[31mbc")
}

@Test func generatesNamesThatAreFree() {
    var generator = SystemRandomNumberGenerator()
    var seen = Set<String>()
    for _ in 0..<200 {
        let name = SessionName.generate(avoiding: seen, using: &generator)
        #expect(SessionName.problem(in: name, existing: seen) == nil, "\(name)")
        #expect(name.allSatisfy { $0 == "-" || ($0.isASCII && $0.isLowercase) })
        seen.insert(name)
    }
    // With every pair taken a number is added.
    let all = SessionName.adjectives.flatMap { adjective in SessionName.animals.map { "\(adjective)-\($0)" } }
    #expect(Set(all).count == 1024)
    let extra = SessionName.generate(avoiding: all, using: &generator)
    #expect(extra.hasSuffix("-2") && !all.contains(extra))
}

@Test func quotesForTmuxAndForTheShell() {
    #expect(TmuxQuote.argument("plain") == #""plain""#)
    #expect(TmuxQuote.argument(#"a "b" \ $HOME"#) == #""a \"b\" \\ \$HOME""#)
    #expect(TmuxQuote.argument("a\nb\tc\u{1B}\u{7F}") == #""a\012b\011c\033\177""#)
    #expect(TmuxQuote.argument("naïve; #{x} 'q' ~") == #""naïve; #{x} 'q' ~""#)
    #expect(TmuxQuote.shell("it's") == #"'it'\''s'"#)
    #expect(TmuxLaunch.attach(session: "my work") == "'tmux' -u -CC attach-session -t '=my work'")
    #expect(TmuxLaunch.attach(session: SessionID(12), tmux: "/usr/bin/tmux") == "'/usr/bin/tmux' -u -CC attach-session -t '$12'")
    #expect(TmuxLaunch.request("x").terminal?.term == "dumb" && TmuxLaunch.request("x").command == "x")
    // Plain mode, for a tmux without flow control: the same commands without `-CC`, on a
    // terminal that tmux draws into.
    #expect(TmuxLaunch.attach(session: SessionID(12), tmux: "/usr/bin/tmux", mode: .plain) == "'/usr/bin/tmux' -u attach-session -t '$12'")
    #expect(TmuxLaunch.attach(session: "my work", mode: .plain) == "'tmux' -u attach-session -t '=my work'")
    #expect(TmuxLaunch.create(session: "amber-fox", mode: .plain) == "'tmux' -u new-session -s 'amber-fox'")
    let plain = TmuxLaunch.plainRequest("x", size: TerminalSize(columns: 100, rows: 30)!)
    #expect(plain.command == "x" && plain.terminal == PseudoTerminal(term: "xterm-256color", size: TerminalSize(columns: 100, rows: 30)!))
    #expect(TmuxLaunch.create(session: "amber-fox", tmux: "/opt/homebrew/bin/tmux")
        == "'/opt/homebrew/bin/tmux' -u -CC new-session -s 'amber-fox'")
}

@Test func buildsCommands() throws {
    let pane = PaneID(3)
    #expect(TmuxCommand.resize(try #require(TerminalSize(columns: 100, rows: 30))) == "refresh-client -C 100,30")
    #expect(TmuxCommand.sendKeys(Array("hi\r".utf8), to: pane) == ["send-keys -t %3 -H 68 69 0d"])
    #expect(TmuxCommand.sendKeys([0, 255, 10, 27], to: pane, bytesPerCommand: 3)
        == ["send-keys -t %3 -H 00 ff 0a", "send-keys -t %3 -H 1b"])
    #expect(TmuxCommand.sendKeys([UInt8](), to: pane).isEmpty)
    #expect(TmuxCommand.capture(pane) == "capture-pane -p -e -J -t %3")
    #expect(TmuxCommand.capture(pane, history: 500) == "capture-pane -p -e -J -t %3 -S -500")
    #expect(TmuxCommand.capture(pane, history: nil, alternateScreen: true) == "capture-pane -p -e -J -t %3 -a -S -")
    #expect(TmuxCommand.pauseAfter(seconds: 2) == "refresh-client -f pause-after=2")
    #expect(TmuxCommand.resume(pane) == #"refresh-client -A "%3:continue""#)
    #expect(TmuxCommand.paste("a\nb", into: pane) == [
        #"set-buffer -b "ownterm-paste" -- "a\012b""#,
        #"paste-buffer -p -r -d -b "ownterm-paste" -t %3"#,
    ])
    #expect(TmuxCommand.paste("abcdé", into: pane, charactersPerCommand: 2) == [
        #"set-buffer -b "ownterm-paste" -- "ab""#,
        #"set-buffer -a -b "ownterm-paste" -- "cd""#,
        #"set-buffer -a -b "ownterm-paste" -- "é""#,
        #"paste-buffer -p -r -d -b "ownterm-paste" -t %3"#,
    ])
    #expect(TmuxCommand.paste("", into: pane).isEmpty)
    let info = try #require(PaneInfo(line: "%3 @1 100 30 1 0 24 2"))
    #expect(info.pane == pane && info.window == WindowID(1) && info.size.columns == 100 && info.size.rows == 30)
    #expect(info.isActive && !info.alternateScreen && info.cursorColumn == 24 && info.cursorRow == 2)
    #expect(PaneInfo(line: "%3 @1 0 30 1 0 24 2") == nil)
}
