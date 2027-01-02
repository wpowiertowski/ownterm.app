import Core

/// Turns a snapshot of a pane into output for a terminal that has just been reset. After
/// the terminal has taken it, it shows what the pane shows: scrollback, screen, cursor
/// and modes, with the alternate screen in front of the main one if the program uses it.
/// The pane's later output can then be applied as it comes.
///
/// What tmux does not tell, and so is not restored: the colours and attributes the
/// program had set for text it has not written yet, and the character set it had
/// selected. Programs set both again before they write.
public enum PaneRestore {
    public static func output(for snapshot: PaneSnapshot) -> [UInt8] {
        let state = snapshot.state
        let rows = state.size.rows
        var out: [UInt8] = []
        out.reserveCapacity(snapshot.history.reduce(256) { $0 + $1.count + 16 })

        // The history scrolls up through the screen, as it once did.
        if !snapshot.history.isEmpty {
            var pen = Pen()
            for line in snapshot.history {
                out += pen.replay
                let end = scan(line, columns: state.size.columns, pen: &pen)
                out += line
                out += sgrReset
                // A line that wrapped at the bottom got a new row in the colour the text
                // had then. Clear what the text did not cover. Not when the text ends in
                // the last column: the cursor is still on that character.
                if end != .lastColumn { out += eraseToEndOfLine }
                out += newLine
            }
            // The cursor is on the row after the history. Move that row to the top: the
            // history then lies above the screen, whatever its length.
            out += [UInt8](repeating: 0x0A, count: rows - 1)
        }

        out += home
        draw(state.alternateScreen ? snapshot.mainScreen : snapshot.screen, columns: state.size.columns, into: &out)
        if state.alternateScreen {
            // 1049 saves the cursor where the program left it on the main screen.
            out += cursor(row: state.savedCursorRow, column: state.savedCursorColumn)
            out += escape("[?1049h") + home
            draw(snapshot.screen, columns: state.size.columns, into: &out)
        }

        // The modes, each only where it is not what a reset terminal has.
        if state.scrollTop != 0 || state.scrollBottom != rows - 1 {
            out += escape("[\(state.scrollTop + 1);\(state.scrollBottom + 1)r")
        }
        if let stops = state.tabStops, stops != Array(stride(from: 8, to: state.size.columns, by: 8)) {
            out += escape("[3g")
            for stop in stops where stop >= 0 && stop < state.size.columns {
                out += cursor(row: 0, column: stop) + escape("H")
            }
        }
        if state.insertMode { out += escape("[4h") }
        if !state.autoWrap { out += escape("[?7l") }
        if state.applicationCursorKeys { out += escape("[?1h") }
        if state.applicationKeypad { out += escape("=") }
        switch state.mouse {
        case .off: break
        case .buttons: out += escape("[?1000h")
        case .drag: out += escape("[?1002h")
        case .all: out += escape("[?1003h")
        }
        if state.mouseUTF8 { out += escape("[?1005h") }
        if state.mouseSGR { out += escape("[?1006h") }
        if !state.title.isEmpty {
            // BEL and ESC would end the title early.
            out += escape("]2;") + state.title.utf8.filter { $0 >= 0x20 && $0 != 0x7F } + [0x07]
        }
        // The cursor last: the region and the tab stops move it. With origin mode on,
        // rows count from the region's top.
        if state.originMode {
            out += escape("[?6h")
            out += cursor(row: max(state.cursorRow - state.scrollTop, 0), column: state.cursorColumn)
        } else {
            out += cursor(row: state.cursorRow, column: state.cursorColumn)
        }
        if !state.cursorVisible { out += escape("[?25l") }
        return out
    }

    private static let sgrReset = escape("[0m")
    private static let eraseToEndOfLine = escape("[K")
    private static let home = escape("[H")
    private static let newLine: [UInt8] = [0x0D, 0x0A]

    private static func escape(_ text: String) -> [UInt8] { [0x1B] + Array(text.utf8) }

    private static func cursor(row: Int, column: Int) -> [UInt8] { escape("[\(row + 1);\(column + 1)H") }

    /// Writes the lines of a screen from the cursor down. Nothing scrolls while the lines
    /// fit the screen, so no row is filled with a colour it did not have.
    private static func draw(_ lines: [[UInt8]], columns: Int, into out: inout [UInt8]) {
        var pen = Pen()
        for (index, line) in lines.enumerated() {
            out += pen.replay
            _ = scan(line, columns: columns, pen: &pen)
            out += line
            out += sgrReset
            if index < lines.count - 1 { out += newLine }
        }
    }

    /// Where the cursor is after a line's text.
    private enum LineEnd {
        /// On the last character, which filled the last column: the next one wraps.
        case lastColumn
        case elsewhere
    }

    /// Reads one captured line: follows its colours and attributes into `pen`, and works
    /// out where its text ends on a screen of `columns`.
    private static func scan(_ line: [UInt8], columns: Int, pen: inout Pen) -> LineEnd {
        var column = 0
        var index = 0
        while index < line.count {
            let byte = line[index]
            if byte == 0x1B, index + 1 < line.count {
                let kind = line[index + 1]
                if kind == UInt8(ascii: "[") {
                    // Control sequence: parameters, then a final byte from `@` to `~`.
                    var end = index + 2
                    while end < line.count, !(0x40...0x7E).contains(line[end]) { end += 1 }
                    if end < line.count, line[end] == UInt8(ascii: "m") {
                        pen.apply(Array(line[index...end]), parameters: line[(index + 2)..<end])
                    }
                    index = min(end + 1, line.count)
                } else if kind == UInt8(ascii: "]") {
                    // Operating system command, as for a link: ends with BEL or ESC `\`.
                    var end = index + 2
                    while end < line.count, line[end] != 0x07,
                          !(line[end] == 0x1B && end + 1 < line.count && line[end + 1] == UInt8(ascii: "\\")) { end += 1 }
                    index = end < line.count ? end + (line[end] == 0x07 ? 1 : 2) : line.count
                } else {
                    index += 2
                }
                continue
            }
            let (scalar, length) = decode(line, at: index)
            index += length
            let width = DisplayWidth.cells(scalar)
            guard width > 0 else { continue }
            if column + width > columns { column = 0 }
            column += width
        }
        return column == columns ? .lastColumn : .elsewhere
    }

    /// The scalar at `index` and the bytes it takes. A byte that is not UTF-8 counts as
    /// one character.
    private static func decode(_ bytes: [UInt8], at index: Int) -> (Unicode.Scalar, Int) {
        let first = bytes[index]
        let length = first < 0x80 ? 1 : first >= 0xF0 ? 4 : first >= 0xE0 ? 3 : first >= 0xC0 ? 2 : 1
        guard length > 1, index + length <= bytes.count else { return (Unicode.Scalar(first < 0x80 ? first : 0x3F), 1) }
        var value = UInt32(first) & (length == 2 ? 0x1F : length == 3 ? 0x0F : 0x07)
        for offset in 1..<length {
            let next = bytes[index + offset]
            guard next & 0xC0 == 0x80 else { return (Unicode.Scalar(0x3F), 1) }
            value = value << 6 | UInt32(next & 0x3F)
        }
        return (Unicode.Scalar(value) ?? Unicode.Scalar(0x3F), length)
    }
}

/// The colours and attributes in force at a point of a captured line, as the sequences
/// that set them. tmux writes a sequence only where something changes, and carries the
/// state from one line to the next; `replay` sets it again after a reset.
struct Pen {
    private var foreground: [UInt8] = []
    private var background: [UInt8] = []
    private var underlineColour: [UInt8] = []
    private var attributes: [UInt8] = []

    var replay: [UInt8] { attributes + foreground + background + underlineColour }

    /// Takes one `ESC [ … m` sequence. `parameters` is what stands between `[` and `m`.
    mutating func apply(_ sequence: [UInt8], parameters: ArraySlice<UInt8>) {
        var first = 0
        var digits = 0
        for byte in parameters {
            guard byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9"), digits < 4 else { break }
            first = first * 10 + Int(byte - UInt8(ascii: "0"))
            digits += 1
        }
        switch first {
        case 0:
            self = Pen()
            // `0;1` and the like: a reset with more after it.
            if parameters.contains(UInt8(ascii: ";")) { attributes = sequence }
        case 30...39, 90...97: foreground = first == 39 ? [] : sequence
        case 40...49, 100...107: background = first == 49 ? [] : sequence
        case 58, 59: underlineColour = first == 59 ? [] : sequence
        default: attributes += sequence
        }
    }
}

/// How many cells a character takes on a terminal: 0 for one that joins the character
/// before it, 2 for a wide one, otherwise 1. It follows the ranges of Unicode's East
/// Asian Width and the common emoji, which is what tmux and terminals use; they do not
/// all agree on the rarer characters.
enum DisplayWidth {
    static func cells(_ scalar: Unicode.Scalar) -> Int {
        let value = scalar.value
        if value < 0x300 { return value < 0x20 || (0x7F..<0xA0).contains(value) ? 0 : 1 }
        if isZeroWidth(value) { return 0 }
        return isWide(value) ? 2 : 1
    }

    private static func isZeroWidth(_ value: UInt32) -> Bool {
        for range in zeroWidth where range.contains(value) { return true }
        return false
    }

    private static func isWide(_ value: UInt32) -> Bool {
        guard value >= 0x1100 else { return false }
        for range in wide where range.contains(value) { return true }
        return false
    }

    // Combining marks, joiners and variation selectors.
    private static let zeroWidth: [ClosedRange<UInt32>] = [
        0x0300...0x036F, 0x0483...0x0489, 0x0591...0x05BD, 0x05BF...0x05BF, 0x05C1...0x05C2, 0x05C4...0x05C5,
        0x0610...0x061A, 0x064B...0x065F, 0x0670...0x0670, 0x06D6...0x06DC, 0x06DF...0x06E4, 0x06E7...0x06E8,
        0x06EA...0x06ED, 0x0900...0x0902, 0x093A...0x093A, 0x093C...0x093C, 0x0941...0x0948, 0x094D...0x094D,
        0x0E31...0x0E31, 0x0E34...0x0E3A, 0x0E47...0x0E4E, 0x1AB0...0x1AFF, 0x1DC0...0x1DFF, 0x200B...0x200F,
        0x202A...0x202E, 0x2060...0x2064, 0x20D0...0x20F0, 0x302A...0x302D, 0x3099...0x309A, 0xFE00...0xFE0F,
        0xFE20...0xFE2F, 0xFEFF...0xFEFF, 0x1F3FB...0x1F3FF, 0xE0001...0xE007F, 0xE0100...0xE01EF,
    ]

    // East Asian Wide and Fullwidth, and emoji shown as pictures.
    private static let wide: [ClosedRange<UInt32>] = [
        0x1100...0x115F, 0x231A...0x231B, 0x2329...0x232A, 0x23E9...0x23EC, 0x23F0...0x23F0, 0x23F3...0x23F3,
        0x25FD...0x25FE, 0x2614...0x2615, 0x2648...0x2653, 0x267F...0x267F, 0x2693...0x2693, 0x26A1...0x26A1,
        0x26AA...0x26AB, 0x26BD...0x26BE, 0x26C4...0x26C5, 0x26CE...0x26CE, 0x26D4...0x26D4, 0x26EA...0x26EA,
        0x26F2...0x26F3, 0x26F5...0x26F5, 0x26FA...0x26FA, 0x26FD...0x26FD, 0x2705...0x2705, 0x270A...0x270B,
        0x2728...0x2728, 0x274C...0x274C, 0x274E...0x274E, 0x2753...0x2755, 0x2757...0x2757, 0x2795...0x2797,
        0x27B0...0x27B0, 0x27BF...0x27BF, 0x2B1B...0x2B1C, 0x2B50...0x2B50, 0x2B55...0x2B55, 0x2E80...0x303E,
        0x3041...0x33FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xA000...0xA4CF, 0xA960...0xA97F, 0xAC00...0xD7A3,
        0xF900...0xFAFF, 0xFE10...0xFE19, 0xFE30...0xFE6F, 0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x16FE0...0x18AFF,
        0x1AFF0...0x1B2FF, 0x1F004...0x1F004, 0x1F0CF...0x1F0CF, 0x1F18E...0x1F18E, 0x1F191...0x1F19A,
        0x1F200...0x1F251, 0x1F300...0x1F320, 0x1F32D...0x1F335, 0x1F337...0x1F37C, 0x1F37E...0x1F393,
        0x1F3A0...0x1F3CA, 0x1F3CF...0x1F3D3, 0x1F3E0...0x1F3F0, 0x1F3F4...0x1F3F4, 0x1F3F8...0x1F43E,
        0x1F440...0x1F440, 0x1F442...0x1F4FC, 0x1F4FF...0x1F53D, 0x1F54B...0x1F54E, 0x1F550...0x1F567,
        0x1F57A...0x1F57A, 0x1F595...0x1F596, 0x1F5A4...0x1F5A4, 0x1F5FB...0x1F64F, 0x1F680...0x1F6C5,
        0x1F6CC...0x1F6CC, 0x1F6D0...0x1F6D2, 0x1F6D5...0x1F6D7, 0x1F6DC...0x1F6DF, 0x1F6EB...0x1F6EC,
        0x1F6F4...0x1F6FC, 0x1F7E0...0x1F7EB, 0x1F7F0...0x1F7F0, 0x1F90C...0x1F93A, 0x1F93C...0x1F945,
        0x1F947...0x1F9FF, 0x1FA70...0x1FAFF, 0x20000...0x3FFFD,
    ]
}
