import Foundation

/// A colour in sRGB with 8 bits per channel.
public struct RGBColor: Hashable, Sendable, Codable, CustomStringConvertible {
    public let red: UInt8
    public let green: UInt8
    public let blue: UInt8

    public init(red: UInt8, green: UInt8, blue: UInt8) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    /// From `0xRRGGBB`. Bits above the low 24 are ignored.
    public init(hex: UInt32) {
        self.init(red: UInt8((hex >> 16) & 0xFF), green: UInt8((hex >> 8) & 0xFF), blue: UInt8(hex & 0xFF))
    }

    public var hex: UInt32 {
        UInt32(red) << 16 | UInt32(green) << 8 | UInt32(blue)
    }

    /// `#RRGGBB`.
    public var description: String {
        let digits = String(hex, radix: 16, uppercase: true)
        return "#" + String(repeating: "0", count: 6 - digits.count) + digits
    }

    /// Relative luminance as WCAG 2 defines it, from 0 (black) to 1 (white).
    public var relativeLuminance: Double {
        func linear(_ channel: UInt8) -> Double {
            let value = Double(channel) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    /// WCAG 2 contrast ratio against another colour, from 1 to 21.
    public func contrastRatio(against other: RGBColor) -> Double {
        let lighter = max(relativeLuminance, other.relativeLuminance)
        let darker = min(relativeLuminance, other.relativeLuminance)
        return (lighter + 0.05) / (darker + 0.05)
    }
}

/// The colours a terminal draws with: the 16 ANSI colours and the ones around them.
public struct TerminalTheme: Hashable, Sendable, Identifiable {
    public static let ansiColorCount = 16

    /// Stable identifier, stored in settings.
    public let id: String
    /// Name shown to the user.
    public let name: String
    public let background: RGBColor
    public let foreground: RGBColor
    public let cursor: RGBColor
    /// Background of selected text.
    public let selection: RGBColor
    /// ANSI colours 0 to 15: black, red, green, yellow, blue, magenta, cyan, white, then
    /// the bright form of each. Always `ansiColorCount` entries.
    public let ansi: [RGBColor]

    /// Returns `nil` unless `ansi` has exactly 16 entries.
    public init?(id: String, name: String, background: RGBColor, foreground: RGBColor,
                 cursor: RGBColor, selection: RGBColor, ansi: [RGBColor]) {
        guard ansi.count == Self.ansiColorCount else { return nil }
        self.id = id
        self.name = name
        self.background = background
        self.foreground = foreground
        self.cursor = cursor
        self.selection = selection
        self.ansi = ansi
    }
}

extension TerminalTheme {
    /// The theme a new installation starts with.
    public static let `default` = monokaiPro

    /// The Monokai Pro palette (default filter), which the project owner chose for the
    /// terminal, the app icon and the app's accent colours.
    ///
    /// The palette has no blue, so the ANSI blue slot carries its orange, as Monokai Pro's
    /// own terminal themes do. Bright colours repeat the normal ones.
    public static let monokaiPro: TerminalTheme = {
        let palette = MonokaiPro.self
        let colors = [palette.red, palette.green, palette.yellow, palette.orange, palette.purple, palette.cyan]
        return TerminalTheme(
            id: "monokai-pro",
            name: "Monokai Pro",
            background: palette.background,
            foreground: palette.foreground,
            cursor: palette.foreground,
            selection: palette.grey2,
            ansi: [palette.grey1] + colors + [palette.foreground]
                + [palette.grey3] + colors + [palette.foreground]
        )!
    }()
}

/// The Monokai Pro palette (default filter) by name, for UI outside the terminal.
public enum MonokaiPro {
    public static let background = RGBColor(hex: 0x2D2A2E)
    public static let backgroundDark = RGBColor(hex: 0x221F22)
    public static let backgroundDarker = RGBColor(hex: 0x19181A)
    public static let grey1 = RGBColor(hex: 0x403E41)
    public static let grey2 = RGBColor(hex: 0x5B595C)
    public static let grey3 = RGBColor(hex: 0x727072)
    public static let grey4 = RGBColor(hex: 0x939293)
    public static let grey5 = RGBColor(hex: 0xC1C0C0)
    public static let foreground = RGBColor(hex: 0xFCFCFA)
    public static let red = RGBColor(hex: 0xFF6188)
    public static let orange = RGBColor(hex: 0xFC9867)
    public static let yellow = RGBColor(hex: 0xFFD866)
    public static let green = RGBColor(hex: 0xA9DC76)
    public static let cyan = RGBColor(hex: 0x78DCE8)
    public static let purple = RGBColor(hex: 0xAB9DF2)
}
