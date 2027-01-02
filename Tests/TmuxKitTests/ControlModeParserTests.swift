import Testing
@testable import TmuxKit

private func events(_ text: String) throws -> [ControlModeEvent] {
    var parser = ControlModeParser()
    return try parser.consume(Array(text.utf8))
}

private func reply(_ number: Int, fromClient: Bool = true, isError: Bool = false, _ lines: [String]) -> ControlModeEvent {
    .reply(CommandReply(number: number, fromClient: fromClient, isError: isError, lines: lines.map { Array($0.utf8) }))
}

// The transcripts are what tmux 3.4 sent over an SSH channel without a terminal.
@Test func readsTheStartOfANewSession() throws {
    let transcript = """
        %begin 1798859182 264 0
        %end 1798859182 264 0
        %window-add @0
        %sessions-changed
        %session-changed $0 amber-fox
        %begin 1798859182 270 1
        $0:1:1:1798859182:1798859182:amber-fox
        %end 1798859182 270 1
        %output %0 \\033[?2004h$\\040
        %layout-change @0 a87d,100x30,0,0,0 a87d,100x30,0,0,0 *

        """
    #expect(try events(transcript) == [
        reply(264, fromClient: false, []),
        .windowAdded(WindowID(0)),
        .sessionsChanged,
        .sessionChanged(SessionID(0), name: "amber-fox"),
        reply(270, ["$0:1:1:1798859182:1798859182:amber-fox"]),
        .output(PaneID(0), Array("\u{1B}[?2004h$ ".utf8), age: nil),
        .layoutChanged(WindowID(0), layout: "a87d,100x30,0,0,0 a87d,100x30,0,0,0 *"),
    ])
}

@Test func readsTheStreamOfATerminal() throws {
    // `tmux -CC` on a terminal, as the app runs it: an opening sequence, a carriage
    // return before each line feed, and a closing sequence after %exit.
    let transcript = "\u{1B}P1000p%begin 1798860637 264 0\r\n%end 1798860637 264 0\r\n"
        + "%session-changed $0 cc1\r\n%output %0 hi\\015\\012\r\n"
        + "%begin 1798860640 275 1\r\nownterm@host:~$ echo hi\r\nhi\r\n\r\n%end 1798860640 275 1\r\n"
        + "%exit\r\n\u{1B}\\"
    #expect(try events(transcript) == [
        reply(264, fromClient: false, []),
        .sessionChanged(SessionID(0), name: "cc1"),
        .output(PaneID(0), Array("hi\r\n".utf8), age: nil),
        reply(275, ["ownterm@host:~$ echo hi", "hi", ""]),
        .exit(reason: nil),
    ])
}

@Test func readsErrorsAndTheExit() throws {
    let transcript = """
        %begin 1798859184 275 1
        parse error: unknown command: bogus-command
        %error 1798859184 275 1
        %begin 1798859187 283 0
        duplicate session: amber-fox
        %error 1798859187 283 0
        %exit
        %exit server exited

        """
    #expect(try events(transcript) == [
        reply(275, isError: true, ["parse error: unknown command: bogus-command"]),
        reply(283, fromClient: false, isError: true, ["duplicate session: amber-fox"]),
        .exit(reason: nil),
        .exit(reason: "server exited"),
    ])
}

@Test func aReplyMayHoldLinesThatLookLikeTheProtocol() throws {
    // Pane contents can be anything, so only the closing line with the block's own
    // numbers ends it.
    let transcript = """
        %begin 10 5 1
        %output %0 not a notification
        %end 10 4 1
        %begin 11 6 1

        %end 10 5 1
        %window-close @3

        """
    #expect(try events(transcript) == [
        reply(5, ["%output %0 not a notification", "%end 10 4 1", "%begin 11 6 1", ""]),
        .windowClosed(WindowID(3)),
    ])
}

@Test func readsOutputWithFlowControl() throws {
    let transcript = """
        %extended-output %2 1234 : a : b\\015\\012
        %extended-output %2 0 : 
        %pause %2
        %continue %2
        %output %7 
        %output %7 caf\u{E9} \u{1F600}

        """
    #expect(try events(transcript) == [
        .output(PaneID(2), Array("a : b\r\n".utf8), age: 1234),
        .output(PaneID(2), [], age: 0),
        .paused(PaneID(2)),
        .continued(PaneID(2)),
        .output(PaneID(7), [], age: nil),
        .output(PaneID(7), Array("caf\u{E9} \u{1F600}".utf8), age: nil),
    ])
}

@Test func readsTheOtherNotifications() throws {
    let transcript = """
        %session-renamed $1 new name
        %session-renamed plain
        %window-renamed @2 logs: tail
        %window-pane-changed @2 %5
        %session-window-changed $1 @2
        %paste-buffer-changed ownterm-paste
        %client-detached /dev/pts/3

        """
    #expect(try events(transcript) == [
        .sessionRenamed(SessionID(1), name: "new name"),
        .sessionRenamed(nil, name: "plain"),
        .windowRenamed(WindowID(2), name: "logs: tail"),
        .windowPaneChanged(WindowID(2), PaneID(5)),
        .sessionWindowChanged(SessionID(1), WindowID(2)),
        .other(name: "%paste-buffer-changed", arguments: "ownterm-paste"),
        .other(name: "%client-detached", arguments: "/dev/pts/3"),
    ])
}

@Test func reportsLinesItCannotRead() throws {
    let transcript = """
        bash: tmux: command not found
        %output pane text
        %output %1 bad\\9escape
        %window-add 7
        %begin 1 2
        %extended-output %1 12 no colon

        """
    #expect(try events(transcript) == [
        .malformed("bash: tmux: command not found"),
        .malformed("%output pane text"),
        .malformed(#"%output %1 bad\9escape"#),
        .malformed("%window-add 7"),
        .malformed("%begin 1 2"),
        .malformed("%extended-output %1 12 no colon"),
    ])
}

@Test func theSplitOfTheBytesDoesNotMatter() throws {
    let transcript = Array("%begin 1 2 1\nline one\n%end 1 2 1\n%output %0 a\\033b\n%exit\n".utf8)
    let whole = try events(String(decoding: transcript, as: UTF8.self))
    #expect(whole.count == 3)
    for size in [1, 2, 3, 7, 16] {
        var parser = ControlModeParser()
        var seen: [ControlModeEvent] = []
        var start = 0
        while start < transcript.count {
            let end = min(start + size, transcript.count)
            seen += try parser.consume(transcript[start..<end])
            start = end
        }
        #expect(seen == whole, "pieces of \(size)")
    }
    // A line with no end yet gives nothing.
    var parser = ControlModeParser()
    #expect(try parser.consume(Array("%exit".utf8)).isEmpty)
    #expect(try parser.consume(Array("\n".utf8)) == [.exit(reason: nil)])
}

@Test func refusesALineWithoutEnd() {
    var parser = ControlModeParser()
    let piece = [UInt8](repeating: UInt8(ascii: "x"), count: 1 << 20)
    #expect(throws: ControlModeParser.Failure.tooLong) {
        for _ in 0...8 { _ = try parser.consume(piece) }
    }
}
