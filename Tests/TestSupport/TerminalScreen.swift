import Core
import Foundation
import SwiftTerm

/// A terminal without a view, for tests: SwiftTerm's engine, fed with a backend's events.
/// What it shows can then be compared with what tmux says the pane shows.
///
/// One lock guards everything, so a task may feed it while a test reads it.
public final class TerminalScreen: TerminalDelegate, @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var terminal: Terminal!
    private var currentSize: TerminalSize
    private var resetCount = 0
    private var sentBytes: [UInt8] = []
    private var currentTitle = ""
    private var end: BackendEnd?
    private let scrollback: Int

    public var size: TerminalSize { lock.withLock { currentSize } }
    /// How often the backend started the terminal over.
    public var resets: Int { lock.withLock { resetCount } }
    /// What the terminal sent back: replies to queries in the output.
    public var sent: [UInt8] { lock.withLock { sentBytes } }
    public var title: String { lock.withLock { currentTitle } }
    /// How the backend ended, once it has.
    public var ended: BackendEnd? { lock.withLock { end } }

    public init(size: TerminalSize = TerminalSize(columns: 80, rows: 24)!, scrollback: Int = 10_000) {
        currentSize = size
        self.scrollback = scrollback
        makeTerminal()
    }

    private func makeTerminal() {
        terminal = Terminal(delegate: self, options: TerminalOptions(cols: currentSize.columns, rows: currentSize.rows, scrollback: scrollback))
    }

    public func apply(_ event: BackendEvent) {
        lock.withLock {
            switch event {
            case .reset(let size):
                currentSize = size
                resetCount += 1
                makeTerminal()
            case .output(let bytes):
                feed(Array(bytes))
            case .ended(let end):
                self.end = end
            }
        }
    }

    public func feed(_ bytes: [UInt8]) {
        lock.withLock { terminal.terminalLock.withLock { terminal.feed(byteArray: bytes) } }
    }

    /// The visible rows as text, without the spaces at their ends.
    public var rows: [String] {
        read {
            (0..<currentSize.rows).map { row in
                Self.text(terminal.getLine(row: row))
            }
        }
    }

    /// The rows above the screen, oldest first.
    public var history: [String] {
        read {
            let top = terminal.getTopVisibleRow()
            return (0..<top).map { row in
                Self.text(terminal.getScrollInvariantLine(row: row))
            }
        }
    }

    /// Whether each visible row continues on the next one.
    public var wrapped: [Bool] {
        read {
            (0..<currentSize.rows).map { row in
                row + 1 < currentSize.rows ? terminal.getLine(row: row + 1)?.isWrapped ?? false : false
            }
        }
    }

    public var cursor: (column: Int, row: Int) {
        read {
            let location = terminal.getCursorLocation()
            return (location.x, location.y)
        }
    }

    public var alternateScreen: Bool { read { terminal.isCurrentBufferAlternate } }
    public var applicationCursorKeys: Bool { read { terminal.applicationCursor } }

    /// Whether the program has asked for reports of the mouse.
    public var mouseReporting: Bool { read { terminal.mouseMode != .off } }

    /// Whether a cell has the terminal's own colours. `historyRow` counts the rows above
    /// the screen from the oldest; `row` the visible rows.
    public func defaultColours(row: Int? = nil, historyRow: Int? = nil, column: Int) -> (foreground: Bool, background: Bool) {
        read {
            let line = historyRow.map { terminal.getScrollInvariantLine(row: $0) } ?? terminal.getLine(row: row ?? 0)
            guard let line, column < line.count else { return (true, true) }
            let attribute = line[column].attribute
            return (attribute.fg == .defaultColor, attribute.bg == .defaultColor)
        }
    }

    /// A row as text, without the spaces at its end. A cell that nothing was written to
    /// reads as a space, as it looks.
    private static func text(_ line: BufferLine?) -> String {
        var text = Substring((line?.translateToString(trimRight: true, skipNullCellsFollowingWide: true) ?? "").replacing("\u{0}", with: " "))
        while text.last == " " { text.removeLast() }
        return String(text)
    }

    private func read<T>(_ body: () -> T) -> T {
        lock.withLock { terminal.terminalLock.withLock(body) }
    }

    // MARK: - TerminalDelegate

    public func send(source: Terminal, data: ArraySlice<UInt8>) { lock.withLock { sentBytes += data } }
    public func setTerminalTitle(source: Terminal, title: String) { lock.withLock { currentTitle = title } }
}
