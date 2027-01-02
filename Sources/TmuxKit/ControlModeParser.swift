/// A tmux pane, as tmux names it: `%` and a number.
public struct PaneID: Hashable, Sendable, CustomStringConvertible {
    public let number: Int
    public init(_ number: Int) { self.number = number }
    public var description: String { "%\(number)" }
}

/// A tmux window, as tmux names it: `@` and a number.
public struct WindowID: Hashable, Sendable, CustomStringConvertible {
    public let number: Int
    public init(_ number: Int) { self.number = number }
    public var description: String { "@\(number)" }
}

/// A tmux session, as tmux names it: `$` and a number. The number is not reused while
/// the tmux server runs, but a restarted server starts again at 0.
public struct SessionID: Hashable, Sendable, CustomStringConvertible {
    public let number: Int
    public init(_ number: Int) { self.number = number }
    public var description: String { "$\(number)" }
}

/// The reply to one command: the lines between `%begin` and `%end` or `%error`.
public struct CommandReply: Equatable, Sendable {
    /// tmux's number for the command.
    public let number: Int
    /// True for a command this client sent; false for the command that started the
    /// client (`attach-session` or `new-session`).
    public let fromClient: Bool
    /// True when the block ended with `%error`. The lines are then tmux's message.
    public let isError: Bool
    /// The lines without their line breaks. Pane contents need not be valid UTF-8.
    public let lines: [[UInt8]]

    public init(number: Int, fromClient: Bool, isError: Bool, lines: [[UInt8]]) {
        self.number = number
        self.fromClient = fromClient
        self.isError = isError
        self.lines = lines
    }

    /// The lines as text. Bytes that are not UTF-8 become U+FFFD.
    public var text: [String] { lines.map { String(decoding: $0, as: UTF8.self) } }
}

/// One thing tmux said in control mode.
public enum ControlModeEvent: Equatable, Sendable {
    case reply(CommandReply)
    /// What a program wrote to a pane, decoded. `age` is set when flow control is on
    /// (`pause-after`): the milliseconds tmux held the output before sending it.
    case output(PaneID, [UInt8], age: Int?)
    /// tmux stopped sending a pane's output because this client fell behind. Output
    /// written while the pane is paused is not sent later: after `TmuxCommand.resume`
    /// the pane's contents have to be captured again.
    case paused(PaneID)
    /// tmux sends a pane's output again. A resume that this client asked for is reported
    /// in that command's reply instead.
    case continued(PaneID)
    /// The client is now attached to this session. Sent once after attaching.
    case sessionChanged(SessionID, name: String)
    /// The attached session has a new name. tmux before 3.4 does not say which session.
    case sessionRenamed(SessionID?, name: String)
    /// A session was created or destroyed on the server.
    case sessionsChanged
    case windowAdded(WindowID)
    case windowClosed(WindowID)
    case windowRenamed(WindowID, name: String)
    /// The active pane of a window changed.
    case windowPaneChanged(WindowID, PaneID)
    /// The current window of a session changed.
    case sessionWindowChanged(SessionID, WindowID)
    /// The arrangement of a window's panes changed. `layout` is tmux's layout text and
    /// what follows it on the line.
    case layoutChanged(WindowID, layout: String)
    /// The client is leaving. tmux gives a reason when it was not asked to leave.
    case exit(reason: String?)
    /// A notification this parser has no case for.
    case other(name: String, arguments: String)
    /// A line that should have been one of the above but could not be read.
    case malformed(String)
}

/// Turns the bytes tmux writes in control mode into events.
///
/// The protocol is lines of text. A command's reply is a block of lines between `%begin`
/// and `%end` or `%error`; any other line starts with `%` and is a notification. Lines
/// inside a block are never read as notifications, because a block may hold a pane's
/// contents, which can be any text. (tmux itself writes one kind of notification inside
/// a block: the `%pause` or `%continue` that a client's own `refresh-client -A` causes.
/// See `TmuxCommand.resume`.)
///
/// The app runs `tmux -CC` on a terminal (see `TmuxLaunch`). There the stream starts
/// with the seven bytes `ESC P 1 0 0 0 p`, every line ends with a carriage return and a
/// line feed, and after `%exit` come `ESC \`. Run with `-C` and no terminal, tmux sends
/// the same lines with a line feed alone and nothing around them. The parser reads both.
/// Observed with tmux 3.4.
public struct ControlModeParser: Sendable {
    public enum Failure: Error, Equatable, Sendable {
        /// A line longer than `lineLimit`, or a reply longer than `replyLimit`. The
        /// server is not behaving like tmux, and reading on would fill memory.
        case tooLong
    }

    /// tmux sends a pane's output in pieces of a few kilobytes. The longest lines are
    /// those of `capture-pane -J`, where one wrapped line of history is one line.
    public static let lineLimit = 8 << 20
    public static let replyLimit = 64 << 20

    private struct Block {
        /// The text after `%begin `, which the closing line repeats.
        let arguments: [UInt8]
        let number: Int
        let fromClient: Bool
        var lines: [[UInt8]] = []
        var size = 0
    }

    /// What `tmux -CC` sends before its first line.
    private static let opening: [UInt8] = [0x1B] + Array("P1000p".utf8)

    private var partial: [UInt8] = []
    private var block: Block?

    public init() {}

    /// Takes the next bytes from tmux, in any split, and returns the events they complete.
    public mutating func consume(_ bytes: some Collection<UInt8>) throws(Failure) -> [ControlModeEvent] {
        var events: [ControlModeEvent] = []
        var rest = bytes[...]
        while let end = rest.firstIndex(of: 0x0A) {
            if partial.isEmpty {
                try line(Array(rest[..<end]), into: &events)
            } else {
                partial.append(contentsOf: rest[..<end])
                guard partial.count <= Self.lineLimit else { throw .tooLong }
                let whole = partial
                partial.removeAll(keepingCapacity: true)
                try line(whole, into: &events)
            }
            rest = rest[rest.index(after: end)...]
        }
        partial.append(contentsOf: rest)
        guard partial.count <= Self.lineLimit else { throw .tooLong }
        return events
    }

    private mutating func line(_ received: [UInt8], into events: inout [ControlModeEvent]) throws(Failure) {
        guard received.count <= Self.lineLimit else { throw .tooLong }
        var line = received
        // The terminal turns each line feed into a carriage return and a line feed.
        if line.last == 0x0D { line.removeLast() }
        if block == nil, line.starts(with: Self.opening) { line.removeFirst(Self.opening.count) }
        if var open = block {
            for (keyword, isError) in [("%end ", false), ("%error ", true)] where line.starts(with: keyword.utf8) {
                guard line.dropFirst(keyword.utf8.count).elementsEqual(open.arguments) else { continue }
                block = nil
                events.append(.reply(CommandReply(number: open.number, fromClient: open.fromClient,
                                                  isError: isError, lines: open.lines)))
                return
            }
            open.size += line.count + 1
            guard open.size <= Self.replyLimit else { throw .tooLong }
            open.lines.append(line)
            block = open
            return
        }
        guard line.first == UInt8(ascii: "%") else {
            // tmux prints nothing else outside a block. A shell's greeting or an error
            // from the shell that started tmux would arrive here.
            events.append(.malformed(String(decoding: line, as: UTF8.self)))
            return
        }
        let (name, arguments) = Self.split(line[...])
        switch String(decoding: name, as: UTF8.self) {
        case "%begin":
            // %begin <time> <command number> <flags>; bit 0 of the flags is set for a
            // command that came from this client.
            let fields = arguments.split(separator: UInt8(ascii: " "))
            guard fields.count == 3, let number = Self.integer(fields[1]), let flags = Self.integer(fields[2]) else {
                events.append(.malformed(String(decoding: line, as: UTF8.self)))
                return
            }
            block = Block(arguments: Array(arguments), number: number, fromClient: flags & 1 == 1)
        case "%output":
            let (pane, payload) = Self.split(arguments)
            events.append(Self.output(pane: pane, payload: payload, age: nil, line: line))
        case "%extended-output":
            // %extended-output <pane> <age> [more fields] : <payload>
            let (pane, rest) = Self.split(arguments)
            let (age, afterAge) = Self.split(rest)
            guard let colon = Self.payloadStart(afterAge), let milliseconds = Self.integer(age) else {
                events.append(.malformed(String(decoding: line, as: UTF8.self)))
                return
            }
            events.append(Self.output(pane: pane, payload: afterAge[colon...], age: milliseconds, line: line))
        default:
            events.append(Self.notification(name: String(decoding: name, as: UTF8.self), arguments: arguments))
        }
    }

    private static func output(pane: ArraySlice<UInt8>, payload: ArraySlice<UInt8>, age: Int?,
                               line: [UInt8]) -> ControlModeEvent {
        guard let pane = id(pane, "%").map(PaneID.init), let bytes = try? ControlModeOutput.decode(payload) else {
            return .malformed(String(decoding: line, as: UTF8.self))
        }
        return .output(pane, bytes, age: age)
    }

    private static func notification(name: String, arguments: ArraySlice<UInt8>) -> ControlModeEvent {
        let text = String(decoding: arguments, as: UTF8.self)
        let (first, rest) = split(arguments)
        let restText = String(decoding: rest, as: UTF8.self)
        let event: ControlModeEvent? = switch name {
        case "%pause": id(arguments, "%").map { .paused(PaneID($0)) }
        case "%continue": id(arguments, "%").map { .continued(PaneID($0)) }
        case "%session-changed": id(first, "$").map { .sessionChanged(SessionID($0), name: restText) }
        case "%session-renamed":
            // tmux 3.4 and later: "$1 name". Earlier: "name" alone.
            if let session = id(first, "$"), !rest.isEmpty {
                .sessionRenamed(SessionID(session), name: restText)
            } else {
                .sessionRenamed(nil, name: text)
            }
        case "%sessions-changed": .sessionsChanged
        case "%window-add": id(arguments, "@").map { .windowAdded(WindowID($0)) }
        case "%window-close": id(arguments, "@").map { .windowClosed(WindowID($0)) }
        case "%window-renamed": id(first, "@").map { .windowRenamed(WindowID($0), name: restText) }
        case "%window-pane-changed":
            if let window = id(first, "@"), let pane = id(rest, "%") {
                .windowPaneChanged(WindowID(window), PaneID(pane))
            } else {
                nil
            }
        case "%session-window-changed":
            if let session = id(first, "$"), let window = id(rest, "@") {
                .sessionWindowChanged(SessionID(session), WindowID(window))
            } else {
                nil
            }
        case "%layout-change": id(first, "@").map { .layoutChanged(WindowID($0), layout: restText) }
        case "%exit": .exit(reason: text.isEmpty ? nil : text)
        default: .other(name: name, arguments: text)
        }
        return event ?? .malformed(name + (text.isEmpty ? "" : " " + text))
    }

    /// The text up to the first space, and the text after it.
    private static func split(_ text: ArraySlice<UInt8>) -> (ArraySlice<UInt8>, ArraySlice<UInt8>) {
        guard let space = text.firstIndex(of: UInt8(ascii: " ")) else { return (text, text[text.endIndex...]) }
        return (text[..<space], text[(space + 1)...])
    }

    /// Where the payload of `%extended-output` starts: after the first `: `, or after a
    /// leading `:` when no field comes before it.
    private static func payloadStart(_ text: ArraySlice<UInt8>) -> Int? {
        let colon = UInt8(ascii: ":"), space = UInt8(ascii: " ")
        var index = text.startIndex
        while index < text.endIndex {
            let atFieldStart = index == text.startIndex || text[index - 1] == space
            if text[index] == colon, atFieldStart, index + 1 < text.endIndex, text[index + 1] == space {
                return index + 2
            }
            index += 1
        }
        return nil
    }

    private static func integer(_ text: ArraySlice<UInt8>) -> Int? {
        guard !text.isEmpty, text.count <= 18 else { return nil }
        var value = 0
        for byte in text {
            guard byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") else { return nil }
            value = value * 10 + Int(byte - UInt8(ascii: "0"))
        }
        return value
    }

    private static func id(_ text: ArraySlice<UInt8>, _ sigil: Character) -> Int? {
        guard text.first == sigil.asciiValue else { return nil }
        return integer(text.dropFirst())
    }
}
