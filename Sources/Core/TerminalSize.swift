/// Terminal dimensions in character cells.
public struct TerminalSize: Hashable, Sendable, Codable {
    public var columns: Int
    public var rows: Int

    public init(columns: Int, rows: Int) {
        precondition(columns > 0 && rows > 0, "terminal size must be positive")
        self.columns = columns
        self.rows = rows
    }
}
