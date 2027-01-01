/// Terminal dimensions in character cells. Both dimensions are always at least 1.
public struct TerminalSize: Hashable, Sendable {
    public let columns: Int
    public let rows: Int

    /// Returns `nil` unless both dimensions are positive. A view that has not been laid out
    /// yet measures as zero cells, which is not a size to send to a server.
    public init?(columns: Int, rows: Int) {
        guard columns > 0, rows > 0 else { return nil }
        self.columns = columns
        self.rows = rows
    }
}

extension TerminalSize: Codable {
    private enum CodingKeys: String, CodingKey { case columns, rows }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let columns = try container.decode(Int.self, forKey: .columns)
        let rows = try container.decode(Int.self, forKey: .rows)
        guard let size = TerminalSize(columns: columns, rows: rows) else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "terminal size must be positive, got \(columns)x\(rows)"))
        }
        self = size
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(columns, forKey: .columns)
        try container.encode(rows, forKey: .rows)
    }
}
