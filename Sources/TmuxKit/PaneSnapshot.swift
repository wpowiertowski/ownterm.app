import Core

/// What tmux knows about a pane besides its text: size, cursor and the modes the program
/// in it has set. Together with the pane's text this lets a terminal show the pane as it
/// is, without having seen the output that made it so.
public struct PaneState: Equatable, Sendable {
    public var pane: PaneID
    public var size: TerminalSize
    /// Lines that have scrolled off the top of the pane.
    public var historyLines: Int
    /// Whether the pane shows the alternate screen, as under vim or htop.
    public var alternateScreen: Bool
    /// The cursor's column and row, counted from 0.
    public var cursorColumn: Int
    public var cursorRow: Int
    /// Where the cursor was on the main screen when the program changed to the alternate
    /// one. Only with `alternateScreen`.
    public var savedCursorColumn: Int
    public var savedCursorRow: Int
    public var cursorVisible: Bool
    public var insertMode: Bool
    /// Application cursor keys: the arrow keys send `ESC O A` and not `ESC [ A`.
    public var applicationCursorKeys: Bool
    public var applicationKeypad: Bool
    public var autoWrap: Bool
    public var originMode: Bool
    public var mouse: Mouse
    public var mouseSGR: Bool
    public var mouseUTF8: Bool
    /// The scrolling region's first and last row, counted from 0.
    public var scrollTop: Int
    public var scrollBottom: Int
    /// The columns of the tab stops, counted from 0. `nil` when tmux did not say.
    public var tabStops: [Int]?
    public var title: String

    /// Which presses and moves the program wants reported.
    public enum Mouse: Equatable, Sendable {
        case off
        /// Presses and releases (mode 1000).
        case buttons
        /// Also moves with a button held (mode 1002).
        case drag
        /// Every move (mode 1003).
        case all
    }

    // Colons between the fields, since none of these values holds one; the title is
    // last and may hold anything. A name that a tmux version does not know gives an
    // empty field, which a separator of spaces would hide.
    static let fields = [
        "pane_id", "pane_width", "pane_height", "history_size", "alternate_on",
        "cursor_x", "cursor_y", "alternate_saved_x", "alternate_saved_y",
        "cursor_flag", "insert_flag", "keypad_cursor_flag", "keypad_flag", "wrap_flag", "origin_flag",
        "mouse_standard_flag", "mouse_button_flag", "mouse_all_flag", "mouse_sgr_flag", "mouse_utf8_flag",
        "scroll_region_upper", "scroll_region_lower", "pane_tabs", "pane_title",
    ]
    static let format = fields.map { "#{\($0)}" }.joined(separator: ":")

    /// Reads the reply to `display-message -p` with `format`. `nil` for a line in
    /// another form.
    public init?(line: String) {
        let parts = line.split(separator: ":", maxSplits: Self.fields.count - 1, omittingEmptySubsequences: false)
        guard parts.count == Self.fields.count, parts[0].first == "%", let pane = Int(parts[0].dropFirst()),
              let columns = Int(parts[1]), let rows = Int(parts[2]), let size = TerminalSize(columns: columns, rows: rows),
              let column = Int(parts[5]), let row = Int(parts[6])
        else { return nil }
        func flag(_ index: Int, default value: Bool = false) -> Bool { parts[index].isEmpty ? value : parts[index] == "1" }
        self.pane = PaneID(pane)
        self.size = size
        historyLines = Int(parts[3]) ?? 0
        alternateScreen = flag(4)
        cursorColumn = min(max(column, 0), columns - 1)
        cursorRow = min(max(row, 0), rows - 1)
        // Without an alternate screen tmux prints the largest unsigned number here.
        savedCursorColumn = Int(parts[7]).map { min(max($0, 0), columns - 1) } ?? 0
        savedCursorRow = Int(parts[8]).map { min(max($0, 0), rows - 1) } ?? 0
        cursorVisible = flag(9, default: true)
        insertMode = flag(10)
        applicationCursorKeys = flag(11)
        applicationKeypad = flag(12)
        autoWrap = flag(13, default: true)
        originMode = flag(14)
        mouse = flag(17) ? .all : flag(16) ? .drag : flag(15) ? .buttons : .off
        mouseSGR = flag(18)
        mouseUTF8 = flag(19)
        let top = Int(parts[20]) ?? 0, bottom = Int(parts[21]) ?? rows - 1
        let region = top >= 0 && top < bottom && bottom < rows
        scrollTop = region ? top : 0
        scrollBottom = region ? bottom : rows - 1
        tabStops = parts[22].isEmpty ? nil : parts[22].split(separator: ",").compactMap { Int($0) }
        title = String(parts[23])
    }
}

/// A pane at one moment: its state and its text, as `TmuxCommand.snapshot` asks for them.
public struct PaneSnapshot: Equatable, Sendable {
    public var state: PaneState
    /// The visible screen, one element for each line of text. A line that was wrapped
    /// over several rows is one element. With colours and attributes as escape sequences.
    public var screen: [[UInt8]]
    /// The main screen behind the alternate one; empty without an alternate screen.
    public var mainScreen: [[UInt8]]
    /// The lines above the screen, oldest first.
    public var history: [[UInt8]]

    public init(state: PaneState, screen: [[UInt8]], mainScreen: [[UInt8]] = [], history: [[UInt8]] = []) {
        self.state = state
        self.screen = screen
        self.mainScreen = mainScreen
        self.history = history
    }

    /// Reads the replies to `TmuxCommand.snapshot`. `nil` if they are not its four
    /// replies, as when the pane is gone.
    public init?(replies: [CommandReply]) {
        guard replies.count == TmuxCommand.snapshotParts, !replies.contains(where: \.isError),
              let line = replies[0].text.first, let state = PaneState(line: line)
        else { return nil }
        self.state = state
        screen = replies[1].lines
        mainScreen = state.alternateScreen ? replies[2].lines : []
        // With no history tmux turns the range around and prints the first row of the
        // screen here.
        history = state.historyLines > 0 ? replies[3].lines : []
    }
}

extension TmuxCommand {
    /// How many commands, and so replies, `snapshot` has.
    public static let snapshotParts = 4

    /// One line that asks for a pane's state, its screen, the main screen behind an
    /// alternate one, and up to `history` lines above the screen. Send it with
    /// `TmuxControlClient.send(_:parts:answer:)` and read the replies with
    /// `PaneSnapshot.init(replies:)`.
    ///
    /// It is one line because tmux runs the commands of a line with nothing in between:
    /// no output of the pane falls between the state and the text. The history comes
    /// last and separately, because only the screen's rows have a known position.
    public static func snapshot(of pane: PaneID, history: Int) -> String {
        let capture = "capture-pane -p -e -J -t \(pane)"
        return [
            "display-message -p -t \(pane) \(TmuxQuote.argument(PaneState.format))",
            "\(capture) -S 0",
            // Quiet: without an alternate screen this prints nothing and does not fail.
            "\(capture) -q -a -S 0",
            "\(capture) -S -\(max(history, 1)) -E -1",
        ].joined(separator: " ; ")
    }

    /// The pane the attached client shows: the active pane of the session's current
    /// window. The reply is one line, such as `%3`.
    public static let currentPane = "display-message -p \(TmuxQuote.argument("#{pane_id}"))"
}
