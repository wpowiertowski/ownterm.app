import Core
import Testing
import TestSupport
@testable import TmuxKit

// What a terminal shows after it has taken a snapshot's output. The terminal is the
// engine the app uses, without a view.

private let small = TerminalSize(columns: 20, rows: 5)!

/// A pane state of 20 by 5 with the values a new pane has, and `changes` by field name.
private func state(_ changes: [String: String] = [:]) -> PaneState {
    var values: [String: String] = [
        "pane_id": "%0", "pane_width": "20", "pane_height": "5", "history_size": "0", "alternate_on": "0",
        "cursor_x": "0", "cursor_y": "0", "alternate_saved_x": "4294967295", "alternate_saved_y": "4294967295",
        "cursor_flag": "1", "insert_flag": "0", "keypad_cursor_flag": "0", "keypad_flag": "0", "wrap_flag": "1",
        "origin_flag": "0", "mouse_standard_flag": "0", "mouse_button_flag": "0", "mouse_all_flag": "0",
        "mouse_sgr_flag": "0", "mouse_utf8_flag": "0", "scroll_region_upper": "0", "scroll_region_lower": "4",
        "pane_tabs": "8,16", "pane_title": "",
    ]
    for (name, value) in changes {
        precondition(values[name] != nil, "no field \(name)")
        values[name] = value
    }
    return PaneState(line: PaneState.fields.map { values[$0]! }.joined(separator: ":"))!
}

private func lines(_ text: [String]) -> [[UInt8]] { text.map { Array($0.utf8) } }

/// A terminal that has taken the snapshot.
private func restored(_ state: PaneState, screen: [String], mainScreen: [String] = [], history: [String] = []) -> TerminalScreen {
    var state = state
    state.historyLines = history.count
    let snapshot = PaneSnapshot(state: state, screen: lines(screen), mainScreen: lines(mainScreen), history: lines(history))
    let terminal = TerminalScreen(size: state.size)
    terminal.feed(PaneRestore.output(for: snapshot))
    return terminal
}

private let escape = "\u{1B}"

@Test func showsTheScreenAndTheCursor() {
    let terminal = restored(state(["cursor_x": "3", "cursor_y": "1"]), screen: ["one", "two", "", "", ""])
    #expect(terminal.rows == ["one", "two", "", "", ""])
    #expect(terminal.cursor == (3, 1))
    #expect(terminal.history.isEmpty)
    #expect(!terminal.alternateScreen && !terminal.applicationCursorKeys && !terminal.mouseReporting)

    // The pane's later output goes where the program's cursor is.
    terminal.feed(Array("!\r\nnext".utf8))
    #expect(terminal.rows == ["one", "two!", "next", "", ""])
}

@Test func putsTheHistoryAboveTheScreen() {
    // Less history than the screen has rows, and more.
    for count in [1, 3, 4, 5, 12] {
        let history = (1...count).map { "old \($0)" }
        let terminal = restored(state(["cursor_x": "2", "cursor_y": "4"]), screen: ["a", "b", "c", "d", "$ "], history: history)
        #expect(terminal.history == history, "\(count) lines")
        #expect(terminal.rows == ["a", "b", "c", "d", "$"], "\(count) lines")
        #expect(terminal.cursor == (2, 4))
    }
}

@Test func aLongLineTakesTheRowsItTook() {
    // tmux gives a line that was wrapped as one line. The terminal wraps it again and
    // knows that the rows belong together.
    let long = String(repeating: "x", count: 45)
    let terminal = restored(state(["cursor_y": "3"]), screen: [long, "$ ", ""], history: ["first", long, "last"])
    let twenty = String(repeating: "x", count: 20)
    #expect(terminal.history == ["first", twenty, twenty, "xxxxx", "last"])
    #expect(terminal.rows == [twenty, twenty, "xxxxx", "$", ""])
    #expect(terminal.wrapped == [true, true, false, false, false])
    #expect(terminal.cursor == (0, 3))
}

@Test func aLineThatFillsTheWidthLeavesNoEmptyRow() {
    let full = String(repeating: "=", count: 20)
    let double = String(repeating: "#", count: 40)
    let terminal = restored(state(["cursor_y": "4"]), screen: [full, "a", double, "$ "],
                            history: ["1", "2", "3", "4", "5", full, "b", double, "c"])
    #expect(terminal.history == ["1", "2", "3", "4", "5", full, "b",
                                 String(repeating: "#", count: 20), String(repeating: "#", count: 20), "c"])
    #expect(terminal.rows == [full, "a", String(repeating: "#", count: 20), String(repeating: "#", count: 20), "$"])
}

@Test func aColouredLineDoesNotColourTheRowsAroundIt() {
    // A line on a blue background that wraps at the bottom of the screen: the terminal
    // gives the new row the colour of the moment. Only the text's cells may keep it.
    let blue = "\(escape)[44m" + String(repeating: "b", count: 25) + "\(escape)[49m"
    let terminal = restored(state(["cursor_y": "1"]), screen: ["after", "$ ", "", "", ""],
                            history: ["1", "2", "3", "4", "5", "6", blue, "plain"])
    #expect(terminal.history.suffix(3) == [String(repeating: "b", count: 20), "bbbbb", "plain"])
    let tail = terminal.history.count - 2
    #expect(terminal.defaultColours(historyRow: tail, column: 2).background == false)
    #expect(terminal.defaultColours(historyRow: tail, column: 5).background)
    #expect(terminal.defaultColours(historyRow: tail, column: 19).background)
    #expect(terminal.defaultColours(historyRow: tail + 1, column: 0).background)
    #expect(terminal.defaultColours(historyRow: tail + 1, column: 19).background)
    for row in 0..<5 { #expect(terminal.defaultColours(row: row, column: 10).background, "row \(row)") }
}

@Test func coloursCarryFromOneLineToTheNextAsTmuxWritesThem() {
    // tmux writes a colour where it changes, not at the start of each line.
    let terminal = restored(state(["cursor_y": "3"]),
                            screen: ["\(escape)[32mgreen", "more", "\(escape)[39mplain", "$ ", ""],
                            history: ["\(escape)[1m\(escape)[31mred", "still", "\(escape)[0mnone"])
    #expect(terminal.history == ["red", "still", "none"])
    #expect(terminal.defaultColours(historyRow: 0, column: 0).foreground == false)
    #expect(terminal.defaultColours(historyRow: 1, column: 0).foreground == false)
    #expect(terminal.defaultColours(historyRow: 2, column: 0).foreground)
    // The history's colours end with the history.
    #expect(terminal.defaultColours(row: 0, column: 0).foreground == false)
    #expect(terminal.defaultColours(row: 1, column: 0).foreground == false)
    #expect(terminal.defaultColours(row: 2, column: 0).foreground)
    // And the screen's do not reach what the program writes next.
    terminal.feed(Array("typed".utf8))
    #expect(terminal.rows[3] == "typed")
    #expect(terminal.defaultColours(row: 3, column: 0).foreground)
}

@Test func wideCharactersAndJoinedOnesAreCountedAsTheTerminalCountsThem() {
    // Ten wide characters fill 20 columns; nine and an "a" leave one free, so the "a"
    // line does not end in the last column.
    let ten = String(repeating: "\u{65E5}", count: 10)
    let accents = String(repeating: "e\u{301}", count: 20)
    let terminal = restored(state(["cursor_y": "2"]), screen: [ten, accents, "$ ", "", ""],
                            history: ["1", "2", "3", "4", "5", ten, accents, "end"])
    #expect(terminal.history.suffix(3) == [ten, accents, "end"])
    #expect(terminal.rows == [ten, accents, "$", "", ""])
}

@Test func theAlternateScreenIsInFrontOfTheMainOne() {
    let vim = state(["alternate_on": "1", "cursor_x": "2", "cursor_y": "1", "alternate_saved_x": "5", "alternate_saved_y": "3",
                     "keypad_cursor_flag": "1", "keypad_flag": "1"])
    let terminal = restored(vim, screen: ["text", "~", "~", "~", "\"file\" 1L"],
                            mainScreen: ["$ ls", "a b", "$ vi file", "", ""], history: ["earlier"])
    #expect(terminal.alternateScreen && terminal.applicationCursorKeys)
    #expect(terminal.rows == ["text", "~", "~", "~", "\"file\" 1L"])
    #expect(terminal.cursor == (2, 1))

    // What vim writes when it is left: the keys back to normal, the main screen back.
    terminal.feed(Array("\(escape)[?1l\(escape)>\(escape)[?1049l".utf8))
    #expect(!terminal.alternateScreen && !terminal.applicationCursorKeys)
    #expect(terminal.rows == ["$ ls", "a b", "$ vi file", "", ""])
    #expect(terminal.cursor == (5, 3))
    #expect(terminal.history == ["earlier"])
}

@Test func setsTheModesTheProgramHadSet() {
    let region = restored(state(["scroll_region_upper": "1", "scroll_region_lower": "3", "cursor_y": "3"]),
                          screen: ["top", "a", "b", "c", "bottom"])
    #expect(region.cursor == (0, 3))
    // A line feed at the region's end scrolls the region and nothing else.
    region.feed([0x0A])
    #expect(region.rows == ["top", "b", "c", "", "bottom"])

    let mouse = restored(state(["mouse_button_flag": "1", "mouse_sgr_flag": "1", "pane_title": "a \u{7}title"]),
                         screen: ["", "", "", "", ""])
    #expect(mouse.mouseReporting)
    #expect(mouse.title == "a title")

    // Tab stops other than every eighth column.
    let tabs = restored(state(["pane_tabs": "3,10"]), screen: ["", "", "", "", ""])
    tabs.feed(Array("\ta\tb".utf8))
    #expect(tabs.rows[0] == "   a      b")

    // No wrapping: what does not fit stays on the row.
    let unwrapped = restored(state(["wrap_flag": "0"]), screen: ["", "", "", "", ""])
    unwrapped.feed(Array(String(repeating: "z", count: 30).utf8))
    #expect(unwrapped.rows == [String(repeating: "z", count: 20), "", "", "", ""])
    #expect(unwrapped.cursor.row == 0)

    // Insert mode: what is written pushes the rest of the row along.
    let insert = restored(state(["insert_flag": "1", "cursor_x": "1"]), screen: ["ac", "", "", "", ""])
    insert.feed(Array("b".utf8))
    #expect(insert.rows[0] == "abc")

    // Origin mode: the cursor's row is counted from the region's top.
    let origin = restored(state(["origin_flag": "1", "scroll_region_upper": "2", "scroll_region_lower": "4",
                                 "cursor_x": "1", "cursor_y": "3"]), screen: ["", "", "", "", ""])
    origin.feed(Array("o".utf8))
    #expect(origin.rows == ["", "", "", " o", ""])
}
