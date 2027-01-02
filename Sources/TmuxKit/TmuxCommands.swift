import Core
import Foundation

/// Quoting for the two parsers a tmux command passes through.
public enum TmuxQuote {
    /// One argument for tmux's own command parser, as used on a control-mode line.
    ///
    /// The argument is put in double quotes. Inside them tmux reads `\\`, `\"` and `\$`
    /// as the character itself and `\` with three octal digits as a byte, which is how
    /// control characters travel: a control-mode line cannot hold a line break.
    public static func argument(_ text: String) -> String {
        var quoted = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\\": quoted += "\\\\"
            case "\"": quoted += "\\\""
            case "$": quoted += "\\$"
            case _ where scalar.value < 0x20 || scalar.value == 0x7F:
                let octal = String(scalar.value, radix: 8)
                quoted += "\\" + String(repeating: "0", count: 3 - octal.count) + octal
            default: quoted.unicodeScalars.append(scalar)
            }
        }
        return quoted + "\""
    }

    /// One argument for the user's shell on the server, in single quotes. Works in sh,
    /// bash, zsh, ksh, dash and fish.
    public static func shell(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// How the app starts tmux in control mode: `tmux -CC` on an SSH channel with a terminal.
///
/// The terminal is what ends the tmux client when the connection is lost: the server's
/// side of it closes, and the kernel hangs the client up. Without a terminal (`tmux -C`
/// on plain pipes) a client whose connection ends while a pane is writing stays behind
/// as a process, and a tmux server with such a client can no longer exit: after the last
/// session closes it refuses every new one with "server exited unexpectedly". Tested
/// against tmux 3.4 (`aLostConnectionLeavesNoClientBehind`).
public enum TmuxLaunch {
    /// The terminal for the channel. tmux draws nothing on it, but refuses to start
    /// with a terminal type the server does not know, and every system knows `dumb`.
    /// The size is not used: the client tells tmux its size with `TmuxCommand.resize`.
    public static let terminal = PseudoTerminal(term: "dumb", size: TerminalSize(columns: 80, rows: 24)!)

    /// The channel request for one of the commands below.
    public static func request(_ command: String) -> ChannelRequest {
        ChannelRequest(command: command, terminal: terminal)
    }

    /// Attaches to a session the probe has just listed. The number always finds its
    /// session, whatever the name holds.
    public static func attach(session id: SessionID, tmux path: String = "tmux", mode: Mode = .control) -> String {
        "\(TmuxQuote.shell(path)) \(mode.flags) attach-session -t \(TmuxQuote.shell(id.description))"
    }

    /// Attaches to the session with exactly this name. The `=` stops tmux from matching
    /// the name as a prefix or pattern.
    ///
    /// This finds every session whose name the app could have made (`SessionName`), and
    /// so serves a reconnect, which knows the name and not the number. It does not find
    /// a session whose name holds a `$` before a letter: tmux stores and lists such a
    /// name with backslashes, and then matches neither form (tmux 3.4). The chooser
    /// attaches by number for that reason.
    public static func attach(session name: String, tmux path: String = "tmux", mode: Mode = .control) -> String {
        "\(TmuxQuote.shell(path)) \(mode.flags) attach-session -t \(TmuxQuote.shell("=" + name))"
    }

    /// Creates a session. Without `-A`, so a name that exists is an error and never a
    /// silent attach to a session the user did not pick.
    public static func create(session name: String, tmux path: String = "tmux", mode: Mode = .control) -> String {
        "\(TmuxQuote.shell(path)) \(mode.flags) new-session -s \(TmuxQuote.shell(name))"
    }

    /// How tmux talks to the app.
    public enum Mode: Sendable {
        /// The control protocol, for tmux 3.2 and later. Run with `request`.
        case control
        /// tmux draws its own screen into the app's terminal, for an older tmux. Run
        /// with `plainRequest`.
        case plain

        var flags: String {
            switch self {
            case .control: "-u -CC"
            case .plain: "-u"
            }
        }
    }

    /// The channel request for a command in plain mode: a terminal of the size the
    /// app's terminal has, which tmux draws into.
    public static func plainRequest(_ command: String, size: TerminalSize) -> ChannelRequest {
        ChannelRequest(command: command, terminal: PseudoTerminal(size: size))
    }
}

/// Command lines for `TmuxControlClient.command`.
public enum TmuxCommand {
    /// Tells tmux the size of this client's terminal.
    public static func resize(_ size: TerminalSize) -> String {
        "refresh-client -C \(size.columns),\(size.rows)"
    }

    /// Types bytes into a pane, as hexadecimal so that no byte is read as a key name.
    /// A long input becomes several commands, so that no line grows without bound.
    public static func sendKeys(_ bytes: some Collection<UInt8>, to pane: PaneID, bytesPerCommand: Int = 512) -> [String] {
        var commands: [String] = []
        var rest = bytes[...]
        while !rest.isEmpty {
            let piece = rest.prefix(max(1, bytesPerCommand))
            rest = rest.dropFirst(piece.count)
            let hex = piece.map { byte in
                let digits = String(byte, radix: 16)
                return digits.count == 1 ? "0" + digits : digits
            }
            commands.append("send-keys -t \(pane) -H " + hex.joined(separator: " "))
        }
        return commands
    }

    /// Prints a pane's contents: the visible screen, and with `history` also up to that
    /// many lines above it (`nil` for all of them). Colours and attributes are kept as
    /// escape sequences, and a line that was wrapped comes as one line.
    public static func capture(_ pane: PaneID, history: Int? = 0, alternateScreen: Bool = false) -> String {
        var command = "capture-pane -p -e -J -t \(pane)"
        if alternateScreen { command += " -a" }
        if let history {
            if history > 0 { command += " -S -\(history)" }
        } else {
            command += " -S -"
        }
        return command
    }

    /// Turns flow control on: tmux pauses a pane when this client is more than `seconds`
    /// behind its output, and says `%pause`. Needs tmux 3.2.
    ///
    /// Without it tmux holds back a program whose only clients are control clients that
    /// are not keeping up, but once another kind of client is attached it keeps all the
    /// output for a slow control client in memory, and drops the client after five
    /// minutes. With it, tmux 3.4 can stop writing to the client altogether
    /// (`TmuxEnd.unresponsive`), which the client notices and reports.
    public static func pauseAfter(seconds: Int) -> String {
        "refresh-client -f pause-after=\(max(1, seconds))"
    }

    /// Asks for a paused pane's output again. tmux writes `%continue` and the pane as the
    /// one line of this command's reply, not as a notification; the reply is empty when
    /// the pane was not paused. What the pane wrote while paused is not sent.
    public static func resume(_ pane: PaneID) -> String {
        "refresh-client -A \(TmuxQuote.argument("\(pane):continue"))"
    }

    /// The commands that paste text into a pane: store it in a named buffer, piece by
    /// piece so that no line grows without bound, then paste and delete the buffer.
    /// `-p` makes tmux wrap the text in bracketed-paste markers when the program in the
    /// pane asked for them, and `-r` keeps line breaks as they are. Empty text gives no
    /// commands.
    public static func paste(_ text: String, into pane: PaneID, buffer: String = "ownterm-paste",
                             charactersPerCommand: Int = 512) -> [String] {
        var commands: [String] = []
        var rest = text[...]
        while !rest.isEmpty {
            let piece = rest.prefix(max(1, charactersPerCommand))
            rest = rest.dropFirst(piece.count)
            // The first piece replaces what an earlier, unfinished paste left behind.
            let append = commands.isEmpty ? "" : "-a "
            commands.append("set-buffer \(append)-b \(TmuxQuote.argument(buffer)) -- \(TmuxQuote.argument(String(piece)))")
        }
        if !commands.isEmpty {
            commands.append("paste-buffer -p -r -d -b \(TmuxQuote.argument(buffer)) -t \(pane)")
        }
        return commands
    }

    /// The panes of the attached session, one per line, in the form `PaneInfo` reads.
    public static let listPanes = "list-panes -s -F \(TmuxQuote.argument(PaneInfo.format))"

    /// Leaves the session running and ends this client. tmux then says `%exit`.
    public static let detach = "detach-client"
}

/// One pane, as `TmuxCommand.listPanes` reports it.
public struct PaneInfo: Hashable, Sendable {
    public let pane: PaneID
    public let window: WindowID
    public let size: TerminalSize
    /// Whether this is the active pane of its window.
    public let isActive: Bool
    /// Whether the pane shows the alternate screen, as under vim or htop.
    public let alternateScreen: Bool
    /// The cursor's column and row, counted from 0.
    public let cursorColumn: Int
    public let cursorRow: Int

    static let format = "#{pane_id} #{window_id} #{pane_width} #{pane_height} #{pane_active} #{alternate_on} #{cursor_x} #{cursor_y}"

    /// Reads one line of the reply. `nil` for a line in another form.
    public init?(line: String) {
        let fields = line.split(separator: " ")
        guard fields.count == 8, fields[0].first == "%", fields[1].first == "@",
              let pane = Int(fields[0].dropFirst()), let window = Int(fields[1].dropFirst()),
              let columns = Int(fields[2]), let rows = Int(fields[3]),
              let size = TerminalSize(columns: columns, rows: rows),
              let column = Int(fields[6]), let row = Int(fields[7])
        else { return nil }
        self.pane = PaneID(pane)
        self.window = WindowID(window)
        self.size = size
        isActive = fields[4] == "1"
        alternateScreen = fields[5] == "1"
        cursorColumn = column
        cursorRow = row
    }
}
