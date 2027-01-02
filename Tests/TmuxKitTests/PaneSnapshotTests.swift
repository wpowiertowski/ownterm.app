import Core
import Testing
@testable import TmuxKit

// The lines are what tmux 3.4 printed for the format in the test container.

@Test func readsAShellsPaneState() throws {
    let state = try #require(PaneState(line: "%0:80:24:37:0:23:5:4294967295:4294967295:1:0:0:0:1:0:0:0:0:0:0:0:23:8,16,24,32,40,48,56,64,72:host: ~/a:b"))
    #expect(state.pane == PaneID(0))
    #expect(state.size == TerminalSize(columns: 80, rows: 24))
    #expect(state.historyLines == 37)
    #expect(!state.alternateScreen)
    #expect(state.cursorColumn == 23 && state.cursorRow == 5)
    #expect(state.cursorVisible && state.autoWrap)
    #expect(!state.insertMode && !state.applicationCursorKeys && !state.applicationKeypad && !state.originMode)
    #expect(state.mouse == .off && !state.mouseSGR && !state.mouseUTF8)
    #expect(state.scrollTop == 0 && state.scrollBottom == 23)
    #expect(state.tabStops == [8, 16, 24, 32, 40, 48, 56, 64, 72])
    // The title is last, so that it may hold the separator.
    #expect(state.title == "host: ~/a:b")
}

@Test func readsAFullScreenProgramsPaneState() throws {
    // vi with the mouse on, in a region of rows 2 to 20.
    let state = try #require(PaneState(line: "%12:100:30:0:1:4:2:17:9:0:1:1:1:0:1:0:1:0:1:0:2:20::"))
    #expect(state.pane == PaneID(12))
    #expect(state.alternateScreen)
    #expect(state.cursorColumn == 4 && state.cursorRow == 2)
    #expect(state.savedCursorColumn == 17 && state.savedCursorRow == 9)
    #expect(!state.cursorVisible && !state.autoWrap)
    #expect(state.insertMode && state.applicationCursorKeys && state.applicationKeypad && state.originMode)
    #expect(state.mouse == .drag && state.mouseSGR && !state.mouseUTF8)
    #expect(state.scrollTop == 2 && state.scrollBottom == 20)
    #expect(state.tabStops == nil)
    #expect(state.title.isEmpty)
    #expect(PaneState(line: "%1:80:24:0:0:0:0:0:0:1:0:0:0:1:0:1:0:0:0:0:0:23::")?.mouse == .buttons)
    #expect(PaneState(line: "%1:80:24:0:0:0:0:0:0:1:0:0:0:1:0:1:1:1:0:1:0:23::")?.mouse == .all)
}

@Test func aTmuxThatDoesNotKnowAFieldLeavesItsDefault() throws {
    // An unknown name in a format gives nothing. The flags then mean what a terminal
    // starts with: a visible cursor, lines that wrap, the whole screen as the region.
    let state = try #require(PaneState(line: "%3:80:24::0:0:0:::::::::::::::::"))
    #expect(state.historyLines == 0)
    #expect(state.cursorVisible && state.autoWrap && !state.insertMode)
    #expect(state.scrollTop == 0 && state.scrollBottom == 23)
    // A region that cannot be one is not used, and a cursor outside the pane is moved in.
    let odd = try #require(PaneState(line: "%3:80:24:0:0:200:90:0:0:1:0:0:0:1:0:0:0:0:0:0:30:2::"))
    #expect(odd.scrollTop == 0 && odd.scrollBottom == 23)
    #expect(odd.cursorColumn == 79 && odd.cursorRow == 23)
}

@Test func refusesALineThatIsNotAPaneState() {
    // What tmux prints for a pane that is gone: every field empty.
    #expect(PaneState(line: ":::::::::::::::::::::::") == nil)
    #expect(PaneState(line: "") == nil)
    #expect(PaneState(line: "%0:80:24") == nil)
    #expect(PaneState(line: "@0:80:24:0:0:0:0:0:0:1:0:0:0:1:0:0:0:0:0:0:0:23::") == nil)
    #expect(PaneState(line: "%0:0:24:0:0:0:0:0:0:1:0:0:0:1:0:0:0:0:0:0:0:23::") == nil)
}

private func reply(_ lines: [String], isError: Bool = false) -> CommandReply {
    CommandReply(number: 1, fromClient: true, isError: isError, lines: lines.map { Array($0.utf8) })
}

@Test func readsASnapshotFromItsFourReplies() throws {
    let shell = "%0:80:24:2:0:2:1:4294967295:4294967295:1:0:0:0:1:0:0:0:0:0:0:0:23:8,16:t"
    let snapshot = try #require(PaneSnapshot(replies: [reply([shell]), reply(["$ ls", "$ "]), reply([""]), reply(["old 1", "old 2"])]))
    #expect(snapshot.screen == [Array("$ ls".utf8), Array("$ ".utf8)])
    // No alternate screen: the quiet capture's empty line is not a main screen.
    #expect(snapshot.mainScreen.isEmpty)
    #expect(snapshot.history == [Array("old 1".utf8), Array("old 2".utf8)])

    // With no history tmux prints the screen's first row for the range above the screen.
    let empty = shell.replacingOccurrences(of: "%0:80:24:2:", with: "%0:80:24:0:")
    #expect(try #require(PaneSnapshot(replies: [reply([empty]), reply(["$ "]), reply([""]), reply(["$ "])])).history.isEmpty)

    let full = "%0:80:24:0:1:0:0:3:4:1:0:0:0:1:0:0:0:0:0:0:0:23:8,16:t"
    let behind = try #require(PaneSnapshot(replies: [reply([full]), reply(["~"]), reply(["$ vi"]), reply(["~"])]))
    #expect(behind.mainScreen == [Array("$ vi".utf8)])

    // Fewer replies, as after a command that failed, or an error among them.
    #expect(PaneSnapshot(replies: [reply([shell]), reply(["$ "])]) == nil)
    #expect(PaneSnapshot(replies: [reply([shell]), reply(["$ "]), reply([""]), reply(["no such pane"], isError: true)]) == nil)
    #expect(PaneSnapshot(replies: [reply([""]), reply([""]), reply([""]), reply([""])]) == nil)
}

@Test func theSnapshotIsOneLineOfFourCommands() {
    let line = TmuxCommand.snapshot(of: PaneID(7), history: 500)
    let parts = line.components(separatedBy: " ; ")
    #expect(parts.count == TmuxCommand.snapshotParts)
    #expect(parts[0].hasPrefix("display-message -p -t %7 ") && parts[0].contains("#{pane_id}:#{pane_width}:#{pane_height}:"))
    #expect(parts[0].hasSuffix("#{pane_title}\"") || parts[0].hasSuffix("#{pane_title}'"))
    #expect(Array(parts.dropFirst()) == [
        "capture-pane -p -e -J -t %7 -S 0",
        "capture-pane -p -e -J -t %7 -q -a -S 0",
        "capture-pane -p -e -J -t %7 -S -500 -E -1",
    ])
    #expect(!line.contains("\n"))
}
