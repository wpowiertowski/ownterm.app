/// Decoding for tmux control-mode `%output` payloads.
///
/// tmux replaces every byte below 32, and the backslash, with a backslash followed by
/// three octal digits. All other bytes are sent unchanged and need not be valid UTF-8.
public enum ControlModeOutput {
    public struct InvalidEscape: Error, Equatable {
        /// Offset of the backslash that starts the bad escape.
        public let offset: Int
    }

    public static func decode(_ payload: some Collection<UInt8>) throws(InvalidEscape) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(payload.count)
        var index = payload.startIndex
        var offset = 0
        while index != payload.endIndex {
            let byte = payload[index]
            guard byte == UInt8(ascii: "\\") else {
                out.append(byte)
                index = payload.index(after: index)
                offset += 1
                continue
            }
            var value = 0
            var cursor = payload.index(after: index)
            for _ in 0..<3 {
                guard cursor != payload.endIndex,
                      case let digit = payload[cursor],
                      digit >= UInt8(ascii: "0"), digit <= UInt8(ascii: "7")
                else { throw InvalidEscape(offset: offset) }
                value = value * 8 + Int(digit - UInt8(ascii: "0"))
                cursor = payload.index(after: cursor)
            }
            guard value <= 0xFF else { throw InvalidEscape(offset: offset) }
            out.append(UInt8(value))
            index = cursor
            offset += 4
        }
        return out
    }
}
